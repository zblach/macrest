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
    /// Snapshot lists fetched this session (keyed by `Repo.key`), only when the user opens something that needs them
    /// (the Snapshots tab, restore). Never at launch, wake or save: that would read secrets (DECISIONS 26).
    @Published private(set) var snapshotCache: [String: [Snapshot]] = [:]
    /// The latest recorded observation per plan (from history): what health and counts are computed from.
    @Published private(set) var observations: [String: SnapshotObservation] = [:]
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
            Task { @MainActor in self?.now = Date(); self?.scheduleExpiry() }
        }
        scheduleExpiry()
    }

    func reloadHistory() {
        history = History.load()
        observations = History.latestObservations()
        scheduleExpiry()
        guard let f = history.first(where: { $0.status != .running }), f.id != lastFinishedID else { return }
        let first = lastFinishedID == nil
        lastFinishedID = f.id
        _ = first  // a finished backup recorded its own observation; nothing to fetch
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
        // An unreadable config is not "no plans": syncing would remove every agent.
        if config.loadFailed {
            syncErrors = ["config.json could not be read and was moved to config.json.bak. Schedules are untouched, and changes are not saved until it is fixed."]
            return
        }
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
        // Through macrest-run, which resolves secrets: the app never reads one (DECISIONS 24). Without a bundled runner
        // (a bare `swift run`), fall back to resolving here.
        let runner = URL(fileURLWithPath: runnerPath)
        return Restic(binary: url, broker: FileManager.default.isExecutableFile(atPath: runner.path) ? runner : nil)
    }

    /// Writes or deletes one of macrest's own Keychain slots through macrest-run, so the runner is the item's trusted
    /// app. The value goes over stdin.
    private func keychainSlot(_ verb: String, _ account: String, value: String? = nil) throws {
        let runner = URL(fileURLWithPath: runnerPath)
        guard FileManager.default.isExecutableFile(atPath: runner.path) else {  // bare `swift run`: no runner bundled
            if let v = value { try Keychain.saveValue(v, account: account) } else { Keychain.deleteValue(account: account) }
            return
        }
        let p = Process()
        p.executableURL = runner
        p.arguments = ["secret", verb, account]
        let input = Pipe()
        p.standardInput = input
        try p.run()
        if let v = value { input.fileHandleForWriting.write(Data(v.utf8)) }
        try? input.fileHandleForWriting.close()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ResticError(message: "Could not update the Keychain (\(account))") }
    }

    var resticMissing: Bool { Restic.locate(override: config.resticPath) == nil }

    func isBackingUp(_ plan: Plan) -> Bool { live[plan.id] != nil }
    func liveProgress(_ plan: Plan) -> BackupProgress? { live[plan.id]?.progress }

    func nextRun(for plan: Plan) -> Date? {
        guard plan.enabled, !plan.restoreOnly else { return nil }
        return plan.schedule.next(after: Date())
    }

    // MARK: health

    /// How fresh this plan's newest snapshot is, from the execution log alone (observations and successful runs),
    /// plus anything listed live this session. nil when nothing is known yet.
    func freshness(of plan: Plan) -> Freshness? {
        guard plan.enabled, !plan.restoreOnly else { return nil }
        var newest = FreshnessCheck.newestKnown(plan, observation: observations[plan.id], history: history)
        if let snaps = snapshotCache[plan.repo.key], let live = FreshnessCheck.latest(for: plan, in: snaps, hosts: identity.all)?.time {
            newest = max(newest ?? live, live)
        }
        guard newest != nil else { return nil }
        return FreshnessCheck.evaluate(plan, newest: newest, now: now)
    }

    /// "17 snapshots · as of today 03:30": the latest recorded count for a plan.
    func snapshotSummary(_ plan: Plan) -> String? {
        guard let o = observations[plan.id] else { return nil }
        let when = o.at.formatted(date: Calendar.current.isDateInToday(o.at) ? .omitted : .abbreviated, time: .shortened)
        return "\(o.count) snapshot\(o.count == 1 ? "" : "s") · as of \(Calendar.current.isDateInToday(o.at) ? "today " : "")\(when)"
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
            // What we just saw is a fact for the log too, for every plan on this repository.
            for p in config.plans where p.repo.key == key && !p.restoreOnly {
                History.observe(FreshnessCheck.observation(p, snapshots: s, hosts: identity.all))
            }
            notifiedOverdue.formIntersection(Set(overduePlans.map(\.id)))
            scheduleExpiry()
            return s
        } catch {
            snapshotErrors[key] = firstLine(error.localizedDescription)
            throw error
        }
    }


    /// One-shot timer for the earliest moment a currently-fresh plan becomes overdue.
    private func scheduleExpiry() {
        expiryTask?.cancel()
        let current = Date()
        var next: Date?
        for p in config.plans where p.enabled && !p.restoreOnly {
            if case .fresh(_, let d)? = freshness(of: p), d > current { next = min(next ?? d, d) }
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

    /// Test for a plan from the editor: `macrest-run preflight -` on the edited plan (setup, destination, server,
    /// password, sources readable, teardown), with the runner's own access. nil when it would start.
    func testPlan(_ plan: Plan, step: @escaping (String) -> Void) async -> String? {
        let runner = URL(fileURLWithPath: runnerPath)
        guard FileManager.default.isExecutableFile(atPath: runner.path) else { return "macrest-run is not bundled with this build" }
        guard let json = try? JSONEncoder().encode(plan) else { return "Could not encode the plan" }
        let p = Process()
        p.executableURL = runner
        p.arguments = ["preflight", "-"]
        var env = ProcessInfo.processInfo.environment
        env["MACREST_PLAN_JSON"] = String(decoding: json, as: UTF8.self)
        p.environment = env
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        let (exits, exited) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        p.terminationHandler = { exited.yield($0.terminationStatus); exited.finish() }
        do { try p.run() } catch { return error.localizedDescription }
        var last = ""
        do {
            for try await line in out.fileHandleForReading.bytes.lines {
                last = line
                if line.hasPrefix("Preflight · ") { step(line + "…") }
            }
        } catch {}
        var status: Int32 = -1
        for await s in exits { status = s }
        if status == 0 { return nil }
        for prefix in ["Couldn’t start · ", "Invalid: "] where last.hasPrefix(prefix) { return String(last.dropFirst(prefix.count)) }
        return last.isEmpty ? "Preflight failed (exit \(status))" : last
    }

    /// What Test Connection found for a repository from the editor (saved or not).
    enum RepoProbe: Equatable { case existing(snapshots: Int), empty, failed(String) }

    /// Test Connection for a repository: joins its users (so setup runs only if no backup is using it, and teardown
    /// only if nobody else is), checks destination, server and password, and counts snapshots. Never initializes.
    func testRepository(_ repo: Repo, _ stored: StoredSecrets, step: (Preflight.Step) -> Void) async -> RepoProbe {
        guard let r = try? restic() else { return .failed("restic not found") }
        if repo.hasHooks { step(.setup) }
        let use: RepoUse
        do { use = try await RepoUse.acquire(repo, planID: nil) } catch { return .failed(error.localizedDescription) }
        var result: RepoProbe
        step(.destination)
        if let p = await Preconditions.destinationProblem(repo) {
            result = .failed(p)
        } else if let t = Endpoint.target(for: repo), let p = await { step(.endpoint); return await Endpoint.problem(t) }() {
            result = .failed(p)
        } else {
            step(.repository)
            switch await r.probe(repo: repo, stored: stored) {
            case .notInitialized: result = .empty
            case .failed(let m): result = .failed(m)
            case .ok:
                let n = (try? await r.snapshots(repo: repo, stored: stored).count) ?? 0
                result = .existing(snapshots: n)
            }
        }
        if let note = await use.release(planID: nil), case .existing = result { result = .failed("Connected, but " + note) }
        return result
    }

    /// Creates the repository, with its setup run first (a pool has to be mounted to initialize on it).
    func initRepo(_ repo: Repo, _ stored: StoredSecrets) async throws {
        let use = try await RepoUse.acquire(repo, planID: nil)
        do { try await restic().initRepo(repo: repo, stored: stored) } catch {
            _ = await use.release(planID: nil)
            throw error
        }
        _ = await use.release(planID: nil)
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

    /// Saves a repository (new or edited): typed secrets go to its Keychain slots through macrest-run, slots no
    /// repository uses any more are dropped, and every plan using it picks up the change. Returns false on error.
    @discardableResult
    func saveRepository(_ repo: Repo, stored: StoredSecrets = StoredSecrets()) -> Bool {
        do {
            if repo.password == .stored, let pw = stored.password, !pw.isEmpty {
                try keychainSlot("set", repo.key + "/password", value: pw)
            }
            // An empty field keeps what is stored: the editor never reads stored values back.
            for (k, src) in repo.env where src == .stored {
                if let v = stored.env[k], !v.isEmpty { try keychainSlot("set", repo.key + "/env/" + k, value: v) }
            }
        } catch { alert = error.localizedDescription; return false }
        let old = config.repository(repo.ref)
        config.upsert(repo)
        if let old = old {
            let inUse = config.repositories.reduce(into: Set<String>()) { $0.formUnion(storedSlots($1)) }
            for slot in storedSlots(old).subtracting(inUse) { try? keychainSlot("delete", slot) }
        }
        persistConfig()
        return true
    }

    func savePlan(_ plan: Plan) {
        if let i = config.plans.firstIndex(where: { $0.id == plan.id }) { config.plans[i] = plan } else { config.plans.append(plan) }
        persistConfig()
        notifiedOverdue.remove(plan.id)
        syncAgents()
    }

    /// Removes the plan; its repository stays (other plans, browsing, a later plan may use it).
    func deletePlan(_ plan: Plan) {
        config.plans.removeAll { $0.id == plan.id }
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
