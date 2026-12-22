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

    /// The scheduled intent the tick claimed for this run (`--intent`); nil for a run asked for by hand.
    public var intentID: Int64?

    public init(planID: String, intentID: Int64? = nil, manual: Bool = false) { self.manual = manual && intentID == nil; self.planID = planID; self.intentID = intentID }

    /// Graceful stop: asks restic to terminate; the run is recorded as cancelled.
    public func requestStop() {
        guard !finished else { return }
        job.cancel()
        if var s = status { s.stopping = true; status = s; RunFiles.write(s) }
    }

    private func handleProgress(_ p: BackupProgress) {
        guard !finished, tracker != nil else { return }
        if let next = p.phase, phase != next { phase = next; logLine("· " + next.label); flushLog() }
        status?.progress = p
        if let s = status { RunFiles.write(s) }
        progressHandler?(p)
    }

    /// Full text of this run, stored with its history row.
    private func logText(_ rec: OperationRecord, detail: String) -> String {
        let f = ISO8601DateFormatter()
        var text = "macrest backup · plan \(rec.title) (\(planID))\nstarted: \(f.string(from: rec.start))\nended:   \(f.string(from: rec.end ?? Date()))\nstatus:  \(rec.status.rawValue)\n"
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
        guard !plan.repo.hasHooks else { throw PreflightError(Repo.reviewMessage) }
        guard !plan.repo.uri.isEmpty else { throw ResticError(message: "Plan “\(plan.name)” has no repository configured.") }
        guard !plan.paths.isEmpty else { throw ResticError(message: "Plan “\(plan.name)” has nothing to back up.") }
        guard let bin = Restic.locate(override: config.resticPath) else {
            throw ResticError(message: "restic not found. Install it (brew install restic) or set its path in macrest Settings.")
        }
        if let problem = Plan.flagProblem(plan.backupFlags) { throw ResticError(message: problem) }
        return (plan.usesVolume ? try MountedVolumes.current().resolved(plan) : plan, bin)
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
    /// Facts for the run's log (the parent snapshot chosen, …).
    private var logNotes: [String] = []
    /// The log as it happens, appended in bounded `log_chunk` events (every 64 KB or each phase change), so a
    /// run that dies keeps what it had done (DECISIONS 33).
    private var pendingLog = ""
    private var chunkSeq = 0
    private var phase: BackupPhase?
    private var attemptID: UUID?

    private func note(_ s: String) { logNotes.append(s); logLine(s) }
    private func logLine(_ s: String) {
        pendingLog += "[\(Self.clock.string(from: Date()))] \(s)\n"
        if pendingLog.utf8.count >= 64 * 1024 { flushLog() }
    }
    private func flushLog() {
        guard !pendingLog.isEmpty, let id = attemptID else { return }
        History.logChunk(attempt: id, planID: planID, seq: chunkSeq, phase: phase?.rawValue, text: pendingLog)
        chunkSeq += 1; pendingLog = ""
    }
    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    private func setStep(_ step: BackupPhase?) {
        if let step, step != phase { phase = step; logLine("· " + step.label); flushLog() }
        guard var s = status else { return }
        s.progress = nil
        if let step {
            var p = BackupProgress()
            p.phase = step
            s.progress = p
        }
        status = s
        RunFiles.write(s)
        if let p = s.progress { progressHandler?(p) }
    }

    /// Returns nil, logging nothing, when this plan is already running, or (with `quietSkip` set) when it is
    /// halted and still couldn't start (preflight runs quietly).
    public func run(onStart: ((OperationRecord) -> Void)? = nil,
                    onProgress: ((BackupProgress) -> Void)? = nil) async -> OperationRecord? {
        guard let l = RunLock.tryAcquire(AppPaths.lock(planID)) else { return nil }
        lock = l
        History.ensureExists()

        let config = ConfigStore.load()
        let plan = config.plans.first { $0.id == planID }
        if let name = plan?.missingVolume {
            quietSkip = PlanHealth.waiting(name).text
            lock = nil
            return nil
        }
        let projection = History.projection()
        if intentID != nil && !History.available { lock = nil; return nil }
        let inputs = StatusInputs(config: config, projection: projection, intents: History.intents(planID: planID))
        let state = plan.map { inputs.state($0) }
        if let intentID, state?.obligation.intentID != intentID {
            quietSkip = "scheduled request is no longer active"
            lock = nil
            return nil
        }
        let priorFailures = state?.failures ?? 0
        if priorFailures >= HaltPolicy.threshold, !manual, let plan = plan,
           let problem = await haltProbe(plan, config: config) {
            quietSkip = "halted after \(priorFailures) failed runs; still unavailable: \(problem)"
            lock = nil
            return nil
        }
        // The pre-start question is the tick's, 5 minutes ahead (DECISIONS 20); a run starts decided.
        // What was wanted: the tick's claimed slot, or (asked for by hand) this backup, now.
        let intent = intentID ?? History.intent(planID: planID, repoKey: plan?.repo.ident ?? "", manual: true)
        var rec = OperationRecord(kind: .backup, planID: planID, repoID: plan?.repo.ident ?? "", title: plan?.displayTitle ?? planID)
        rec.pid = getpid()
        rec.intentID = intent
        rec.restic = Restic.describe(override: config.resticPath)
        let cursor = intentID == nil ? nil : projection.cursor
        guard intent != nil, History.append(rec, intent: intent, scheduleCursor: cursor) else {
            if cursor != nil, History.projection().scheduling[planID] != projection.scheduling[planID], History.available {
                quietSkip = "schedule changed before backup started"
                lock = nil
                return nil
            }
            rec.status = .couldntStart
            rec.message = CopyText.get("history.startFailed", "Cannot record backup in history")
            rec.end = Date()
            lock = nil
            return rec
        }
        attemptID = rec.id
        let st = RunStatus(opID: rec.id, planID: planID, pid: getpid(), start: rec.start)
        status = st
        RunFiles.write(st)
        progressHandler = onProgress
        onStart?(rec)

        // A run that outlasts its own schedule period means the next scheduled run gets skipped
        // (one run per plan at a time). Say so once, rather than failing silently.
        if let plan = plan, state?.schedulePaused == false, let period = plan.schedule.periodSeconds {
            overrunTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(period * 1_000_000_000))
                guard let self = self, !self.finished, !Task.isCancelled else { return }
                self.status?.overranAt = Date()
                if let s = self.status { RunFiles.write(s) }
                Notifier.post("Backup is taking longer than its schedule: \(plan.name)",
                              "Still running after \(Self.span(period)); scheduled runs are skipped until it finishes.")
            }
        }

        // Idle sleep mid-run would stall restic and end the run as interrupted. Released when the run ends
        // or the process dies; it does not stop a lid-close sleep.
        let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "macrest backup \(plan?.name ?? planID)")
        defer { ProcessInfo.processInfo.endActivity(awake) }
        let host = HostIdentity.current()

        var detail = ""
        do {
            let (plan, bin) = try Self.validate(plan, planID: planID, config: config)
            let repo = plan.repo
            // Even cat config takes a restic lock. Serialize before probing, through the final listing.
            let writer = try await RepoWriteLock.acquire(repo, planName: plan.name, job: job) { [weak self] holder in
                self?.setStep(holder == "cleanup" ? .waitingCleanup : .waitingBackup)
            }
            defer { withExtendedLifetime(writer) {} }
            if job.cancelled { throw CancellationError() }
            setStep(.destination)
            let restic = try await Self.resolved(bin, plan.repo)
            // Back Up Now is watched, so it may show macOS's one folder prompt before the transfer; a scheduled run never does.
            if let problem = await Preflight.checks(plan, restic: restic, job: job, interactive: manual, access: { rec.accessIssue = $0 }, step: { [weak self] in self?.setStep($0) }) {
                throw PreflightError(problem)
            }
            if job.cancelled { throw CancellationError() }
            // Compare against the newest snapshot from any of this install's names with exactly these paths, so a
            // rename or an earlier script's snapshots don't make restic re-read everything (DECISIONS 30).
            setStep(.parent)
            let existing: [Snapshot]
            do { existing = try await restic.snapshots(repo: repo) }
            catch {
                note("parent: snapshot listing unavailable, continuing without an explicit parent")
                existing = []
            }
            let parent = ParentSelection.choose(plan, snapshots: existing, hosts: host.all)
            note("parent: " + ParentSelection.describe(parent))
            let stats = History.recentStats(planID: plan.id)
            let expected = RunStats.expectation(stats)
            let durations = stats.map(\.duration).filter { $0 > 0 }.sorted()
            let tracker = ActivityTracker(parent: ParentSelection.describe(parent), expectedTotalBytes: expected?.total,
                                          expectedNewBytes: expected?.new, expectedNewBasis: "typical",
                                          usualSeconds: durations.count >= 3 ? durations[durations.count / 2] : nil)
            if let original = config.plans.first(where: { $0.id == plan.id }), original.usesVolume {
                guard try MountedVolumes.current().resolved(original).paths == plan.paths,
                      try repo.mountedURI() == restic.env?["RESTIC_REPOSITORY"] else { throw PreflightError("Drive changed during preparation") }
            }
            self.tracker = tracker
            setStep(nil)
            let sum = try await restic.backup(plan: plan, others: config.plans, host: host.name, repo: repo, job: job, parent: parent?.id, tracker: tracker) { [weak self] p in
                Task { @MainActor in self?.handleProgress(p) }
            }
            self.tracker = nil
            let unreadable = tracker.snapshot.errors ?? 0
            rec.summary = Scrubber.current.scrub(sum.text)
            let partial = sum.incomplete || unreadable > 0
            rec.partial = partial
            guard History.saved(rec, snapshot: sum.snapshotId, partial: partial) else {
                throw PreflightError(CopyText.get("history.saveFailed", "Cannot record saved snapshot"))
            }
            History.recordStats(RunStats(planID: plan.id, at: Date(), totalFiles: sum.totalFiles, totalBytes: sum.totalBytesProcessed,
                                         dataAdded: sum.dataAdded, duration: sum.totalDuration))
            detail = sum.stderr
            let msg = rec.summary ?? CopyText.get("run.saved", "Snapshot saved")
            if plan.prunes && !sum.incomplete && unreadable == 0 { setStep(.retention) }
            let warnings = try await Cleanup.afterBackup(plan, hosts: host.all, restic: restic, job: job,
                                                         incomplete: sum.incomplete, unreadable: unreadable, note: note,
                                                         reclaim: { self.setStep(.reclaiming) })
            rec.warnings = warnings.map { Scrubber.current.scrub($0) }
            rec.summary = msg
            rec.cleanupWarning = !warnings.isEmpty && !sum.incomplete && unreadable == 0
            rec.status = .success
            rec.message = RunMessage.compose(msg, warnings: warnings)

            // Record what the repository now shows for this plan, with the secrets already in hand, so the app can show
            // health and counts from the log without ever reading a secret at launch (DECISIONS 26).
            setStep(.refreshing)
            if let snaps = try? await restic.snapshots(repo: repo) {
                History.observeListing(snaps, repo: repo, plans: config.plans, hosts: host.all)
            } else {
                History.listingFailed(repo, plans: config.plans)
            }
        } catch {
            if let summary = rec.summary {
                rec.savedWithWarning(summary, error is CancellationError ? .cleanupCancelled : .historyUnavailable)
            } else if job.cancelled || error is CancellationError {
                rec.status = .cancelled
                rec.message = CopyText.get("run.cancelled", "Cancelled")
            } else if let e = error as? PreflightError {
                rec.status = .couldntStart
                rec.message = e.message
            } else {
                rec.status = .failed
                rec.message = error.localizedDescription
                detail = (error as? ResticError)?.detail ?? ""
            }
        }
        finished = true
        transition = HaltPolicy.transition(priorFailures: priorFailures, status: rec.status)
        quiet = !manual && priorFailures >= HaltPolicy.threshold && [.failed, .couldntStart].contains(rec.status)
        overrunTask?.cancel()
        rec.end = Date()
        // Scrubbed once here, so the toast, the notification (which macOS keeps) and the caller see what the log does.
        rec.message = Scrubber.current.scrub(rec.message)
        detail = Scrubber.current.scrub(detail)
        flushLog()
        if !History.append(rec, log: logText(rec, detail: detail)) {
            let warning = BackupNotice.finishNotRecorded.text
            if let summary = rec.summary { rec.savedWithWarning(summary, .finishNotRecorded) }
            else { rec.message = warning + " · " + rec.message }
            Notifier.post(CopyText.get("history.unavailable", "Backup history unavailable"), warning)
        }
        RunFiles.remove(planID)
        lock = nil
        return rec
    }

    private func haltProbe(_ plan: Plan, config: Config) async -> String? {
        guard let (plan, bin) = try? Self.validate(plan, planID: planID, config: config) else { return nil }
        do {
            let writer = try await RepoWriteLock.acquire(plan.repo, planName: plan.name, timeout: 0, job: job)
            defer { withExtendedLifetime(writer) {} }
            return await Preflight.checks(plan, restic: try await Self.resolved(bin, plan.repo), job: job)
        } catch { return error.localizedDescription }
    }

    /// Preview uses the saved plan but never claims a slot, records an attempt or enters cleanup.
    public static func preview(_ name: String, job: ResticJob, report: (String) -> Void) async -> Int32 {
        do {
            let config = ConfigStore.load()
            guard !config.loadFailed, let saved = config.plan(matching: name) else {
                throw PreflightError("Cannot find the saved backup.")
            }
            let (plan, bin) = try validate(saved, planID: saved.id, config: config)
            let writer = try await RepoWriteLock.acquire(plan.repo, planName: "Preview", timeout: 0, job: job)
            defer { withExtendedLifetime(writer) {} }
            let restic = try await resolved(bin, plan.repo)
            if let issue = await Preflight.checks(plan, restic: restic, job: job, interactive: true,
                                                  step: { report($0.label) }) {
                throw PreflightError(issue)
            }
            let host = HostIdentity.read() ?? HostIdentity.make(seed: localHostNameSetting(), machineHostname: localHostname())
            report(BackupPhase.parent.label)
            let snapshots = try await restic.snapshots(repo: plan.repo, job: job)
            let parent = ParentSelection.choose(plan, snapshots: snapshots, hosts: host.all)
            if saved.usesVolume, try MountedVolumes.current().resolved(saved).paths != plan.paths {
                throw PreflightError("Drive changed during preview")
            }
            report(BackupPhase.scanning.label)
            let s = try await restic.backup(plan: plan, others: config.plans, host: host.name, repo: plan.repo,
                                            job: job, parent: parent?.id, dryRun: true) { _ in }
            let size = ByteCountFormatter.string(fromByteCount: s.totalBytesProcessed, countStyle: .file)
            let counts = "\(s.filesNew) new · \(s.filesChanged) changed · \(s.filesUnmodified) unchanged · \(size) scanned"
            report(s.incomplete ? "Some files were unreadable. \(counts)" : counts)
            return s.incomplete ? 3 : 0
        } catch {
            report(job.cancelled ? "Preview cancelled." : Scrubber.current.scrub(error.localizedDescription))
            return job.cancelled ? 130 : 1
        }
    }

    /// `edited`: a plan from the editor that may not be saved yet (`macrest-run preflight -`); its repository must be.
    public static func preflight(planID: String, edited: Plan? = nil, report unscrubbed: (String) -> Void) async -> Int32 {
        func report(_ line: String) { unscrubbed(Scrubber.current.scrub(line)) }
        let lockName = planID.isEmpty ? "preflight-unsaved" : planID
        guard let lock = RunLock.tryAcquire(AppPaths.lock(lockName)) else {
            let reason = "A backup is running. Try again when it finishes."
            report(edited == nil ? reason : RunnerEvent.failure(reason, nil).line)
            return 1
        }
        defer { withExtendedLifetime(lock) {} }
        let config = ConfigStore.load()
        var found = edited ?? config.plans.first { $0.id == planID }
        if edited != nil, let r = config.repository(found?.repositoryID ?? "") { found?.repo = r }
        let plan: Plan, bin: URL
        do { (plan, bin) = try validate(found, planID: planID, config: config) } catch {
            report(edited == nil ? "Invalid: \(error.localizedDescription)" : RunnerEvent.failure(error.localizedDescription, nil).line)
            return 2
        }
        var problem: String?
        var accessIssue: AccessIssue?
        do {
            let writer = try await RepoWriteLock.acquire(plan.repo, planName: plan.name, timeout: 5)
            defer { withExtendedLifetime(writer) {} }
            let restic = try await resolved(bin, plan.repo)
            problem = await Preflight.checks(plan, restic: restic, interactive: true, access: { accessIssue = $0 }, step: { report(edited == nil ? $0.label : RunnerEvent.phase($0).line) })
            if problem == nil {
                report(edited == nil ? BackupPhase.headsUp.label : RunnerEvent.phase(.headsUp).line)
                for item in HeadsUp.scan(plan, budget: 20).items { report(HeadsUp.encode(item)) }
            }
        } catch {
            problem = error.localizedDescription
        }
        if edited != nil { report(problem.map { RunnerEvent.failure($0, accessIssue).line } ?? RunnerEvent.ready.line) }
        else { report(problem.map { "Couldn’t start · \($0)" } ?? "Ready") }
        return problem == nil ? 0 : 1
    }

    public static func cleanup(repositoryRef: String, now force: Bool = false, report: (String) -> Void) async -> Int32 {
        await Cleanup.run(repositoryRef: repositoryRef, force: force, report: report)
    }
}
