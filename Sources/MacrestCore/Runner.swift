import Foundation

/// One backup run for one plan, independent of any UI. Used by `macrest-run` (launched by launchd).
/// Writes start/finish records to the event log and live progress to `run/<plan>.json`.
@MainActor
public final class BackupRunner {
    public let planID: String
    private let job = ResticJob()
    private var lock: RunLock?
    private var status: RunStatus?
    private var finished = false
    private var overrunTask: Task<Void, Never>?
    private var progressHandler: ((BackupProgress) -> Void)?
    /// Why `run` returned nil without running: nil means another run holds the lock.
    public private(set) var quietSkip: String?
    /// Set when the run finished: what it did to the plan's halt state.
    public private(set) var transition: HaltPolicy.Transition = .none
    /// The plan is (still) halted after this run and it wasn't manual: don't toast or notify.
    public private(set) var quiet = false
    public private(set) var manual = false
    /// Whether a presenter (the macrest app) is running to show the pre-start prompt. Without one, don't ask.
    public var presenterRunning: () -> Bool = { false }

    /// The scheduled intent the tick claimed for this run (`--intent`); nil for a run asked for by hand.
    public var intentID: Int64?

    public init(planID: String, intentID: Int64? = nil) { self.planID = planID; self.intentID = intentID }

    /// Graceful stop: asks restic to terminate; the run is recorded as cancelled.
    public func requestStop() {
        guard !finished else { return }
        job.cancel()
        if var s = status { s.stopping = true; status = s; RunFiles.write(s) }
    }

    private func handleProgress(_ p: BackupProgress) {
        guard !finished else { return }
        status?.progress = p
        if let s = status { RunFiles.write(s) }
        progressHandler?(p)
    }

    /// Full text of this run, stored with its history row.
    private func logText(_ rec: OperationRecord, detail: String) -> String {
        let f = ISO8601DateFormatter()
        var text = "macrest backup · plan \(planID)\nstarted: \(f.string(from: rec.start))\nended:   \(f.string(from: rec.end ?? Date()))\nstatus:  \(rec.status.rawValue)\n"
        text += "macrest: \(BuildInfo.summary)\nrestic:  \(rec.restic ?? "not found")\n"
        for n in logNotes { text += n + "\n" }
        text += "\n\(rec.message)\n"
        if !detail.isEmpty { text += "\n--- restic stderr ---\n\(detail)\n" }
        return text
    }

    private static func span(_ s: TimeInterval) -> String {
        let m = Int(s / 60)
        return m >= 120 && m % 60 == 0 ? "\(m / 60) hours" : (m == 60 ? "1 hour" : "\(m) minutes")
    }

    /// Invalid configuration: a hard `failed`, never a preflight problem (the editor refuses to save these; this catches
    /// a hand-edited config). Returns the restic binary.
    static func validate(_ plan: Plan?, planID: String, config: Config) throws -> (Plan, URL) {
        guard let plan = plan else { throw ResticError(message: "Unknown plan “\(planID)”") }
        guard !plan.repo.uri.isEmpty else { throw ResticError(message: "Plan “\(plan.id)” has no repository configured.") }
        guard !plan.paths.isEmpty else { throw ResticError(message: "Plan “\(plan.id)” has nothing to back up.") }
        guard let bin = Restic.locate(override: config.resticPath) else {
            throw ResticError(message: "restic not found. Install it (brew install restic) or set its path in macrest Settings.")
        }
        return (plan, bin)
    }

    /// restic with the repository's secrets read now, once. A secret that can't be read means the run couldn't start.
    static func resolved(_ bin: URL, _ repo: Repo) async throws -> Restic {
        do {
            let r = try await Restic(binary: bin).resolving(repo)
            // From here on, everything this process writes has these values removed.
            Scrubber.current = Scrubber.from(env: r.env ?? [:], repo: repo)
            return r
        } catch {
            throw PreflightError("Cannot read the repository’s secrets: " + error.localizedDescription)
        }
    }

    /// restic's live activity for the heartbeat to publish even when restic is quiet (a long file, a slow network).
    private var tracker: ActivityTracker?
    private var heartbeat: Task<Void, Never>?
    /// Facts for the run's log (the parent snapshot chosen, …).
    private var logNotes: [String] = []
    /// The log as it happens, appended in bounded `log_chunk` events (every 64 KB, 10 s, and each phase change), so a
    /// run that dies keeps what it had done (DECISIONS 33).
    private var pendingLog = ""
    private var chunkSeq = 0
    private var lastFlush = Date()
    private var phase: String?
    private var attemptID: UUID?

    private func note(_ s: String) { logNotes.append(s); logLine(s) }
    private func logLine(_ s: String) {
        pendingLog += "[\(Self.clock.string(from: Date()))] \(s)\n"
        if pendingLog.utf8.count >= 64 * 1024 { flushLog() }
    }
    private func flushLog() {
        guard !pendingLog.isEmpty, let id = attemptID else { return }
        History.logChunk(attempt: id, planID: planID, seq: chunkSeq, phase: phase, text: pendingLog)
        chunkSeq += 1; pendingLog = ""; lastFlush = Date()
    }
    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
    /// The repository's shared setup, held from the halt probe (if it passed) through the end of the run.
    private var repoUse: RepoUse?

    private func setStep(_ step: Preflight.Step?) { setStepText(step?.label) }

    private func setStepText(_ text: String?) {
        if let t = text, t != phase { phase = t; logLine("· " + t); flushLog() }
        guard var s = status else { return }
        s.step = text
        status = s
        RunFiles.write(s)
    }

    /// Returns nil, logging nothing, when this plan is already running, or (with `quietSkip` set) when it is
    /// halted and still couldn't start (setup and preflight are re-run quietly, then torn down).
    public func run(onStart: ((OperationRecord) -> Void)? = nil,
                    onProgress: ((BackupProgress) -> Void)? = nil) async -> OperationRecord? {
        guard let l = RunLock.tryAcquire(AppPaths.lock(planID)) else { return nil }
        lock = l
        History.ensureExists()

        let config = ConfigStore.load()
        let plan = config.plans.first { $0.id == planID }
        manual = ManualRun.consume(planID)
        let priorFailures = HaltPolicy.consecutiveFailures(planID: planID, in: History.load())
        if priorFailures >= HaltPolicy.threshold, !manual, let plan = plan,
           let problem = await haltProbe(plan, config: config) {
            quietSkip = "halted after \(priorFailures) failed runs; still unavailable: \(problem)"
            lock = nil
            return nil
        }
        // The pre-start question is the tick's, 5 minutes ahead (DECISIONS 20); a run starts decided.
        // What was wanted: the tick's claimed slot, or (asked for by hand) this backup, now.
        let intent = intentID ?? History.intent(planID: planID, repoKey: plan?.repo.key ?? "", manual: manual)
        var rec = OperationRecord(kind: .backup, planID: planID, repoID: plan?.repo.key ?? "", title: planID)
        rec.pid = getpid()
        rec.restic = Restic.describe(override: config.resticPath)
        History.append(rec, intent: intent)
        attemptID = rec.id
        let st = RunStatus(opID: rec.id, planID: planID, pid: getpid(), start: rec.start)
        status = st
        RunFiles.write(st)
        // The live file is rewritten at least once a second, so the app's card never sits on stale numbers.
        heartbeat = Task { @MainActor [weak self] in
            while let self = self, !self.finished, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !self.finished else { break }
                if let t = self.tracker {
                    let snap = t.snapshot
                    self.status?.progress = snap
                    // restic's own phases (scanning, uploading, saving) go into the log as they change, too
                    if let ph = snap.phase, ph != self.phase { self.phase = ph; self.logLine("· " + ph); self.flushLog() }
                }
                if let s = self.status { RunFiles.write(s) }
                if Date().timeIntervalSince(self.lastFlush) >= 10 { self.flushLog() }
            }
        }
        progressHandler = onProgress
        onStart?(rec)

        // A run that outlasts its own schedule period means the next scheduled run gets skipped
        // (one run per plan at a time). Say so once, rather than failing silently.
        if let plan = plan, plan.enabled, let period = plan.schedule.periodSeconds {
            overrunTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(period * 1_000_000_000))
                guard let self = self, !self.finished, !Task.isCancelled else { return }
                self.status?.overranAt = Date()
                if let s = self.status { RunFiles.write(s) }
                Notifier.post("Backup is taking longer than its schedule: \(plan.id)",
                              "Still running after \(Self.span(period)); scheduled runs are skipped until it finishes.")
            }
        }

        // Idle sleep mid-run would stall restic and end the run as interrupted. Released when the run ends
        // or the process dies; it does not stop a lid-close sleep.
        let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "macrest backup \(planID)")
        defer { ProcessInfo.processInfo.endActivity(awake) }
        let host = HostIdentity.current()

        var detail = ""
        do {
            let (plan, bin) = try Self.validate(plan, planID: planID, config: config)
            let repo = plan.repo
            // Preflight (DECISIONS 23): setup first, since the checks after it can only pass once it has run.
            // Setup belongs to the repository and is shared with other runs using it (DECISIONS 25).
            if repoUse == nil {
                if plan.repo.hasHooks { setStep(.setup) }
                repoUse = try await RepoUse.acquire(plan.repo, planID: planID, job: job)
            }
            // Secrets are read once per run, after setup (a password file may live on what setup mounts) and reused
            // by every restic call below (DECISIONS 24).
            let restic = try await Self.resolved(bin, plan.repo)
            // Back Up Now is watched, so it may show macOS's one folder prompt before the transfer; a scheduled run never does.
            if let problem = await Preflight.checks(plan, restic: restic, job: job, interactive: manual, step: { [weak self] in self?.setStep($0) }) {
                throw PreflightError(problem)
            }
            if job.cancelled { throw CancellationError() }
            // Compare against the newest snapshot from any of this install's names with exactly these paths, so a
            // rename or an earlier script's snapshots don't make restic re-read everything (DECISIONS 30).
            // Heads-ups (sparse images, other volumes): noted in the run, never stopping it.
            setStep(.headsUp)
            let headsUps = HeadsUp.summary(HeadsUp.scan(plan, budget: 10).items)
            logNotes += headsUps.map { "heads-up: " + $0 }
            setStep(.parent)
            let existing = (try? await restic.snapshots(repo: repo)) ?? []
            let parent = ParentSelection.choose(plan, snapshots: existing, hosts: host.all)
            note("parent: " + ParentSelection.describe(parent))
            let expected = RunStats.expectation(History.recentStats(planID: plan.id))
            // What changed since the last run, from the FSEvents journal; history's typical amount when it can't say.
            var expectedNew = expected?.new, basis: String? = expected == nil ? nil : "typical"
            if let mark = History.latestMark(planID: plan.id) {
                setStep(.churn)
                if let churn = Churn.estimate(plan, since: mark) {
                    expectedNew = churn.bytes
                    basis = "\(churn.files) file\(churn.files == 1 ? "" : "s") changed since the last run"
                    note("changes since the last run: \(churn.files) files, \(ActivityTracker.size(churn.bytes)) in \(churn.directories) folders")
                } else {
                    note("changes since the last run: unknown (journal unavailable), using history")
                }
            }
            let tracker = ActivityTracker(parent: ParentSelection.describe(parent), expectedTotalBytes: expected?.total,
                                          expectedNewBytes: expectedNew, expectedNewBasis: basis)
            let startMark = Churn.mark(plan.paths)
            self.tracker = tracker
            // One writer per repository: wait for another plan's backup or prune on it to finish.
            let writeLock = try await RepoWriteLock.acquire(repo, planID: plan.id, job: job) { [weak self] holder in
                self?.setStepText("Waiting for \(holder) to finish with \(repo.displayName)")
            }
            setStep(nil)
            let sum = try await restic.backup(plan: plan, host: host.name, repo: repo, job: job, parent: parent?.id, tracker: tracker) { [weak self] p in
                Task { @MainActor in self?.handleProgress(p) }
            }
            History.recordStats(RunStats(planID: plan.id, at: Date(), totalFiles: sum.totalFiles, totalBytes: sum.totalBytesProcessed,
                                         dataAdded: sum.dataAdded, duration: sum.totalDuration))
            History.recordMark(planID: plan.id, startMark)
            detail = sum.stderr
            let msg = sum.text
            var warnings: [String] = []
            let unreadable = tracker.snapshot.errors ?? 0
            if unreadable > 0 || sum.incomplete {
                warnings.append(unreadable > 0 ? "\(unreadable) file\(unreadable == 1 ? "" : "s") unreadable" : "some files unreadable")
            }
            if !plan.retention.isEmpty {
                setStep(.retention)
                do {
                    // A restic killed earlier can leave a stale lock that blocks prune's exclusive lock: clear stale
                    // ones (never live ones) first. forget itself waits for live locks (--retry-lock).
                    try? await restic.unlockStale(repo: repo, job: job)
                    try await restic.forget(plan: plan, hosts: host.all, repo: repo, job: job)
                    if CleanupState.pending(History.cleanupEvents(repoKey: repo.key)).contains(where: { $0.planID == plan.id }) {
                        History.cleanup(CleanupEvent(planID: plan.id, repoKey: repo.key, at: Date(), kind: .done))
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Failed after success: the snapshot is saved; only cleanup isn't done.
                    let reason = error.localizedDescription.split(separator: "\n").first.map(String.init) ?? ""
                    let short = reason.contains("locked") ? "repository locked by another process" : reason
                    warnings.append(RunMessage.cleanupPrefix + short + " · retrying on its own")
                    note("cleanup failed: " + reason)
                    // Retried by the repository's cleanup agent, not by the next backup.
                    History.cleanup(CleanupEvent(planID: plan.id, repoKey: repo.key, at: Date(), kind: .pending, reason: short))
                }
            }
            withExtendedLifetime(writeLock) {}
            warnings += logNotes.filter { $0.hasPrefix("heads-up: ") }.map { String($0.dropFirst("heads-up: ".count)) }
            rec.status = .success
            rec.message = RunMessage.compose(msg, warnings: warnings)

            // Record what the repository now shows for this plan, with the secrets already in hand, so the app can show
            // health and counts from the log without ever reading a secret at launch (DECISIONS 26).
            if let snaps = try? await restic.snapshots(repo: repo) {
                History.observe(FreshnessCheck.observation(plan, snapshots: snaps, hosts: host.all))
            }
        } catch {
            if job.cancelled || error is CancellationError {
                rec.status = .cancelled
                rec.message = "Cancelled"
            } else if let e = error as? PreflightError {
                rec.status = .couldntStart
                rec.message = e.message
                // Setup output arrives before the secrets are read; read them now (still once per run) so it is
                // scrubbed by value before anything is written. If they can't be read, patterns still apply.
                if Scrubber.current.secrets.isEmpty, let p = plan, let (vp, bin) = try? Self.validate(p, planID: planID, config: config) {
                    _ = try? await Self.resolved(bin, vp.repo)
                }
            } else {
                rec.status = .failed
                rec.message = error.localizedDescription
                detail = (error as? ResticError)?.detail ?? ""
            }
        }
        // Leaving the repository: the last run using it tears down, whatever the outcome. (A failed setup has
        // already torn down inside acquire.)
        if repoUse?.repo.hasHooks == true { setStep(.teardown) }
        if let use = repoUse, let note = await use.release(planID: planID) {
            rec.message += (rec.message.isEmpty ? "" : " · ") + note
        }
        repoUse = nil

        finished = true
        heartbeat?.cancel()
        transition = HaltPolicy.transition(priorFailures: priorFailures, status: rec.status)
        quiet = !manual && priorFailures >= HaltPolicy.threshold && [.failed, .couldntStart].contains(rec.status)
        overrunTask?.cancel()
        rec.end = Date()
        // Scrubbed once here, so the toast, the notification (which macOS keeps) and the caller see what the log does.
        rec.message = Scrubber.current.scrub(rec.message)
        detail = Scrubber.current.scrub(detail)
        flushLog()
        History.append(rec, log: logText(rec, detail: detail))
        RunFiles.remove(planID)
        lock = nil
        return rec
    }

    /// A halted plan's quiet tick: setup + preflight without recording anything. nil means it would start now, and the
    /// repository stays joined for the real run; otherwise the problem, after leaving (and tearing down if last).
    private func haltProbe(_ plan: Plan, config: Config) async -> String? {
        guard let (plan, bin) = try? Self.validate(plan, planID: planID, config: config) else { return nil }
        let use: RepoUse
        do { use = try await RepoUse.acquire(plan.repo, planID: planID, job: job) } catch { return error.localizedDescription }
        var problem: String?
        do {
            problem = await Preflight.checks(plan, restic: try await Self.resolved(bin, plan.repo), job: job)
        } catch {
            problem = error.localizedDescription
        }
        if problem != nil { _ = await use.release(planID: planID) } else { repoUse = use }
        return problem
    }

    /// `macrest-run preflight <plan>`: the preamble without restic and without a history row. Leaves the machine as it
    /// found it: the setup command runs, and so does the teardown. Returns a process exit code.
    /// `edited`: a plan from the editor that may not be saved yet (`macrest-run preflight -`); its repository must be.
    public static func preflight(planID: String, edited: Plan? = nil, report unscrubbed: (String) -> Void) async -> Int32 {
        // Hook output and errors are printed to the app: scrubbed like anything written.
        func report(_ line: String) { unscrubbed(Scrubber.current.scrub(line)) }
        let lockName = planID.isEmpty ? "preflight-unsaved" : planID
        guard let lock = RunLock.tryAcquire(AppPaths.lock(lockName)) else {
            report("A backup of \(planID) is running; preflight skipped.")
            return 0
        }
        defer { withExtendedLifetime(lock) {} }
        let config = ConfigStore.load()
        var found = edited ?? config.plans.first { $0.id == planID }
        if edited != nil, let r = config.repository(found?.repositoryID ?? "") { found?.repo = r }
        let plan: Plan, bin: URL
        do { (plan, bin) = try validate(found, planID: planID, config: config) } catch {
            report("Invalid: \(error.localizedDescription)")
            return 2
        }
        var problem: String?
        var use: RepoUse?
        do {
            if plan.repo.hasHooks { report(Preflight.Step.setup.label) }
            use = try await RepoUse.acquire(plan.repo, planID: planID)
            problem = await Preflight.checks(plan, restic: try await resolved(bin, plan.repo), interactive: true) { report($0.label) }
            if problem == nil {
                report("Preflight · looking for sparse files and other volumes")
                for item in HeadsUp.scan(plan, budget: 20).items { report(HeadsUp.encode(item)) }
            }
        } catch {
            problem = error.localizedDescription
        }
        if let note = await use?.release(planID: planID) { report("Note: \(note)") }
        report(problem.map { "Couldn’t start · \($0)" } ?? "Ready")
        return problem == nil ? 0 : 1
    }

    /// `macrest-run cleanup <repository> [--now]` (the repository's cleanup agent, hourly): retries forget/prune for
    /// plans whose cleanup failed after a backup. Nothing pending, or not due yet: exits at once, reading no secrets
    /// and starting no restic. Returns an exit code.
    public static func cleanup(repositoryRef: String, now force: Bool = false, report: (String) -> Void) async -> Int32 {
        let config = ConfigStore.load()
        guard let repo = config.repository(repositoryRef) else { report("No repository \(repositoryRef)"); return 2 }
        let pending = CleanupState.pending(History.cleanupEvents(repoKey: repo.key))
            .filter { p in config.plans.contains { $0.id == p.planID && $0.repositoryID == repo.ref } }
        let due = pending.filter { force || CleanupState.nextAttempt($0) <= Date() }
        guard !due.isEmpty else { report(pending.isEmpty ? "Nothing to clean up" : "Cleanup not due yet"); return 0 }
        guard let lock = RunLock.tryAcquire(AppPaths.runDir.appendingPathComponent("cleanup-\(repo.key).lock")) else {
            report("Cleanup already running"); return 0
        }
        defer { withExtendedLifetime(lock) {} }
        let host = HostIdentity.current()
        var failures = 0
        do {
            let writeLock = try await RepoWriteLock.acquire(repo, planID: "cleanup") { report("Waiting for \($0) to finish with \(repo.displayName)") }
            let use = try await RepoUse.acquire(repo, planID: nil)
            guard let bin = Restic.locate(override: config.resticPath) else { throw PreflightError("restic not found") }
            let restic = try await resolved(bin, repo)
            try? await restic.unlockStale(repo: repo)
            for p in due {
                guard let plan = config.plans.first(where: { $0.id == p.planID }), !plan.retention.isEmpty else {
                    History.cleanup(CleanupEvent(planID: p.planID, repoKey: repo.key, at: Date(), kind: .done)); continue
                }
                do {
                    try await restic.forget(plan: plan, hosts: host.all, repo: repo)
                    History.cleanup(CleanupEvent(planID: plan.id, repoKey: repo.key, at: Date(), kind: .done))
                    report("\(plan.id): cleaned up")
                } catch {
                    failures += 1
                    let reason = error.localizedDescription.split(separator: "\n").first.map(String.init) ?? ""
                    History.cleanup(CleanupEvent(planID: plan.id, repoKey: repo.key, at: Date(), kind: .failed, reason: reason))
                    report("\(plan.id): cleanup failed: \(reason)")
                    if p.failedAttempts + 1 == CleanupState.escalateAttempts {
                        Notifier.post("Retention isn’t running: \(plan.id)",
                                      "Cleanup of \(repo.displayName) has failed \(CleanupState.escalateAttempts) times since \(p.since.formatted(date: .abbreviated, time: .shortened)); the repository keeps growing. \(reason)")
                    }
                }
            }
            _ = await use.release(planID: nil)
            withExtendedLifetime(writeLock) {}
        } catch {
            for p in due {
                History.cleanup(CleanupEvent(planID: p.planID, repoKey: repo.key, at: Date(), kind: .failed, reason: error.localizedDescription))
            }
            report("Cleanup couldn’t start: \(error.localizedDescription)")
            return 1
        }
        return failures == 0 ? 0 : 1
    }
}
