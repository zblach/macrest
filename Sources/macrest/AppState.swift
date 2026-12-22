import AppKit
import ServiceManagement
import SwiftUI
import MacrestCore

/// Management and status layer. Reads what the headless runners write (event log, live run files)
/// and reacts to file changes; it never runs a backup itself.
@MainActor
final class AppState: ObservableObject {
    @Published private(set) var inputs = StatusInputs(config: ConfigStore.load()) {
        didSet { states.removeAll(keepingCapacity: true) }
    }
    private var states: [String: PlanState] = [:]
    var config: Config {
        get { inputs.config }
        set { inputs.config = newValue }
    }
    var history: [OperationRecord] { inputs.history }
    var live: [String: RunStatus] { inputs.live }
    var operations: [OperationRecord] {
        history.filter { $0.status == .running && ($0.kind == .check || $0.kind == .restore) }
    }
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
    var grants: Privacy.Grants { inputs.grants }
    private var checkingAccess = Set<String>()

    private func checkAccess(_ plan: Plan, then: PrivacyAsk.Then) {
        guard checkingAccess.insert(plan.id).inserted else { return }
        Task {
            defer { checkingAccess.remove(plan.id) }
            let decision = await commands.privacyDecision(Privacy.requirements(plan.paths), grants: grants)
            guard config.plans.contains(plan), !isBackingUp(plan) else { return }
            if let ask = Privacy.ask(decision, plan: plan.name) {
                privacyAsk = PrivacyAsk(plan: plan, ask: ask, then: then)
            } else if then == .backup {
                backupNow(plan, confirmed: true)
            }
        }
    }
    var cleaning: Set<String> { inputs.cleaning }

    /// Everything the app asks for goes through here (DECISIONS 35).
    let commands = Commands.bundled()
    let snapshotFolders = SnapshotFolders()
    private var watchers: [AnyObject] = []
    private let workers = WorkerObserver()
    private var historyObserver: HistoryObserver?
    private var expiryTask: Task<Void, Never>?
    private var notifiedOverdue: Set<String> = []
    /// This install's snapshot host name and older names; see `HostIdentity`.
    @Published private(set) var identity = HostIdentity.current()

    @Published var preparingSample = false

    init() {
        if !SampleSession.active { Notifier.requestAuth() }
        // The app only reads the execution log; what it records goes to macrest-run (DECISIONS 33).
        History.readOnly = true
        let commands = self.commands
        History.forwarder = { events in commands.record(events) }
        // Create or convert the log once at launch (macrest-run is its only writer), then read it again.
        Task { [weak self] in await commands.prepareHistory(); self?.reloadHistory() }
        watchers = [
            StatusStore.watchRuns { [weak self] in Task { @MainActor in self?.reloadLive() } },
        ]
        historyObserver = HistoryObserver { [weak self] in Task { @MainActor in self?.reloadHistory() } }
        DistributedNotificationCenter.default().addObserver(forName: ConfigStore.changed, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reloadHistory() }
        }
        reloadHistory()
        refreshScheduler(firstLaunch: true)
        if SampleSession.active, !resticMissing, let plan = config.plan(matching: "demo-notes") {
            preparingSample = true
            Task {
                defer { preparingSample = false }
                do { try await DemoSeed.snapshot(plan, commands: commands) }
                catch { alert = "Couldn’t prepare the sample snapshot. \(error.localizedDescription)" }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reloadHistory(); self?.refreshScheduler() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reloadHistory() }
        }
        for event in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.reloadHistory() }
            }
        }
    }

    func state(_ plan: Plan) -> PlanState {
        if let value = states[plan.id] { return value }
        let value = inputs.state(plan)
        states[plan.id] = value
        return value
    }
    func waiting(_ plan: Plan) -> String? {
        state(plan).waitingFor.map { PlanHealth.waiting($0).text }
    }

    func reloadHistory() {
        let snapshot = StatusStore.load()
        let configChanged = snapshot.config.loadError != config.loadError || snapshot.config.loadFailed != config.loadFailed
        workers.watch(snapshot.history) { [weak self] in self?.reloadHistory() }
        inputs = snapshot
        if configChanged { refreshScheduler() }
        notifiedOverdue.formIntersection(Set(overduePlans.map(\.id)))
        scheduleExpiry()
    }

    func reloadLive() {
        var snapshot = inputs
        snapshot.refreshLive()
        if snapshot.cleaning != cleaning {
            workers.watch(snapshot.history) { [weak self] in self?.reloadHistory() }
        }
        inputs = snapshot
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
        syncErrors = Scheduler.blockers(configLoadFailed: config.loadFailed, configError: config.loadError, demo: demoHome != nil, bundlePath: Bundle.main.bundleURL.path)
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

    func isBackingUp(_ plan: Plan) -> Bool { state(plan).running }
    func liveProgress(_ plan: Plan) -> BackupProgress? { state(plan).execution?.progress }

    func freshness(of plan: Plan) -> Freshness? { state(plan).freshness }
    func snapshotSummary(_ plan: Plan) -> String? { Status.snapshotSummary(plan, inputs) }
    func health(of plan: Plan) -> PlanHealth { state(plan).health }
    var failedPlans: [Plan] { config.plans.filter { !state($0).paused && state($0).health.isFailure } }
    var overduePlans: [Plan] { config.plans.filter { !state($0).paused && state($0).health.isOverdue } }
    var lastRunSummary: String { Status.lastRunSummary(inputs) }
    var overview: Status.Overview { Status.overview(inputs, scheduler: scheduler) }

    // MARK: repository access

    func snapshots(_ plan: Plan) async throws -> [Snapshot] {
        try await commands.listSnapshots(plan.repo, config: config, hosts: identity.all)
    }

    /// One-shot refresh for the next schedule, retry, freshness or maintenance deadline.
    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard let when = Status.nextExpiry(inputs) else { return }
        expiryTask = Task { [weak self] in
            let secs = max(1, when.timeIntervalSinceNow + 1)
            try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            guard !Task.isCancelled, let self = self else { return }
            self.inputs.now = Date()
            self.notifyOverdue()
            self.scheduleExpiry()
        }
    }

    private func notifyOverdue() {
        guard !SampleSession.active, History.available else { return }  // an unreadable log is "unknown", not overdue
        for p in overduePlans where notifiedOverdue.insert(p.id).inserted {
            Notifier.post("Backup overdue: \(p.name)", health(of: p).text, planID: p.id)
        }
    }

    func ls(_ plan: Plan, snapshot: String, path: String) async throws -> [Node] {
        try await commands.ls(plan.repo, snapshot: snapshot, path: path, resticPath: config.resticPath)
    }


    /// A plan's Test from the editor (macrest-run, with its own access). nil when it would start.
    func testPlan(_ plan: Plan, access: (AccessIssue?) -> Void = { _ in }, step: @escaping (String) -> Void, headsUp: @escaping (HeadsUp.Item) -> Void = { _ in }) async -> String? {
        await commands.testPlan(plan, access: access, step: step, headsUp: headsUp)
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

    func savePlan(_ plan: Plan, offerTest: Bool, rotation: [String] = []) {
        if !rotation.isEmpty || plan.rotationID != nil {
            commands.saveRotation(plan, destinations: [plan.repositoryID] + rotation, in: &config)
            reloadHistory()
            if plan.id.isEmpty, offerTest, let saved = config.plans.first(where: { $0.name == plan.name }) { checkAccess(saved, then: .test) }
            return
        }
        let isNew = commands.savePlan(plan, in: &config)
        reloadHistory()
        // A new backup that will need a grant: offer the test now, rather than at its first scheduled run.
        if isNew, offerTest, let saved = config.plans.last { checkAccess(saved, then: .test) }
        notifiedOverdue.remove(plan.id)
    }

    /// Removes the plan; its repository stays (other plans, browsing, a later plan may use it).
    func deletePlan(_ plan: Plan) {
        commands.deletePlan(plan.id, in: &config)
        notifiedOverdue.remove(plan.id)
    }

    /// Removes a repository from macrest (refused while backups use it, unless `cascade`).
    func deleteRepository(_ repo: Repo, cascade: Bool) {
        do {
            for id in try commands.deleteRepository(repo.ref, cascade: cascade, in: &config) { notifiedOverdue.remove(id) }
        } catch Config.DeleteRefusal.inUse(let plans) {
            alert = "“\(repo.displayName)” is used by " + plans.joined(separator: ", ") + ". Choose a different destination for those backups first."
        } catch { alert = error.localizedDescription }
    }

    func decideRetention(_ p: RetentionPreview, _ d: RetentionGuard.Decision) { commands.decideRetention(p, d, in: &config) }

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

    func setPaused(_ paused: Bool, for plan: Plan) {
        Task {
            do {
                let code = try await commands.runRunner([paused ? "pause" : "resume", plan.id], env: [:]) { _ in }
                if code != 0 { alert = "Could not change the schedule for “\(plan.name)”." }
            } catch { alert = error.localizedDescription }
            reloadHistory()
        }
    }

    func backupNow(_ plan: Plan, confirmed: Bool = false) {
        guard !plan.repo.hasHooks else { alert = Repo.reviewMessage; return }
        if let missing = plan.missingVolume { alert = "Connect " + missing + " to start this backup."; return }
        if !confirmed { checkAccess(plan, then: .backup); return }
        do { try commands.backupNow(plan.id) } catch { alert = "Could not start the backup: \(error.localizedDescription)" }
    }

    func stop(_ plan: Plan) { stop(planID: plan.id) }
    func stop(planID: String) {
        if let s = live[planID] { commands.stop(s) }
    }

    // MARK: UI-initiated operations (restore, check)

    private func start(_ operation: RepositoryOperation, for plan: Plan) {
        do { try commands.start(operation, at: plan.repo) }
        catch { alert = error.localizedDescription }
    }
    func runCheck(_ plan: Plan) { start(.check, for: plan) }
    func restore(plan: Plan, snapshot: Snapshot, includes: [String], target: String) {
        start(.restore(snapshot: snapshot.id, includes: includes, target: target), for: plan)
    }
}
