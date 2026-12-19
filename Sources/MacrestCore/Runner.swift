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
    /// Set when the run finished: what it did to the plan's stall state.
    public private(set) var transition: StallPolicy.Transition = .none
    /// The plan is (still) stalled after this run and it wasn't manual: don't toast or notify.
    public private(set) var quiet = false
    public private(set) var manual = false
    /// Whether a presenter (the macrest app) is running to show the pre-start prompt. Without one, don't ask.
    public var presenterRunning: () -> Bool = { false }

    public init(planID: String) { self.planID = planID }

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
        var text = "macrest backup · plan \(planID)\nstarted: \(f.string(from: rec.start))\nended:   \(f.string(from: rec.end ?? Date()))\nstatus:  \(rec.status.rawValue)\n\n\(rec.message)\n"
        if !detail.isEmpty { text += "\n--- restic stderr ---\n\(detail)\n" }
        return text
    }

    private static func span(_ s: TimeInterval) -> String {
        let m = Int(s / 60)
        return m >= 120 && m % 60 == 0 ? "\(m / 60) hours" : (m == 60 ? "1 hour" : "\(m) minutes")
    }

    /// Returns nil, logging nothing, when this plan is already running, or (with `quietSkip` set) when it is
    /// stalled and its destination is still unavailable.
    public func run(onStart: ((OperationRecord) -> Void)? = nil,
                    onProgress: ((BackupProgress) -> Void)? = nil) async -> OperationRecord? {
        guard let l = RunLock.tryAcquire(AppPaths.lock(planID)) else { return nil }
        lock = l
        History.ensureExists()

        let config = ConfigStore.load()
        let plan = config.plans.first { $0.id == planID }
        manual = ManualRun.consume(planID)
        let priorFailures = StallPolicy.consecutiveFailures(planID: planID, in: History.load())
        if priorFailures >= StallPolicy.threshold, !manual, let plan = plan,
           let problem = await Preconditions.destinationProblem(plan.repo) {
            quietSkip = "stalled after \(priorFailures) failed runs; still unavailable: \(problem)"
            lock = nil
            return nil
        }
        // Holding the lock while asking/postponing means later ticks are skipped, not stacked.
        if let plan = plan, plan.askFirst, !manual {
            ask: while presenterRunning() {
                switch await PreStartPrompt.ask(planID: planID) {
                case .run: break ask
                case .postpone: try? await Task.sleep(nanoseconds: UInt64(PreStartPrompt.postponeBy * 1_000_000_000))
                case .skip:
                    var skipped = OperationRecord(kind: .backup, planID: planID, repoID: plan.repo.key, title: planID)
                    skipped.status = .cancelled
                    skipped.message = "Skipped at the pre-start prompt"
                    skipped.end = Date()
                    History.append(skipped)
                    finished = true
                    lock = nil
                    return skipped
                }
            }
        }
        var rec = OperationRecord(kind: .backup, planID: planID, repoID: plan?.repo.key ?? "", title: planID)
        rec.pid = getpid()
        History.append(rec)
        let st = RunStatus(opID: rec.id, planID: planID, pid: getpid(), start: rec.start)
        status = st
        RunFiles.write(st)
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
            guard let plan = plan else { throw ResticError(message: "Unknown plan “\(planID)”") }
            let repo = plan.repo
            guard !repo.uri.isEmpty else { throw ResticError(message: "Plan “\(plan.id)” has no repository configured.") }
            guard !plan.paths.isEmpty, !plan.restoreOnly else { throw ResticError(message: "Plan “\(plan.id)” has nothing to back up.") }
            guard let bin = Restic.locate(override: config.resticPath) else {
                throw ResticError(message: "restic not found. Install it (brew install restic) or set its path in macrest Settings.")
            }
            if let problem = await Preconditions.destinationProblem(repo) { throw ResticError(message: problem) }
            let restic = Restic(binary: bin)
            let sum = try await restic.backup(plan: plan, host: host.name, repo: repo, job: job) { [weak self] p in
                Task { @MainActor in self?.handleProgress(p) }
            }
            detail = sum.stderr
            var msg = sum.text
            if !plan.retention.isEmpty {
                do {
                    try await restic.forget(plan: plan, hosts: host.all, repo: repo, job: job)
                    msg += " · old snapshots pruned"
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    msg += " · prune failed: \(error.localizedDescription.split(separator: "\n").first.map(String.init) ?? "")"
                }
            }
            rec.status = .success
            rec.message = msg
        } catch {
            if job.cancelled || error is CancellationError {
                rec.status = .cancelled
                rec.message = "Cancelled"
            } else {
                rec.status = .failed
                rec.message = error.localizedDescription
                detail = (error as? ResticError)?.detail ?? ""
            }
        }

        finished = true
        transition = StallPolicy.transition(priorFailures: priorFailures, status: rec.status)
        quiet = !manual && priorFailures >= StallPolicy.threshold && rec.status == .failed
        overrunTask?.cancel()
        rec.end = Date()
        History.append(rec, log: logText(rec, detail: detail))
        RunFiles.remove(planID)
        lock = nil
        return rec
    }
}
