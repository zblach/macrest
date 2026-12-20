import AppKit
import ServiceManagement
import SwiftUI
import MacrestCore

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
    /// Restore or check running in this process, mirrored from `ops` for the views.
    @Published private(set) var run: RunState = .idle
    private let ops = Operations()
    /// Problems that stop schedules (an unreadable config, a temporary copy of the app, demo data).
    @Published var syncErrors: [String] = []
    /// Whether scheduled backups can happen: macrest's background item, as System Settings › Login Items has it.
    @Published private(set) var scheduler: Scheduler.State = .on
    @Published var alert: String?
    /// The up-front privacy warning, before the first Test or Back Up Now that needs a grant (DECISIONS 28).
    struct PrivacyAsk: Identifiable { let id = UUID(); let plan: Plan; let ask: Privacy.Ask; let then: Then
        enum Then { case backup, test } }
    @Published var privacyAsk: PrivacyAsk?
    /// What macrest-run is known to have, from its `privacy` events.
    @Published private(set) var grants = Privacy.Grants()
    func privacyDecision(_ plan: Plan) -> Privacy.Decision { Privacy.decide(Privacy.requirements(plan.paths), grants) }
    /// Snapshot lists fetched this session (keyed by `Repo.key`), only when the user opens something that needs them
    /// (the Snapshots tab, restore). Never at launch, wake or save: that would read secrets (DECISIONS 26).
    @Published private(set) var snapshotCache: [String: [Snapshot]] = [:]
    /// The latest recorded observation per plan (from history): what health and counts are computed from.
    @Published private(set) var observations: [String: SnapshotObservation] = [:]
    /// Plans whose cleanup (forget/prune) is still outstanding after a backup, from history.
    @Published private(set) var cleanup: [String: CleanupState.Pending] = [:]
    @Published private(set) var snapshotErrors: [String: String] = [:]
    /// Moves only when a plan's deadline passes (one-shot timer) or the Mac wakes; it is not a poll.
    @Published private(set) var now = Date()

    /// Everything the app asks for goes through here (DECISIONS 35).
    let commands = Commands.bundled()
    private var watchers: [AnyObject] = []
    private var historyObserver: HistoryObserver?
    private var expiryTask: Task<Void, Never>?
    private var notifiedOverdue: Set<String> = []
    /// This install's snapshot host name and older names; see `HostIdentity`.
    @Published private(set) var identity = HostIdentity.current()
    /// Plans whose agent update waits for their running backup to finish.

    init() {
        Notifier.requestAuth()
        ops.onChange = { [weak self] in self?.run = self?.ops.state ?? .idle }
        // The app only reads the execution log; what it records goes to macrest-run (DECISIONS 33).
        History.readOnly = true
        let commands = self.commands
        History.forwarder = { events in commands.record(events) }
        // Create or convert the log once at launch (macrest-run is its only writer), then read it again.
        Task { [weak self] in await commands.prepareHistory(); self?.reloadHistory() }
        reloadHistory()
        reloadLive()
        watchers = [
            StatusStore.watchRuns { [weak self] in Task { @MainActor in self?.reloadLive() } },
        ]
        historyObserver = HistoryObserver { [weak self] in Task { @MainActor in self?.reloadHistory() } }
        refreshScheduler(firstLaunch: true)
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshScheduler() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.now = Date(); self?.scheduleExpiry() }
        }
        scheduleExpiry()
    }

    func reloadHistory() {
        let i = StatusStore.load(now: now, snapshots: snapshotCache)
        history = i.history; observations = i.observations; cleanup = i.cleanup; grants = i.grants
        scheduleExpiry()
    }

    /// While a run is active the live files are re-read every second as well, not only on directory events, so the
    /// card keeps moving even if an event is missed. Stops when nothing runs.
    private var liveTimer: Timer?

    func reloadLive() {
        live = StatusStore.liveRuns()
        if live.isEmpty {
            liveTimer?.invalidate(); liveTimer = nil
        } else if liveTimer == nil {
            liveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.reloadLive() }
            }
        }
    }

    func renameHost(_ name: String) {
        do { identity = try HostIdentity.rename(to: name) } catch { alert = error.localizedDescription }
    }

    // MARK: launchd

    /// macrest-run, the binary that needs Full Disk Access (shown in Finder for dragging into the list).
    var runnerURL: URL { URL(fileURLWithPath: commands.runner) }

    private var agent: SMAppService { SMAppService.agent(plistName: Scheduler.plistName) }
    private static let registeredKey = "schedulerRegistered"

    /// macrest's one background item (DECISIONS 20). It is registered once, the first time macrest is set up, or when
    /// someone turns scheduling on here; after that its switch in System Settings › Login Items is the user's, and
    /// macrest never re-registers it behind their back. Read again whenever the app comes forward.
    func refreshScheduler(firstLaunch: Bool = false) {
        syncErrors = Scheduler.blockers(configLoadFailed: config.loadFailed, demo: demoHome != nil, bundlePath: Bundle.main.bundleURL.path)
        guard Scheduler.canRegister(syncErrors, configLoadFailed: config.loadFailed) else { return }
        if firstLaunch, !UserDefaults.standard.bool(forKey: Self.registeredKey) {
            if (try? agent.register()) != nil || agent.status == .requiresApproval {
                UserDefaults.standard.set(true, forKey: Self.registeredKey)
            }
        }
        scheduler = Scheduler.state(Self.agentStatus(agent.status))
        Scheduler.recordObserved(scheduler)
    }

    /// Turning scheduling on from macrest: register (again) if it isn't, else open Login Items for the switch.
    func turnOnScheduling() {
        if agent.status == .notRegistered || agent.status == .notFound {
            do { try agent.register(); UserDefaults.standard.set(true, forKey: Self.registeredKey) } catch {
                alert = "Couldn’t set up the background item: \(error.localizedDescription)"
            }
        }
        if agent.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        refreshScheduler()
    }
    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    static func agentStatus(_ s: SMAppService.Status) -> Scheduler.AgentStatus {
        switch s {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        default: return .notFound
        }
    }

    var resticMissing: Bool { !commands.resticAvailable(config.resticPath) }

    func isBackingUp(_ plan: Plan) -> Bool { live[plan.id] != nil }
    func liveProgress(_ plan: Plan) -> BackupProgress? { live[plan.id]?.progress }

    /// What status is computed from, as the app holds it now (the same inputs `macrest-run status` loads).
    var inputs: StatusInputs {
        StatusInputs(config: config, history: history, observations: observations, cleanup: cleanup, live: live,
                     hosts: identity.all, snapshots: snapshotCache, grants: grants, historyAvailable: History.available, now: now)
    }
    func nextRun(for plan: Plan) -> Date? { Status.nextRun(plan, now: Date()) }
    func freshness(of plan: Plan) -> Freshness? { Status.freshness(plan, inputs) }
    func snapshotSummary(_ plan: Plan) -> String? { Status.snapshotSummary(plan, inputs) }
    func health(of plan: Plan) -> PlanHealth { Status.health(plan, inputs) }
    var failedPlans: [Plan] { let i = inputs; return config.plans.filter { Status.health($0, i).isFailure } }
    var overduePlans: [Plan] { let i = inputs; return config.plans.filter { Status.health($0, i).isOverdue } }
    var lastRunSummary: String { Status.lastRunSummary(inputs) }
    var overview: Status.Overview { Status.overview(inputs, scheduler: scheduler) }

    // MARK: repository access

    func snapshots(_ plan: Plan) async throws -> [Snapshot] {
        let key = plan.repo.key
        do {
            let s = try await commands.listSnapshots(plan.repo, config: config, hosts: identity.all)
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

    /// One-shot timer for the earliest moment a currently-fresh plan becomes overdue.
    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard let when = Status.nextExpiry(inputs) else { return }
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
        guard History.available else { return }  // an unreadable log is "unknown", not overdue
        for p in overduePlans where notifiedOverdue.insert(p.id).inserted {
            Notifier.post("Backup overdue: \(p.id)", health(of: p).text)
        }
    }

    func ls(_ plan: Plan, snapshot: String, path: String) async throws -> [Node] {
        try await commands.ls(plan.repo, snapshot: snapshot, path: path, resticPath: config.resticPath)
    }

    func probe(_ repo: Repo, _ stored: StoredSecrets) async -> ProbeResult {
        await commands.probe(repo, stored, resticPath: config.resticPath)
    }

    /// A plan's Test from the editor (macrest-run, with its own access). nil when it would start.
    func testPlan(_ plan: Plan, step: @escaping (String) -> Void, headsUp: @escaping (HeadsUp.Item) -> Void = { _ in }) async -> String? {
        await commands.testPlan(plan, step: step, headsUp: headsUp)
    }

    func testRepository(_ repo: Repo, _ stored: StoredSecrets, step: @escaping (String) -> Void) async -> RepositoryTest.Result {
        await commands.testRepository(repo, stored, step: step)
    }

    func initRepo(_ repo: Repo, _ stored: StoredSecrets) async throws {
        try await commands.initRepository(repo, stored)
    }

    // MARK: config edits

    func setResticPath(_ path: String) { commands.setResticPath(path, in: &config) }

    /// Saves a repository (new or edited): typed secrets go to its Keychain slots through macrest-run, slots no
    /// repository uses any more are dropped, and every plan using it picks up the change. Returns false on error.
    @discardableResult
    func saveRepository(_ repo: Repo, stored: StoredSecrets = StoredSecrets()) -> Bool {
        do { try commands.saveRepository(repo, stored: stored, in: &config); return true } catch {
            alert = error.localizedDescription; return false
        }
    }

    func savePlan(_ plan: Plan) {
        let isNew = commands.savePlan(plan, in: &config)
        // A new backup that will need a grant: offer the test now, rather than at its first scheduled run.
        if isNew, let a = Privacy.ask(privacyDecision(plan), plan: plan.id) { privacyAsk = PrivacyAsk(plan: plan, ask: a, then: .test) }
        notifiedOverdue.remove(plan.id)
    }

    /// Removes the plan; its repository stays (other plans, browsing, a later plan may use it).
    func deletePlan(_ plan: Plan) {
        commands.deletePlan(plan.id, in: &config)
        notifiedOverdue.remove(plan.id)
        if !config.plans.contains(where: { $0.repo.key == plan.repo.key }) {
            snapshotCache[plan.repo.key] = nil
            snapshotErrors[plan.repo.key] = nil
        }
    }

    /// Removes a repository from macrest (refused while backups use it, unless `cascade`).
    func deleteRepository(_ repo: Repo, cascade: Bool) {
        do {
            for id in try commands.deleteRepository(repo.ref, cascade: cascade, in: &config) { notifiedOverdue.remove(id) }
            snapshotCache[repo.key] = nil
            snapshotErrors[repo.key] = nil
        } catch Config.DeleteRefusal.inUse(let plans) {
            alert = "“\(repo.displayName)” is used by " + plans.joined(separator: ", ") + ". Delete those backups first, or delete them together."
        } catch { alert = error.localizedDescription }
    }

    /// "Clean Up Now": the repository's cleanup, ignoring the backoff (macrest-run, its own responsible process).
    func cleanUpNow(_ repo: Repo) {
        do { try commands.cleanUpNow(repo) } catch { alert = "Could not start cleanup: \(error.localizedDescription)" }
    }

    /// Observations for a repository as a whole are keyed apart from plans'.


    /// "212 snapshots · as of today 10:31" for a repository, from its last listing.
    func repositorySummary(_ repo: Repo) -> String? { Status.repositorySummary(repo, inputs) }

    // MARK: backups (delegated to launchd / macrest-run)

    /// Set when running against demo/test data (`MACREST_HOME`): launchd is never touched.
    private var demoHome: String? {
        ProcessInfo.processInfo.environment["MACREST_HOME"].flatMap { $0.isEmpty ? nil : $0 }
    }

    func backupNow(_ plan: Plan, confirmed: Bool = false) {
        if !confirmed, let a = Privacy.ask(privacyDecision(plan), plan: plan.id) {
            privacyAsk = PrivacyAsk(plan: plan, ask: a, then: .backup)
            return
        }
        do { try commands.backupNow(plan.id) } catch { alert = "Could not start the backup: \(error.localizedDescription)" }
    }

    func stop(_ plan: Plan) { stop(planID: plan.id) }
    func stop(planID: String) {
        if let s = live[planID] { commands.stop(s) }
    }

    // MARK: UI-initiated operations (restore, check)

    func cancelCurrent() { ops.cancelCurrent() }

    func runCheck(_ plan: Plan) { ops.check(plan.repo, title: plan.id, commands: commands, resticPath: config.resticPath) }

    func restore(plan: Plan, snapshot: Snapshot, includes: [String], target: String) {
        ops.restore(plan.repo, snapshot: snapshot, includes: includes, target: target, commands: commands, resticPath: config.resticPath)
    }
}
