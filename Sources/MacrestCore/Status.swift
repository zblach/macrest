import Foundation

/// What every screen shows, computed from durable state alone (config, the execution log, the live run files): the
/// app, `macrest-run status` and any future front end render the same values (DECISIONS 35). No AppKit, no SwiftUI:
/// a front end maps `Tone` to its own colours.

/// The one status vocabulary: sidebar, detail header, history rows, menu bar and the legend (DECISIONS 22).
public enum Tone: String, CaseIterable, Codable, Sendable {
    case scheduled, busy, ok, headsUp, needsYou, cancelled, paused, skipped

    /// Shape carries the meaning as well as colour (road-sign logic): octagon = stop, needs you; inverted triangle =
    /// yield, heads-up; square = scheduled; circles = everything routine. SF Symbol names, plus `macrest.yield`
    /// (an inverted triangle with "!", which SF Symbols lacks).
    public var symbol: String {
        switch self {
        case .scheduled: return "calendar.badge.clock"
        case .busy: return "arrow.triangle.2.circlepath"
        case .ok: return "checkmark"
        case .headsUp: return Tone.yieldSymbol
        case .needsYou: return "exclamationmark.octagon.fill"
        case .cancelled: return "xmark"
        case .paused: return "pause"
        case .skipped: return "forward.end"
        }
    }
    public static let yieldSymbol = "macrest.yield"

    public var label: String {
        switch self {
        case .scheduled: return "Scheduled"
        case .busy: return "In progress"
        case .ok: return "OK"
        case .headsUp: return "Heads-up"
        case .needsYou: return "Needs you"
        case .cancelled: return "Cancelled"
        case .paused: return "Paused"
        case .skipped: return "Skipped"
        }
    }
    public var meaning: String {
        switch self {
        case .scheduled: return "Set up and waiting for its first run."
        case .busy: return "macrest is working on it right now."
        case .ok: return "Last run succeeded and the snapshot is recent."
        case .headsUp: return "A run failed or couldn’t start, or backed up but something after it didn’t finish (cleanup, unreadable files). Usually fixes itself."
        case .needsYou: return "Halted after runs kept failing, overdue (no recent snapshot), or retention not running for days. Won’t fix itself."
        case .cancelled: return "You stopped it."
        case .paused: return "Turned off by you."
        case .skipped: return "A run was deliberately not started."
        }
    }
}

/// A plan's state: live run first, then the last finished backup, cross-checked against what the repository showed.
public enum PlanHealth: Equatable {
    case neverRun, queued, running, stopping, cleaning, reviewDestination
    case ok(Date)
    /// Backed up, with warnings: cleanup pending, files unreadable, heads-ups (summary, warnings).
    case okWithWarnings(Date, String, [String])
    /// Cleanup has kept failing (5 attempts or 3 days): retention isn't running and the repository keeps growing.
    case cleanupStuck(Date, String)
    case repeatedPartial(Int)
    case failed(Date, String)
    /// Setup or a preflight check failed, so restic never ran (DECISIONS 23). Carries the reason.
    case couldntStart(Date, String)
    /// Several failed runs in a row: scheduled ticks only probe and resume on their own (see HaltPolicy).
    case halted(Date, String, Int)
    case cancelled(runtime: TimeInterval?)
    case skipped(Date)
    /// The repository has no recent enough snapshot for this plan (last one at the given date, if any).
    case overdue(Date?)
    case waiting(String)

    private static func rel(_ d: Date, _ now: Date) -> String {
        RelativeDateTimeFormatter().localizedString(for: d, relativeTo: now)
    }

    public static func cancellationDetail(_ runtime: TimeInterval?) -> String {
        guard let runtime, runtime.isFinite, runtime >= 0 else { return CopyText.get("duration.unavailable", "Duration unavailable") }
        guard runtime >= 1 else { return CopyText.get("duration.short", "Ran for less than a second") }
        let seconds = Int(runtime)
        let units = [(seconds / 3600, CopyText.get("duration.hours", "%@ hr")),
                     (seconds / 60 % 60, CopyText.get("duration.minutes", "%@ min")),
                     (seconds % 60, CopyText.get("duration.seconds", "%@ sec"))]
        let duration = units.filter { $0.0 > 0 }.prefix(2).map {
            String(format: $0.1, locale: Locale.current, $0.0.formatted())
        }.joined(separator: " ")
        return CopyText.get("duration.elapsed", "Ran for %@", duration)
    }

    public var text: String { text(now: Date()) }
    public func text(now: Date) -> String {
        switch self {
        case .waiting(let name): return CopyText.get("health.waiting", "Waiting for %@", name)
        case .neverRun: return CopyText.get("health.never", "Never run")
        case .cleaning: return CopyText.get("health.cleaning", "Cleaning up destination…")
        case .reviewDestination: return Repo.reviewMessage
        case .queued: return CopyText.get("health.queued", "Queued")
        case .running: return CopyText.get("health.running", "Backing up…")
        case .stopping: return CopyText.get("health.stopping", "Stopping…")
        case .ok(let d): return CopyText.get("health.ok", "OK · %@", Self.rel(d, now))
        case .okWithWarnings(let d, _, let w):
            return CopyText.get("health.warning", "Backed up · %@ · %@", Self.rel(d, now), w.first ?? "")
        case .cleanupStuck(let since, _):
            return CopyText.get("health.stuck", "Retention hasn’t run since %@", since.formatted(date: .abbreviated, time: .omitted))
        case .repeatedPartial(let count):
            return CopyText.get("health.partial", "Incomplete snapshots in a row · %@", count.formatted())
        case .failed(let d, _): return CopyText.get("health.failed", "Failed · %@", Self.rel(d, now))
        case .couldntStart(_, let why): return CopyText.get("health.startFailed", "Couldn’t start · %@", why)
        case .halted(_, _, let n): return CopyText.get("health.halted", "Halted after %@ failures", n.formatted())
        case .cancelled(let runtime): return CopyText.get("health.cancelled", "Cancelled · %@", Self.cancellationDetail(runtime))
        case .skipped(let d): return CopyText.get("health.skipped", "Skipped · %@", Self.rel(d, now))
        case .overdue(let d):
            return d.map { CopyText.get("health.overdue", "Overdue · last snapshot %@", Self.rel($0, now)) }
                ?? CopyText.get("health.missing", "No matching snapshot found")
        }
    }
    public var tone: Tone {
        switch self {
        case .neverRun, .waiting: return .scheduled
        case .reviewDestination: return .needsYou
        case .queued, .running, .stopping, .cleaning: return .busy
        case .ok: return .ok
        case .okWithWarnings: return .headsUp
        case .cleanupStuck, .repeatedPartial: return .needsYou
        case .failed, .couldntStart: return .headsUp
        case .halted, .overdue: return .needsYou
        case .cancelled: return .cancelled
        case .skipped: return .skipped
        }
    }
    public var symbol: String {
        switch self {
        case .queued, .waiting: return "hourglass"
        case .stopping: return "stop.circle.fill"
        default: return tone.symbol
        }
    }
    /// In progress: the symbol turns.
    public var spins: Bool { self == .running || self == .cleaning }
    /// Failed, couldn't start, halted or stuck cleanup: what the menu bar counts.
    public var isFailure: Bool {
        switch self { case .failed, .couldntStart, .halted, .cleanupStuck, .repeatedPartial: return true; default: return false }
    }
    public var isOverdue: Bool { if case .overdue = self { return true } else { return false } }
}

/// Everything status is computed from.
public struct StatusInputs {
    public var config: Config
    public var history: [OperationRecord] { didSet { backups = Self.index(history) } }
    fileprivate var backups: [String: [OperationRecord]]
    private static func index(_ records: [OperationRecord]) -> [String: [OperationRecord]] {
        Dictionary(grouping: records.filter { $0.kind == .backup }, by: { $0.planID ?? "" })
    }
    public var volumes = MountedVolumes(roots: [:])
    fileprivate var requests: [String: [History.Intent]] = [:]
    var scheduling = [String: History.ScheduleControl]()
    fileprivate var reservations: [Int64: Date] = [:]
    public func state(_ plan: Plan) -> PlanState { PlanState(plan, self) }
    public func canVerify(_ repo: Repo) -> Bool { !cleaning.contains(repo.key) && !repo.hasHooks }
    public func canClean(_ repo: Repo) -> Bool {
        canVerify(repo) && config.plans(using: repo.ref).contains { cleanup[$0.id] != nil }
    }
    public func busy(_ repo: Repo) -> Bool {
        cleaning.contains(repo.key) || history.contains { $0.repoID == repo.ident && $0.status == .running }
    }

    public mutating func refreshLive() {
        live = StatusStore.liveRuns().filter { id, run in
            backups[id]?.contains { $0.id == run.opID && $0.pid == run.pid && $0.status == .running } == true
        }
        cleaning = RunFiles.activeCleanups()
    }

    init(config: Config, projection: History.Projection, intents: [History.Intent], now: Date = Date()) {
        self.init(config: config, history: projection.runs(limit: .max), observations: projection.observations(in: config),
                  intents: intents, historyAvailable: History.available, now: now)
        reservations = projection.reservations
        scheduling = projection.scheduling
    }
    public var observations: [String: SnapshotObservation]
    public var cleanup: [String: CleanupState.Pending]
    /// Removals waiting for a decision (DECISIONS 38).
    public var holds: [String: RetentionPreview]
    public var cleaning: Set<String> = []
    public var live: [String: RunStatus]
    public var hosts: [String]
    public var grants: Privacy.Grants
    public var historyAvailable: Bool
    public var now: Date
    public init(config: Config, history: [OperationRecord] = [], observations: [String: SnapshotObservation] = [:],
                cleanup: [String: CleanupState.Pending] = [:], holds: [String: RetentionPreview] = [:], live: [String: RunStatus] = [:], hosts: [String] = [],
                grants: Privacy.Grants = Privacy.Grants(), intents: [History.Intent] = [], historyAvailable: Bool = true,
                now: Date = Date()) {
        backups = Self.index(history)
        requests = Dictionary(grouping: intents, by: \.planID)
        self.config = config; self.history = history; self.observations = observations; self.cleanup = cleanup; self.holds = holds
        self.live = live; self.hosts = hosts; self.grants = grants
        self.historyAvailable = historyAvailable; self.now = now
    }
}

/// One destination-scoped projection. Execution, maintenance and protection
/// remain independent even when a surface can show only one health label.
public struct PlanState {
    let plan: Plan
    public let schedulePaused: Bool
    private let now: Date
    public let lastAttempt: OperationRecord?
    public let lastSuccess: OperationRecord?
    public let execution: RunStatus?
    public let running: Bool
    public let failures: Int
    public let partialStreak: Int
    public let protection: Protection
    public let obligation: Scheduler.Obligation
    public let maintenance: CleanupState.Pending?
    public let hold: RetentionPreview?
    public let cleaning: Bool
    let missingVolume: String?
    let coveredSlot: Date?
    let verifiedThrough: Date?

    init(_ plan: Plan, _ i: StatusInputs) {
        var plan = plan
        let control = i.scheduling[plan.id]
        schedulePaused = control.map { $0 == .paused } ?? plan.legacyPaused
        if case .resumed(let at) = control { plan.scheduleStart = max(plan.scheduleStart ?? .distantPast, at) }
        self.plan = plan
        now = i.now
        let runs = i.backups[plan.id, default: []].filter { $0.repoID == plan.repo.ident }
        lastAttempt = runs.first { $0.status != .running }
        let success = runs.first { $0.status == .success }
        lastSuccess = success
        partialStreak = runs.lazy.filter { $0.status == .success }.prefix { $0.partial == true }.count
        failures = HaltPolicy.consecutiveFailures(planID: plan.id, in: runs)
        let live = i.live[plan.id].flatMap { progress in
            runs.contains { $0.id == progress.opID && $0.status == .running && $0.pid == progress.pid } ? progress : nil
        }
        execution = live
        running = live != nil || runs.contains { $0.status == .running }
        protection = Protection(plan, i, success: success)
        maintenance = i.cleanup[plan.id]
        hold = plan.retentionPaused || plan.repo.hasHooks ? nil : i.holds[plan.id].flatMap { $0.repoKey == plan.repo.ident ? $0 : nil }
        cleaning = i.cleaning.contains(plan.repo.key)
        missingVolume = i.volumes.missing(plan)
        let requests = i.requests[plan.id, default: []].filter {
            $0.repoKey == plan.repo.ident && $0.at >= (plan.scheduleStart ?? .distantPast)
        }
        coveredSlot = requests.compactMap(\.slot).max()
        let observation = i.observations[plan.id].flatMap { $0.repoKey == plan.repo.ident ? $0 : nil }
        verifiedThrough = observation?.coveredThrough
        var owed = schedulePaused ? Scheduler.Obligation(phase: .idle) : Scheduler.replay(plan, intents: requests, runs: runs, observation: observation)
        if let id = owed.intentID, let retry = owed.retryAt, let reserved = i.reservations[id] {
            owed.retryAt = max(retry, reserved.addingTimeInterval(Scheduler.retryInterval))
        }
        obligation = owed
    }

    public enum NextAction: Equatable {
        case paused, running, review, manual, connected, waiting(String), scheduled(Date), retry(Date), pending

        public var date: Date? {
            switch self {
            case .retry(let d), .scheduled(let d): return d
            default: return nil
            }
        }
        public var detail: String? {
            switch self {
            case .retry(let d): return CopyText.get("action.retry", "Retrying %@", d.formatted(date: .abbreviated, time: .shortened))
            case .scheduled(let d): return CopyText.get("action.next", "Next run %@", d.formatted(date: .abbreviated, time: .shortened))
            case .waiting(let name): return PlanHealth.waiting(name).text
            case .pending: return CopyText.get("action.pending", "Backup pending")
            case .paused: return CopyText.get("health.paused", "Paused")
            default: return nil
            }
        }
    }
    public var canStart: Bool { !running && !plan.repo.hasHooks }
    public var canStop: Bool { execution?.stopping == false }
    public var canClean: Bool { maintenance != nil && !cleaning && !plan.repo.hasHooks }
    public var scheduleLabel: String { !schedulePaused ? plan.schedule.summary : CopyText.get("health.paused", "Paused") }
    public var activeRun: RunStatus? { canStop ? execution : nil }
    public var paused: Bool { schedulePaused && !running }
    public var tone: Tone { paused ? .paused : health.tone }
    public var symbol: String { paused ? Tone.paused.symbol : health.symbol }
    public var text: String { paused ? CopyText.get("health.paused", "Paused") : health.text(now: now) }
    public var nextAction: NextAction {
        if running { return .running }
        if paused { return .paused }
        if plan.repo.hasHooks { return .review }
        if plan.schedule.kind == .manual { return .manual }
        if let name = waitingFor { return .waiting(name) }
        if obligation.intentID != nil {
            if let retry = obligation.retryAt, retry > now { return .retry(retry) }
            return .pending
        }
        if plan.schedule.kind == .connected { return .connected }
        return plan.schedule.next(after: now).map(NextAction.scheduled) ?? .manual
    }

    public var sidebarStatus: String {
        if let execution { return execution.operation }
        if paused { return text }
        if running || plan.repo.hasHooks || cleaning { return health.text(now: now) }
        if obligation.intentID != nil || waitingFor != nil { return nextAction.detail ?? text }
        return plan.schedule.summary
    }

    public var waitingFor: String? {
        guard !schedulePaused, !running, plan.schedule.kind == .connected || obligation.dueSince != nil else { return nil }
        return missingVolume
    }

    /// Only a successful listing can establish presence or absence.
    public var freshness: Freshness? {
        guard !schedulePaused else { return nil }
        guard protection.state != .unchecked && protection.state != .unavailable else { return nil }
        if !plan.monitorsAge {
            return protection.latestSnapshot.map { .fresh(snapshot: $0, deadline: .distantFuture) }
        }
        return FreshnessCheck.evaluate(plan, newest: protection.latestSnapshot, now: now)
    }

    public var health: PlanHealth {
        if let s = execution { return s.stopping ? .stopping : .running }
        if running { return .running }
        if plan.repo.hasHooks { return .reviewDestination }
        if cleaning { return .cleaning }
        let fresh = freshness
        if let pending = maintenance, !pending.confirmed, CleanupState.escalated(pending, now: now) {
            return .cleanupStuck(pending.since, pending.reason)
        }
        if let drive = waitingFor {
            if case .stale(let snap, _)? = fresh { return .overdue(snap) }
            return .waiting(drive)
        }
        if let last = lastAttempt {
            let when = last.end ?? last.start
            switch last.status {
            case .failed, .couldntStart:
                let n = failures
                if n >= HaltPolicy.threshold { return .halted(when, last.message, n) }
                return last.status == .failed ? .failed(when, last.message) : .couldntStart(when, last.message)
            case .cancelled: return .cancelled(runtime: last.end?.timeIntervalSince(last.start))
            case .skipped: return .skipped(when)
            case .success:
                if fresh == .missing { return .overdue(nil) }
                if case .stale(let snap, _)? = fresh { return .overdue(snap) }
                if partialStreak >= 3 { return .repeatedPartial(partialStreak) }
                // Failed after success: the snapshot is there, but cleanup or something else didn't finish.
                let (summary, said) = last.parts
                var warnings = last.cleanupWarning.map { $0 ? [] : said } ?? said.filter { w in !RunMessage.cleanupNotes.contains { w.hasPrefix($0) } }
                if !schedulePaused && plan.monitorsAge && fresh == nil { warnings.append(CopyText.get("health.unverified", "Snapshot unverified · open Snapshots to check")) }
                if let h = hold { return .okWithWarnings(when, summary, [h.text] + warnings) }
                if let p = maintenance {
                    if p.confirmed { return .okWithWarnings(when, summary, [CopyText.get("health.cleanupQueued", "Cleanup queued")] + warnings) }
                    let next = CleanupState.nextAttempt(p).formatted(date: .omitted, time: .shortened)
                    let reason = p.reason.isEmpty ? CopyText.get("health.retentionDeferred", "retention didn’t run") : p.reason
                    let pending = CopyText.get("health.cleanupPending", "Cleanup pending: %@ · retrying around %@", reason, next)
                    return .okWithWarnings(when, summary, [pending] + warnings)
                }
                return warnings.isEmpty ? .ok(when) : .okWithWarnings(when, summary, warnings)
            case .running: break
            }
        }
        switch fresh {
        case .fresh(let snap, _)?: return .ok(snap)
        case .stale(let snap, _)?: return .overdue(snap)
        case .missing?, nil: return .neverRun
        }
    }

}

public enum Status {
    /// The observation key for a repository as a whole (every host and tag), next to the per-plan ones.
    public static func repoObservationKey(_ repo: Repo) -> String { "repo:" + repo.ref }

    public static func freshness(_ plan: Plan, _ i: StatusInputs) -> Freshness? { i.state(plan).freshness }
    public static func health(_ plan: Plan, _ i: StatusInputs) -> PlanHealth { i.state(plan).health }


    private static func countText(_ o: SnapshotObservation, now: Date) -> String {
        if let failed = o.failedAt { return "Check failed · " + failed.formatted(date: .abbreviated, time: .shortened) }
        let today = Calendar.current.isDate(o.at, inSameDayAs: now)
        return "\(o.count) snapshot\(o.count == 1 ? "" : "s") · as of \(today ? "today " : "")"
            + o.at.formatted(date: today ? .omitted : .abbreviated, time: .shortened)
    }
    /// "17 snapshots · as of today 03:30": the latest recorded count for a plan.
    public static func snapshotSummary(_ plan: Plan, _ i: StatusInputs) -> String? {
        guard let o = i.observations[plan.id], o.repoKey == plan.repo.ident else { return nil }
        return countText(o, now: i.now)
    }
    /// The same for a repository as a whole.
    public static func repositorySummary(_ repo: Repo, _ i: StatusInputs) -> String? {
        i.observations[repoObservationKey(repo)].map { countText($0, now: i.now) }
    }

    public static func lastRunSummary(_ i: StatusInputs) -> String {
        guard let r = i.history.first(where: { $0.kind == .backup && $0.status != .running }) else { return "No backups yet" }
        let when = RelativeDateTimeFormatter().localizedString(for: r.end ?? r.start, relativeTo: i.now)
        return "Last backup: “\(r.title)” \(when)" + (r.status == .success ? "" : " (\(r.status == .couldntStart ? "couldn’t start" : r.status.rawValue))")
    }

    /// The earliest moment a currently fresh plan becomes overdue (a front end sets one timer for it; no polling).
    public static func nextExpiry(_ i: StatusInputs) -> Date? {
        let maintenance = i.cleanup.values.map { $0.since.addingTimeInterval(CleanupState.escalateAge) }.filter { $0 > i.now }.min()
        var deadline = maintenance
        for plan in i.config.plans {
            let state = i.state(plan)
            if plan.monitorsAge, case .fresh(_, let d)? = state.freshness, d > i.now {
                deadline = min(deadline ?? d, d)
            }
            if let d = state.nextAction.date, d > i.now { deadline = min(deadline ?? d, d) }
        }
        return deadline
    }

    // MARK: the whole picture, for `macrest-run status` and any other front end

    public struct PlanSummary: Codable, Equatable {
        public let id: String
        public let name: String
        public let repository: String
        public let enabled: Bool
        public let tone: Tone
        public let symbol: String
        public let text: String
        public let schedule: String
        public let nextRun: Date?
        public let snapshots: String?
        public let phase: String?
        public let fraction: Double?
        public let privacy: String?
        /// The restic that ran this plan's latest backup.
        public let restic: String?
        /// How many snapshots retention is waiting to remove, if a decision is needed.
        public let retentionHeld: Int?
        public let protection: Protection
        public let obligation: Scheduler.Obligation?
    }
    public struct RepositoryState: Codable, Equatable {
        public let ref: String
        public let name: String
        public let location: String
        public let usedBy: [String]
        public let snapshots: String?
    }
    public struct Overview: Codable, Equatable {
        public var schema = 1
        public let scheduler: String
        public let history: String
        public let summary: String
        public let plans: [PlanSummary]
        public let repositories: [RepositoryState]
    }

    public static func overview(_ i: StatusInputs, scheduler: Scheduler.State) -> Overview {
        let plans = i.config.plans.map { p -> PlanSummary in
            let state = i.state(p)
            let live = state.execution
            let privacy: String? = {
                switch Privacy.decide(Privacy.requirements(p.paths), i.grants) {
                case .ok: return nil
                case .needsFullDiskAccess: return Privacy.fullDiskAccessHint
                case .needsFolders(let f): return Privacy.folderHint(f)
                }
            }()
            return PlanSummary(id: p.id, name: p.displayTitle, repository: p.repositoryID, enabled: !state.schedulePaused,
                             tone: state.tone, symbol: state.symbol, text: state.text, schedule: p.schedule.summary,
                             nextRun: state.nextAction.date, snapshots: snapshotSummary(p, i),
                             phase: live?.progress.map(ProgressText.headline),
                             fraction: live?.progress.flatMap(ProgressText.fraction), privacy: privacy,
                             restic: state.lastAttempt?.restic,
                             retentionHeld: state.hold?.remove.count,
                             protection: state.protection, obligation: state.obligation)
        }
        let repos = i.config.repositories.map { r in
            RepositoryState(ref: r.ref, name: r.displayName, location: r.uri, usedBy: i.config.plans(using: r.ref).map(\.id),
                            snapshots: repositorySummary(r, i))
        }
        return Overview(scheduler: scheduler.text, history: i.historyAvailable ? "ok" : "unavailable",
                        summary: lastRunSummary(i), plans: plans, repositories: repos)
    }

    /// `macrest-run status --json` (schema 1): ISO 8601 dates, sorted keys.
    public static var jsonEncoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return e
    }
    public static var jsonDecoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }

    /// The overview as text, for a terminal.
    public static func text(_ o: Overview) -> String {
        var lines = ["macrest · scheduling \(o.scheduler) · \(o.summary)"]
        if o.history != "ok" { lines.append("history: \(o.history)") }
        lines.append("")
        for p in o.plans {
            var l = "\(p.tone.label.padding(toLength: 11, withPad: " ", startingAt: 0)) \(p.name): \(p.text)"
            if let ph = p.phase { l += " · " + ph }
            if let f = p.fraction { l += String(format: " · %.0f%%", f * 100) }
            lines.append(l)
            var sub = "            \(p.schedule)"
            if let n = p.nextRun { sub += " · next " + n.formatted(date: .abbreviated, time: .shortened) }
            if let s = p.snapshots { sub += " · " + s }
            if let due = p.obligation?.dueSince { sub += " · outstanding since " + due.formatted(date: .abbreviated, time: .shortened) }
            lines.append(sub)
            if let pr = p.privacy { lines.append("            " + pr) }
        }
        if !o.repositories.isEmpty { lines.append(""); lines.append("Repositories") }
        for r in o.repositories {
            lines.append("  \(r.name) (\(r.location))" + (r.snapshots.map { " · " + $0 } ?? "")
                         + (r.usedBy.isEmpty ? " · unused" : " · used by " + r.usedBy.map { id in o.plans.first { $0.id == id }?.name ?? id }.joined(separator: ", ")))
        }
        return lines.joined(separator: "\n")
    }
}

/// Assembles `StatusInputs` from what is on disk: the config, the execution log and the live run files.
public enum StatusStore {
    public static func load(now: Date = Date()) -> StatusInputs {
        let projection = History.projection()
        let config = ConfigStore.load()
        var inputs = StatusInputs(config: config, projection: projection, intents: History.intents(), now: now)
        let cleanup = Dictionary(projection.pending(in: config).map { ($0.planID, $0) }, uniquingKeysWith: { a, _ in a })
        inputs.cleanup = cleanup
        inputs.holds = projection.holds(in: config)
        inputs.refreshLive()
        inputs.hosts = HostIdentity.current().all
        inputs.grants = projection.grants
        if config.plans.contains(where: \.usesVolume) { inputs.volumes = .current() }
        return inputs
    }
    /// Backups running right now, by plan (from the run files their runners write).
    public static func activeCleanups() -> Set<String> { RunFiles.activeCleanups() }
    public static func liveRuns() -> [String: RunStatus] {
        Dictionary(RunFiles.active().map { ($0.planID, $0) }, uniquingKeysWith: { a, _ in a })
    }
    /// Calls `handler` when a run file appears, changes or goes (a directory watch, not a poll).
    public static func watchRuns(_ handler: @escaping () -> Void) -> AnyObject { Watcher(url: AppPaths.runDir, handler: handler) }
}
