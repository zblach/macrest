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

    /// While a run is active the live files are re-read every second as well, not only on directory events, so the
    /// card keeps moving even if an event is missed. Stops when nothing runs.
    private var liveTimer: Timer?

    func reloadLive() {
        live = Dictionary(RunFiles.active().map { ($0.planID, $0) }, uniquingKeysWith: { a, _ in a })
        if live.isEmpty {
            liveTimer?.invalidate(); liveTimer = nil
        } else if liveTimer == nil {
            liveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.reloadLive() }
            }
        }
        if deferredSync.contains(where: { live[$0] == nil }) { deferredRetries = 0; syncAgents() }
    }

    func renameHost(_ name: String) {
        do { identity = try HostIdentity.rename(to: name) } catch { alert = error.localizedDescription }
    }

    // MARK: launchd

    private var runnerPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/macrest-run").path
    }
    /// macrest-run, the binary that needs Full Disk Access (shown in Finder for dragging into the list).
    var runnerURL: URL { URL(fileURLWithPath: runnerPath) }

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
        let plans = config.plans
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
        guard plan.enabled else { return nil }
        return plan.schedule.next(after: Date())
    }

    // MARK: health

    /// How fresh this plan's newest snapshot is, from the execution log alone (observations and successful runs),
    /// plus anything listed live this session. nil when nothing is known yet.
    func freshness(of plan: Plan) -> Freshness? {
        guard plan.enabled else { return nil }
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
            for p in config.plans where p.repo.key == key {
                History.observe(FreshnessCheck.observation(p, snapshots: s, hosts: identity.all))
            }
            // And the repository as a whole (every host and tag), for its own page.
            History.observe(SnapshotObservation(planID: Self.repoObservationKey(plan.repo), repoKey: key, at: Date(),
                                                count: s.count, newest: s.map(\.time).max()))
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
        for p in config.plans where p.enabled {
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
    func testPlan(_ plan: Plan, step: @escaping (String) -> Void, headsUp: @escaping (HeadsUp.Item) -> Void = { _ in }) async -> String? {
        guard let json = try? JSONEncoder().encode(plan) else { return "Could not encode the plan" }
        var last = ""
        let status: Int32
        do {
            status = try await runRunner(["preflight", "-"], env: ["MACREST_PLAN_JSON": String(decoding: json, as: UTF8.self)]) { line in
                if let item = HeadsUp.decode(line) { headsUp(item); return }
                last = line
                if line.hasPrefix("Preflight · ") { step(line + "…") }
            }
        } catch { return error.localizedDescription }
        if status == 0 { return nil }
        for prefix in ["Couldn’t start · ", "Invalid: "] where last.hasPrefix(prefix) { return String(last.dropFirst(prefix.count)) }
        return last.isEmpty ? "Preflight failed (exit \(status))" : last
    }

    /// Runs macrest-run as its own responsible process (so privacy prompts and grants are macrest-run's, never the
    /// app's, DECISIONS 28), feeding each stdout line to `line`. Returns the exit status.
    func runRunner(_ args: [String], env extra: [String: String], line: (String) -> Void) async throws -> Int32 {
        let runner = URL(fileURLWithPath: runnerPath)
        guard FileManager.default.isExecutableFile(atPath: runner.path) else { throw ResticError(message: "macrest-run is not bundled with this build") }
        var env = ProcessInfo.processInfo.environment
        for (k, v) in extra { env[k] = v }
        let sp = try SpawnedProcess.launch(runner.path, args, env: env)
        let lines = Locked<[String]>([])
        // Lines are collected on the reader's thread and delivered here, on the caller's actor.
        async let drained: Void = PipeLines.read(sp.stdout) { l in lines.with { $0.append(l) } }
        async let errDrained: Void = PipeLines.read(sp.stderr) { _ in }
        var delivered = 0
        while true {
            let batch = lines.with { Array($0[delivered...]) }
            batch.forEach(line); delivered += batch.count
            if sp.hasExited { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        await drained; await errDrained
        lines.with { Array($0[delivered...]) }.forEach(line)
        return await sp.wait()
    }

    /// Test Connection for a repository (saved or not), run by macrest-run (`test-repo`): it joins the repository's
    /// users (setup only if no backup is using it, teardown only if nobody else is), checks destination, server and
    /// password, and counts every snapshot. Never initializes.
    func testRepository(_ repo: Repo, _ stored: StoredSecrets, step: @escaping (String) -> Void) async -> RepositoryTest.Result {
        var result: RepositoryTest.Result?
        do {
            let env = try ResticBroker.request(repo: repo, stored: stored, base: [:])
            let status = try await runRunner(["test-repo", "-"], env: env) { line in
                if let r = RepositoryTest.decode(line) { result = r } else if line.hasPrefix("Preflight · ") { step(line + "…") }
            }
            return result ?? .failed("Test ended without a result (exit \(status))")
        } catch { return .failed(error.localizedDescription) }
    }

    /// Creates the repository (macrest-run `init-repo`), with its setup run first: a pool has to be mounted to
    /// initialize on it.
    func initRepo(_ repo: Repo, _ stored: StoredSecrets) async throws {
        var last = ""
        let env = try ResticBroker.request(repo: repo, stored: stored, base: [:])
        let status = try await runRunner(["init-repo", "-"], env: env) { last = $0 }
        if status != 0 { throw ResticError(message: last.isEmpty ? "Initialize failed (exit \(status))" : last) }
    }

    // MARK: config edits

    private func persistConfig() { ConfigStore.save(config) }

    func setResticPath(_ path: String) {
        config.resticPath = path.isEmpty ? nil : path
        persistConfig()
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
            let inUse = config.repositories.reduce(into: Set<String>()) { $0.formUnion($1.storedSlots) }
            for slot in old.storedSlots.subtracting(inUse) { try? keychainSlot("delete", slot) }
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
        config.deletePlan(plan.id)
        notifiedOverdue.remove(plan.id)
        if !config.plans.contains(where: { $0.repo.key == plan.repo.key }) {
            snapshotCache[plan.repo.key] = nil
            snapshotErrors[plan.repo.key] = nil
        }
        persistConfig()
        syncAgents()
    }

    /// Removes a repository from macrest (refused while backups use it, unless `cascade`). Only macrest's own
    /// Keychain values for it are deleted; picked Keychain items and the repository's contents are never touched.
    func deleteRepository(_ repo: Repo, cascade: Bool) {
        do {
            let (removed, slots) = try config.deleteRepository(repo.ref, cascade: cascade)
            for slot in slots { try? keychainSlot("delete", slot) }
            for id in removed { notifiedOverdue.remove(id) }
            snapshotCache[repo.key] = nil
            snapshotErrors[repo.key] = nil
            persistConfig()
            if !removed.isEmpty { syncAgents() }
        } catch Config.DeleteRefusal.inUse(let plans) {
            alert = "“\(repo.displayName)” is used by " + plans.joined(separator: ", ") + ". Delete those backups first, or delete them together."
        } catch { alert = error.localizedDescription }
    }

    /// Observations for a repository as a whole are keyed apart from plans'.
    static func repoObservationKey(_ repo: Repo) -> String { "repo:" + repo.ref }

    /// "212 snapshots · as of today 10:31" for a repository, from its last listing.
    func repositorySummary(_ repo: Repo) -> String? {
        guard let o = observations[Self.repoObservationKey(repo)] else { return nil }
        let today = Calendar.current.isDateInToday(o.at)
        return "\(o.count) snapshot\(o.count == 1 ? "" : "s") · as of \(today ? "today " : "")"
            + o.at.formatted(date: today ? .omitted : .abbreviated, time: .shortened)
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
            var env = ProcessInfo.processInfo.environment
            env["MACREST_HOME"] = home
            ManualRun.request(plan.id)
            // Its own responsible process, like a launchd-started run (DECISIONS 28).
            do { _ = try SpawnedProcess.launch(runnerPath, ["run", plan.id], env: env) } catch {
                ManualRun.cancel(plan.id); alert = "Could not start the backup: \(error.localizedDescription)"
            }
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
