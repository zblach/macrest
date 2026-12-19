import AppKit
import SwiftUI
import MacrestCore

/// A UI-initiated operation (restore, check). Backups never go through here: they run in `macrest-run`.
struct OpSpec {
    var kind: OperationRecord.Kind
    var repoID: String
    var title: String
    var work: (ResticJob) async throws -> String
}

private func firstLine(_ s: String) -> String {
    s.split(separator: "\n").first.map(String.init) ?? s
}

/// Management and status layer. Reads what the headless runners write (event log, live run files)
/// and reacts to file changes; it never runs a backup itself.
@MainActor
final class AppState: ObservableObject {
    @Published var config = ConfigStore.load()
    @Published private(set) var history: [OperationRecord] = []
    /// Backups running right now, by plan ID (from `run/<plan>.json`).
    @Published private(set) var live: [String: RunStatus] = [:]
    /// UI-initiated operation in progress (restore / check).
    @Published private(set) var run: RunState = .idle
    @Published private(set) var queue: [OpSpec] = []
    @Published var syncErrors: [String] = []
    @Published var alert: String?
    /// Last snapshot list per repository (keyed by `Repo.key`): fetched on launch, after a backup
    /// finishes, on wake and on demand. Plans pointing at the same repository share an entry.
    @Published private(set) var snapshotCache: [String: [Snapshot]] = [:]
    @Published private(set) var snapshotErrors: [String: String] = [:]
    /// Moves only when a plan's deadline passes (one-shot timer) or the Mac wakes; it is not a poll.
    @Published private(set) var now = Date()

    private var watchers: [Watcher] = []
    private var historyObserver: HistoryObserver?
    private var draining = false
    private var expiryTask: Task<Void, Never>?
    private var lastFinishedID: UUID?
    private var notifiedOverdue: Set<String> = []
    /// This install's snapshot host name and older names; see `HostIdentity`.
    @Published private(set) var identity = HostIdentity.current()
    /// Plans whose agent update waits for their running backup to finish.
    private var deferredSync: Set<String> = []
    private var deferredRetries = 0

    init() {
        Notifier.requestAuth()
        History.ensureExists()
        reloadHistory()
        reloadLive()
        watchers = [
            Watcher(url: AppPaths.runDir) { [weak self] in Task { @MainActor in self?.reloadLive() } },
        ]
        historyObserver = HistoryObserver { [weak self] in Task { @MainActor in self?.reloadHistory() } }
        syncAgents()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.now = Date(); self?.refreshAll() }
        }
        refreshAll()
    }

    func reloadHistory() {
        history = History.load()
        guard let f = history.first(where: { $0.status != .running }), f.id != lastFinishedID else { return }
        let first = lastFinishedID == nil
        lastFinishedID = f.id
        if !first, f.kind == .backup, let p = config.plans.first(where: { $0.id == f.planID }) {
            Task { await refresh(p) }
        }
    }

    func reloadLive() {
        live = Dictionary(RunFiles.active().map { ($0.planID, $0) }, uniquingKeysWith: { a, _ in a })
        if deferredSync.contains(where: { live[$0] == nil }) { deferredRetries = 0; syncAgents() }
    }

    func renameHost(_ name: String) {
        do { identity = try HostIdentity.rename(to: name) } catch { alert = error.localizedDescription }
    }

    // MARK: launchd

    private var runnerPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/macrest-run").path
    }

    /// Installs/updates one LaunchAgent per plan. launchd owns the clock.
    func syncAgents() {
        // A custom data home means demo/test data: never touch the real launchd agents.
        if demoHome != nil {
            syncErrors = ["Demo data (MACREST_HOME is set): schedules are inactive and launchd is untouched."]
            return
        }
        let plans = config.plans.filter { !$0.restoreOnly }
        let runner = runnerPath
        guard Bundle.main.bundleURL.pathExtension == "app",
              FileManager.default.isExecutableFile(atPath: runner) else {
            syncErrors = ["Not running from a built .app bundle, so schedules are inactive. Build with scripts/build-app.sh."]
            return
        }
        if let problem = LaunchAgent.installProblem(bundlePath: Bundle.main.bundleURL.path) {
            syncErrors = [problem]
            return
        }
        Task { @MainActor [weak self] in
            let r = await Task.detached { LaunchAgent.sync(plans: plans, runnerPath: runner) }.value
            guard let self = self else { return }
            self.deferredSync = Set(r.deferred)
            self.syncErrors = r.errors + r.deferred.sorted().map {
                "Schedule change for “\($0)” takes effect when its running backup finishes."
            }
            // The runner drops its live file a moment before its lock; if that's all we raced, retry shortly.
            if r.deferred.contains(where: { self.live[$0] == nil }), self.deferredRetries < 5 {
                self.deferredRetries += 1
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self.syncAgents()
            }
        }
    }

    // MARK: queries

    func restic() throws -> Restic {
        guard let url = Restic.locate(override: config.resticPath) else {
            throw ResticError(message: "restic not found. Run `brew install restic` or set its path in Settings.")
        }
        return Restic(binary: url)
    }

    var resticMissing: Bool { Restic.locate(override: config.resticPath) == nil }

    func isBackingUp(_ plan: Plan) -> Bool { live[plan.id] != nil }
    func liveProgress(_ plan: Plan) -> BackupProgress? { live[plan.id]?.progress }

    func nextRun(for plan: Plan) -> Date? {
        guard plan.enabled, !plan.restoreOnly else { return nil }
        return plan.schedule.next(after: Date())
    }

    // MARK: health

    /// What the repository says about this plan, if we have read it.
    func freshness(of plan: Plan) -> Freshness? {
        guard plan.enabled, !plan.restoreOnly, let snaps = snapshotCache[plan.repo.key] else { return nil }
        return FreshnessCheck.evaluate(plan, snapshots: snaps, now: now, hosts: identity.all)
    }

    /// Live run state first, then the last finished run, cross-checked against the repository.
    func health(of plan: Plan) -> PlanHealth {
        if let s = live[plan.id] { return s.stopping ? .stopping : .running }
        let fresh = freshness(of: plan)
        if let last = history.first(where: { $0.planID == plan.id && $0.kind == .backup && $0.status != .running }) {
            let when = last.end ?? last.start
            switch last.status {
            case .failed, .couldntStart:
                let n = HaltPolicy.consecutiveFailures(planID: plan.id, in: history)
                if n >= HaltPolicy.threshold { return .halted(when, last.message, n) }
                return last.status == .failed ? .failed(when, last.message) : .couldntStart(when, last.message)
            case .cancelled: return .cancelled(when)
            case .skipped: return .skipped(when)
            case .success:
                if case .stale(let snap, _)? = fresh { return .overdue(snap) }
                return .ok(when)
            case .running: break
            }
        }
        switch fresh {
        case .fresh(let snap, _)?: return .ok(snap)
        case .stale(let snap, _)?: return .overdue(snap)
        case .missing?, nil: return .neverRun
        }
    }

    var failedPlans: [Plan] {
        config.plans.filter {
            switch health(of: $0) { case .failed, .couldntStart, .halted: return true; default: return false }
        }
    }

    var overduePlans: [Plan] {
        config.plans.filter { if case .overdue = health(of: $0) { return true } else { return false } }
    }

    var lastRunSummary: String {
        guard let r = history.first(where: { $0.kind == .backup && $0.status != .running }) else { return "No backups yet" }
        let when = RelativeDateTimeFormatter().localizedString(for: r.end ?? r.start, relativeTo: Date())
        return "Last backup: “\(r.title)” \(when)" + (r.status == .success ? "" : " (\(r.status == .couldntStart ? "couldn’t start" : r.status.rawValue))")
    }

    // MARK: repository access

    private func context(_ plan: Plan) throws -> (Restic, Repo) {
        (try restic(), plan.repo)
    }

    func snapshots(_ plan: Plan) async throws -> [Snapshot] {
        let key = plan.repo.key
        do {
            let (r, repo) = try context(plan)
            let s = try await r.snapshots(repo: repo)
            snapshotCache[key] = s
            snapshotErrors[key] = nil
            notifiedOverdue.formIntersection(Set(overduePlans.map(\.id)))
            scheduleExpiry()
            return s
        } catch {
            snapshotErrors[key] = firstLine(error.localizedDescription)
            throw error
        }
    }

    func refresh(_ plan: Plan) async { _ = try? await snapshots(plan) }

    /// One read per distinct repository.
    func refreshAll() {
        var seen = Set<String>()
        for p in config.plans where !p.restoreOnly && !p.repo.uri.isEmpty && seen.insert(p.repo.key).inserted {
            Task { await refresh(p) }
        }
    }

    /// One-shot timer for the earliest moment a currently-fresh plan becomes overdue.
    private func scheduleExpiry() {
        expiryTask?.cancel()
        let current = Date()
        var next: Date?
        for p in config.plans where p.enabled && !p.restoreOnly {
            guard let snaps = snapshotCache[p.repo.key] else { continue }
            if case .fresh(_, let d) = FreshnessCheck.evaluate(p, snapshots: snaps, now: current, hosts: identity.all) {
                next = min(next ?? d, d)
            }
        }
        guard let when = next else { return }
        expiryTask = Task { [weak self] in
            let secs = max(1, when.timeIntervalSinceNow + 1)
            try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            guard !Task.isCancelled, let self = self else { return }
            self.now = Date()
            self.notifyOverdue()
            self.scheduleExpiry()
        }
    }

    private func notifyOverdue() {
        for p in overduePlans where notifiedOverdue.insert(p.id).inserted {
            Notifier.post("Backup overdue: \(p.id)", health(of: p).text)
        }
    }

    func ls(_ plan: Plan, snapshot: String, path: String) async throws -> [Node] {
        let (r, repo) = try context(plan)
        return try await r.ls(snapshot: snapshot, path: path, repo: repo)
    }

    func probe(_ repo: Repo, _ stored: StoredSecrets) async -> ProbeResult {
        guard let r = try? restic() else { return .failed("restic not found") }
        return await r.probe(repo: repo, stored: stored)
    }

    /// Setup, preflight checks and teardown for an (unsaved) plan from the editor. nil when it would start.
    func preflight(_ plan: Plan, _ stored: StoredSecrets, step: (Preflight.Step) -> Void) async -> String? {
        guard let r = try? restic() else { return "restic not found" }
        var problem: String?
        do {
            if !plan.setupCommand.trimmingCharacters(in: .whitespaces).isEmpty { step(.setup) }
            try await Preflight.setup(plan)
            problem = await Preflight.checks(plan, restic: r, stored: stored, includeSources: false, step: step)
        } catch {
            problem = error.localizedDescription
        }
        if let note = await Preflight.teardown(plan) { problem = problem.map { $0 + " · " + note } ?? note }
        return problem
    }

    func initRepo(_ repo: Repo, _ stored: StoredSecrets) async throws {
        try await restic().initRepo(repo: repo, stored: stored)
    }

    // MARK: config edits

    private func persistConfig() { ConfigStore.save(config) }

    func setResticPath(_ path: String) {
        config.resticPath = path.isEmpty ? nil : path
        persistConfig()
    }

    /// Keychain slots a repo uses for values typed into macrest.
    private func storedSlots(_ r: Repo) -> Set<String> {
        var s = Set<String>()
        if r.password == .stored { s.insert(r.key + "/password") }
        for (k, v) in r.env where v == .stored { s.insert(r.key + "/env/" + k) }
        return s
    }

    func savePlan(_ plan: Plan, stored: StoredSecrets = StoredSecrets()) {
        do {
            if plan.repo.password == .stored, let pw = stored.password, !pw.isEmpty {
                try Keychain.saveValue(pw, account: plan.repo.key + "/password")
            }
            for (k, src) in plan.repo.env where src == .stored {
                try Keychain.saveValue(stored.env[k] ?? "", account: plan.repo.key + "/env/" + k)
            }
        } catch { alert = error.localizedDescription; return }

        let old = config.plans.first(where: { $0.id == plan.id })
        if let i = config.plans.firstIndex(where: { $0.id == plan.id }) { config.plans[i] = plan } else { config.plans.append(plan) }
        // Drop Keychain slots nothing uses any more.
        if let old = old {
            let inUse = config.plans.reduce(into: Set<String>()) { $0.formUnion(storedSlots($1.repo)) }
            for slot in storedSlots(old.repo).subtracting(inUse) { Keychain.deleteValue(account: slot) }
        }
        persistConfig()
        notifiedOverdue.remove(plan.id)
        syncAgents()
        Task { await refresh(plan) }
    }

    func deletePlan(_ plan: Plan) {
        config.plans.removeAll { $0.id == plan.id }
        let inUse = config.plans.reduce(into: Set<String>()) { $0.formUnion(storedSlots($1.repo)) }
        for slot in storedSlots(plan.repo).subtracting(inUse) { Keychain.deleteValue(account: slot) }
        if !config.plans.contains(where: { $0.repo.key == plan.repo.key }) {
            snapshotCache[plan.repo.key] = nil
            snapshotErrors[plan.repo.key] = nil
        }
        persistConfig()
        syncAgents()
    }

    /// Stop backing up but keep the destination for browsing and restoring.
    func keepRestoreOnly(_ plan: Plan) {
        var p = plan
        p.restoreOnly = true; p.enabled = false; p.paths = []; p.excludes = []
        savePlan(p)
    }

    // MARK: backups (delegated to launchd / macrest-run)

    /// Set when running against demo/test data (`MACREST_HOME`): launchd is never touched.
    private var demoHome: String? {
        ProcessInfo.processInfo.environment["MACREST_HOME"].flatMap { $0.isEmpty ? nil : $0 }
    }

    func backupNow(_ plan: Plan) {
        // launchd jobs don't inherit MACREST_HOME, so in demo mode a kickstart would run against the real
        // config (or a stale agent). Run the bundled runner directly with the demo home instead.
        if let home = demoHome {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: runnerPath)
            p.arguments = ["run", plan.id]
            var env = ProcessInfo.processInfo.environment
            env["MACREST_HOME"] = home
            p.environment = env
            ManualRun.request(plan.id)
            do { try p.run() } catch { ManualRun.cancel(plan.id); alert = "Could not start the backup: \(error.localizedDescription)" }
            return
        }
        ManualRun.request(plan.id)
        if let err = LaunchAgent.kickstart(plan) { ManualRun.cancel(plan.id); alert = "Could not start the backup: \(err)" }
    }

    func stop(_ plan: Plan) { stop(planID: plan.id) }
    func stop(planID: String) {
        if let s = live[planID] { kill(s.pid, SIGTERM) }
    }

    // MARK: UI-initiated operations (restore, check)

    func cancelCurrent() {
        guard case .running(let a) = run else { return }
        run = .stopping(a)
        a.job.cancel()
    }

    func runCheck(_ plan: Plan) {
        do {
            let (r, repo) = try context(plan)
            enqueue(OpSpec(kind: .check, repoID: repo.key, title: plan.id) { job in
                try await r.check(repo: repo, job: job)
                return "Repository is healthy"
            })
        } catch { recordFailure(.check, repoID: plan.repo.key, title: plan.id, error: error) }
    }

    func restore(plan: Plan, snapshot: Snapshot, includes: [String], target: String) {
        do {
            let (r, repo) = try context(plan)
            enqueue(OpSpec(kind: .restore, repoID: repo.key, title: snapshot.shortId) { job in
                try await r.restore(snapshot: snapshot.id, includes: includes, target: target, repo: repo, job: job)
                return "Restored to \(target)"
            })
        } catch { recordFailure(.restore, repoID: plan.repo.key, title: snapshot.shortId, error: error) }
    }

    private func enqueue(_ spec: OpSpec) {
        queue.append(spec)
        if !draining {
            draining = true
            Task { await drain() }
        }
    }

    private func drain() async {
        while !queue.isEmpty {
            let s = queue.removeFirst()
            await execute(s)
        }
        draining = false
    }

    private func execute(_ s: OpSpec) async {
        var rec = OperationRecord(kind: s.kind, planID: nil, repoID: s.repoID, title: s.title)
        rec.pid = getpid()
        History.append(rec)
        let job = ResticJob()
        run = .running(ActiveOp(record: rec, job: job, progress: nil))
        do {
            rec.message = try await s.work(job)
            rec.status = .success
        } catch {
            if job.cancelled || error is CancellationError {
                rec.status = .cancelled
                rec.message = "Cancelled"
            } else {
                rec.status = .failed
                rec.message = error.localizedDescription
                Notifier.post("\(s.kind.rawValue.capitalized) failed: \(s.title)", firstLine(rec.message))
            }
        }
        rec.end = Date()
        History.append(rec)
        run = .idle
    }

    private func recordFailure(_ kind: OperationRecord.Kind, repoID: String, title: String, error: Error) {
        var rec = OperationRecord(kind: kind, planID: nil, repoID: repoID, title: title)
        rec.status = .failed
        rec.message = error.localizedDescription
        rec.end = Date()
        History.append(rec)
        Notifier.post("\(kind.rawValue.capitalized) failed: \(title)", firstLine(rec.message))
    }
}
