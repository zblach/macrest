import Foundation

/// Both the backup and retry paths hold the repository write lock while applying retention.
@MainActor
enum Cleanup {
    private static func record(_ plan: Plan, _ kind: CleanupEvent.Kind, reason: String = "") {
        History.cleanup(CleanupEvent(planID: plan.id, repoKey: plan.repo.ident, at: Date(), kind: kind, reason: reason))
    }

    private static func events(_ plan: Plan) -> [CleanupEvent] {
        History.projection().cleanup(for: plan)
    }

    static func afterBackup(_ plan: Plan, hosts: [String], restic: Restic, job: ResticJob,
                            incomplete: Bool, unreadable: Int, note: (String) -> Void, reclaim: () -> Void = {}) async throws -> [String] {
        if unreadable > 0 || incomplete {
            // The snapshot and cleanup suspension committed together before this call.
            var warnings = [unreadable > 0 ? "\(unreadable) file\(unreadable == 1 ? "" : "s") unreadable" : "some files unreadable"]
            if plan.prunes { warnings.append("retention deferred until a complete backup") }
            return warnings
        }

        if CleanupState.suspended(events(plan)) { record(plan, .done) }
        guard plan.prunes else { return [] }
        do {
            switch try await perform(plan, hosts: hosts, restic: restic, job: job, reclaim: reclaim) {
            case .held(let preview, _):
                note("retention held: \(preview.remove.count) of \(preview.total) snapshots would be removed")
                return [preview.text]
            case .applied(let count):
                if count > 0 { note("retention: removed \(count) snapshot\(count == 1 ? "" : "s")") }
                return []
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let message = reason(error)
            let short = (error as? ResticError)?.exitCode == 11 ? "repository locked by another process" : message
            note("cleanup failed: " + message)
            record(plan, .pending, reason: short)
            return [RunMessage.cleanupPrefix + short + " · retrying on its own"]
        }
    }

    private static func reason(_ error: Error) -> String {
        Scrubber.current.scrub(error.localizedDescription).split(separator: "\n").first.map(String.init) ?? "Cleanup failed"
    }

    private static func perform(_ plan: Plan, hosts: [String], restic: Restic, job: ResticJob? = nil, reclaim: () -> Void = {}) async throws -> RetentionGuard.Outcome {
        try? await restic.unlockStale(repo: plan.repo, job: job)
        let outcome = try await RetentionGuard.run(plan, hosts: hosts, repo: plan.repo, restic: restic, job: job, reclaim: reclaim)
        // A hold waits for a decision, so it also ends the automatic retry cycle.
        if !CleanupState.pending(events(plan)).isEmpty { record(plan, .done) }
        if case .held(let preview, true) = outcome { RetentionGuard.notify(preview, plan: plan) }
        return outcome
    }

    private static func failed(_ plan: Plan, pending: CleanupState.Pending, reason: String) {
        record(plan, .failed, reason: reason)
        if pending.failedAttempts + 1 == CleanupState.escalateAttempts {
            let since = pending.since.formatted(date: .abbreviated, time: .shortened)
            Notifier.post("Retention isn’t running: \(plan.name)",
                          "Cleanup of \(plan.repo.displayName) has failed \(CleanupState.escalateAttempts) times since \(since). \(reason)")
        }
    }

    static func run(repositoryRef: String, force: Bool, report: (String) -> Void) async -> Int32 {
        let config = ConfigStore.load()
        guard let repo = config.repository(matching: repositoryRef) else { report("No repository \(repositoryRef)"); return 2 }
        guard !repo.hasHooks else { report(Repo.reviewMessage); return 2 }
        func work(_ current: Config) -> [(Plan, CleanupState.Pending)] {
            let projection = History.projection()
            return projection.pending(in: current).compactMap { pending in
                guard let plan = current.plans.first(where: { $0.id == pending.planID && $0.repo == repo }),
                      force || !projection.paused(plan) else { return nil }
                return (plan, pending)
            }
        }
        func due(_ item: (Plan, CleanupState.Pending)) -> Bool {
            force || CleanupState.nextAttempt(item.1) <= Date()
        }
        let pending = work(config)
        guard pending.contains(where: due) else { report(pending.isEmpty ? "Nothing to clean up" : "Cleanup not due yet"); return 0 }
        guard let lock = RunLock.tryAcquire(AppPaths.runDir.appendingPathComponent("cleanup-\(repo.key).lock")) else {
            report("Cleanup already running"); return 0
        }
        defer { withExtendedLifetime(lock) {} }

        let marker = RunFiles.cleanupMarker(repo)
        try? String(getpid()).write(to: marker, atomically: true, encoding: .utf8)
        History.notifyReaders()
        defer {
            try? FileManager.default.removeItem(at: marker)
            History.notifyReaders()
        }
        var batch = pending.filter(due)
        do {
            let writer = try await RepoWriteLock.acquire(repo, planName: "cleanup") { report("Waiting for \($0) to finish with \(repo.displayName)") }
            defer { withExtendedLifetime(writer) {} }
            // A backup may have completed or suspended cleanup while we waited.
            batch = work(ConfigStore.load()).filter(due)
            for (plan, _) in batch where !plan.prunes { record(plan, .done) }
            batch.removeAll { !$0.0.prunes }
            guard !batch.isEmpty else { return 0 }

            guard let bin = Restic.locate(override: config.resticPath) else { throw PreflightError("restic not found") }
            let restic = try await BackupRunner.resolved(bin, repo)
            let hosts = HostIdentity.current().all
            var status: Int32 = 0
            for (plan, pending) in batch {
                do {
                    switch try await perform(plan, hosts: hosts, restic: restic) {
                    case .applied: report("\(plan.name): cleaned up")
                    case .held(let preview, _): report("\(plan.name): \(preview.text)")
                    }
                } catch {
                    status = 1
                    let message = reason(error)
                    failed(plan, pending: pending, reason: message)
                    report("\(plan.name): cleanup failed: \(message)")
                }
            }
            return status
        } catch {
            let message = reason(error)
            for (plan, pending) in batch { failed(plan, pending: pending, reason: message) }
            report("Cleanup couldn’t start: \(message)")
            return 1
        }
    }
}
