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
    case neverRun, queued, running, stopping
    case ok(Date)
    /// Backed up, with warnings: cleanup pending, files unreadable, heads-ups (summary, warnings).
    case okWithWarnings(Date, String, [String])
    /// Cleanup has kept failing (5 attempts or 3 days): retention isn't running and the repository keeps growing.
    case cleanupStuck(Date, String)
    case failed(Date, String)
    /// Setup or a preflight check failed, so restic never ran (DECISIONS 23). Carries the reason.
    case couldntStart(Date, String)
    /// Several failed runs in a row: scheduled ticks only probe and resume on their own (see HaltPolicy).
    case halted(Date, String, Int)
    case cancelled(Date)
    case skipped(Date)
    /// The repository has no recent enough snapshot for this plan (last one at the given date, if any).
    case overdue(Date?)

    private static func rel(_ d: Date, _ now: Date) -> String {
        RelativeDateTimeFormatter().localizedString(for: d, relativeTo: now)
    }

    public var text: String { text(now: Date()) }
    public func text(now: Date) -> String {
        switch self {
        case .neverRun: return "Never run"
        case .queued: return "Queued"
        case .running: return "Backing up…"
        case .stopping: return "Stopping…"
        case .ok(let d): return "OK · \(Self.rel(d, now))"
        case .okWithWarnings(let d, _, let w): return "Backed up · \(Self.rel(d, now)) · " + (w.first ?? "")
        case .cleanupStuck(let since, _): return "Retention hasn’t run since \(since.formatted(date: .abbreviated, time: .omitted))"
        case .failed(let d, _): return "Failed · \(Self.rel(d, now))"
        case .couldntStart(_, let why): return "Couldn’t start · \(why)"
        case .halted(_, _, let n): return "Halted after \(n) failures"
        case .cancelled(let d): return "Cancelled · \(Self.rel(d, now))"
        case .skipped(let d): return "Skipped · \(Self.rel(d, now))"
        case .overdue(let d): return d.map { "Overdue · last snapshot \(Self.rel($0, now))" } ?? "Overdue"
        }
    }
    public var tone: Tone {
        switch self {
        case .neverRun: return .scheduled
        case .queued, .running, .stopping: return .busy
        case .ok: return .ok
        case .okWithWarnings: return .headsUp
        case .cleanupStuck: return .needsYou
        case .failed, .couldntStart: return .headsUp
        case .halted, .overdue: return .needsYou
        case .cancelled: return .cancelled
        case .skipped: return .skipped
        }
    }
    public var symbol: String {
        switch self {
        case .queued: return "hourglass"
        case .stopping: return "stop.circle.fill"
        default: return tone.symbol
        }
    }
    /// In progress: the symbol turns.
    public var spins: Bool { self == .running }
    /// Failed, couldn't start, halted or stuck cleanup: what the menu bar counts.
    public var isFailure: Bool {
        switch self { case .failed, .couldntStart, .halted, .cleanupStuck: return true; default: return false }
    }
    public var isOverdue: Bool { if case .overdue = self { return true } else { return false } }
}

/// Everything status is computed from.
public struct StatusInputs {
    public var config: Config
    public var history: [OperationRecord]
    public var observations: [String: SnapshotObservation]
    public var cleanup: [String: CleanupState.Pending]
    public var live: [String: RunStatus]
    public var hosts: [String]
    /// Snapshot lists fetched this session by a front end (keyed by `Repo.key`); never needed.
    public var snapshots: [String: [Snapshot]]
    public var grants: Privacy.Grants
    public var historyAvailable: Bool
    public var now: Date
    public init(config: Config, history: [OperationRecord] = [], observations: [String: SnapshotObservation] = [:],
                cleanup: [String: CleanupState.Pending] = [:], live: [String: RunStatus] = [:], hosts: [String] = [],
                snapshots: [String: [Snapshot]] = [:], grants: Privacy.Grants = Privacy.Grants(), historyAvailable: Bool = true,
                now: Date = Date()) {
        self.config = config; self.history = history; self.observations = observations; self.cleanup = cleanup
        self.live = live; self.hosts = hosts; self.snapshots = snapshots; self.grants = grants
        self.historyAvailable = historyAvailable; self.now = now
    }
}

public enum Status {
    /// The observation key for a repository as a whole (every host and tag), next to the per-plan ones.
    public static func repoObservationKey(_ repo: Repo) -> String { "repo:" + repo.ref }

    /// How fresh a plan's newest snapshot is, from the log (observations, successful runs) and any listing in hand.
    public static func freshness(_ plan: Plan, _ i: StatusInputs) -> Freshness? {
        guard plan.enabled else { return nil }
        var newest = FreshnessCheck.newestKnown(plan, observation: i.observations[plan.id], history: i.history)
        if let snaps = i.snapshots[plan.repo.key], let live = FreshnessCheck.latest(for: plan, in: snaps, hosts: i.hosts)?.time {
            newest = max(newest ?? live, live)
        }
        guard newest != nil else { return nil }
        return FreshnessCheck.evaluate(plan, newest: newest, now: i.now)
    }

    public static func health(_ plan: Plan, _ i: StatusInputs) -> PlanHealth {
        if let s = i.live[plan.id] { return s.stopping ? .stopping : .running }
        let fresh = freshness(plan, i)
        if let last = i.history.first(where: { $0.planID == plan.id && $0.kind == .backup && $0.status != .running }) {
            let when = last.end ?? last.start
            switch last.status {
            case .failed, .couldntStart:
                let n = HaltPolicy.consecutiveFailures(planID: plan.id, in: i.history)
                if n >= HaltPolicy.threshold { return .halted(when, last.message, n) }
                return last.status == .failed ? .failed(when, last.message) : .couldntStart(when, last.message)
            case .cancelled: return .cancelled(when)
            case .skipped: return .skipped(when)
            case .success:
                if case .stale(let snap, _)? = fresh { return .overdue(snap) }
                // Failed after success: the snapshot is there, but cleanup or something else didn't finish.
                if let p = i.cleanup[plan.id] {
                    if CleanupState.escalated(p, now: i.now) { return .cleanupStuck(p.since, p.reason) }
                    let next = CleanupState.nextAttempt(p).formatted(date: .omitted, time: .shortened)
                    let parts = RunMessage.split(last.message)
                    return .okWithWarnings(when, parts.summary,
                                           ["Cleanup pending: \(p.reason.isEmpty ? "retention didn’t run" : p.reason) · retrying around \(next)"]
                                           + parts.warnings.filter { !$0.hasPrefix(RunMessage.cleanupPrefix) && $0 != "retrying on its own" })
                }
                let (summary, warnings) = RunMessage.split(last.message)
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

    public static func nextRun(_ plan: Plan, now: Date) -> Date? { plan.enabled ? plan.schedule.next(after: now) : nil }

    private static func countText(_ o: SnapshotObservation) -> String {
        let today = Calendar.current.isDateInToday(o.at)
        return "\(o.count) snapshot\(o.count == 1 ? "" : "s") · as of \(today ? "today " : "")"
            + o.at.formatted(date: today ? .omitted : .abbreviated, time: .shortened)
    }
    /// "17 snapshots · as of today 03:30": the latest recorded count for a plan.
    public static func snapshotSummary(_ plan: Plan, _ i: StatusInputs) -> String? { i.observations[plan.id].map(countText) }
    /// The same for a repository as a whole.
    public static func repositorySummary(_ repo: Repo, _ i: StatusInputs) -> String? {
        i.observations[repoObservationKey(repo)].map(countText)
    }

    public static func lastRunSummary(_ i: StatusInputs) -> String {
        guard let r = i.history.first(where: { $0.kind == .backup && $0.status != .running }) else { return "No backups yet" }
        let when = RelativeDateTimeFormatter().localizedString(for: r.end ?? r.start, relativeTo: i.now)
        return "Last backup: “\(r.title)” \(when)" + (r.status == .success ? "" : " (\(r.status == .couldntStart ? "couldn’t start" : r.status.rawValue))")
    }

    /// The earliest moment a currently fresh plan becomes overdue (a front end sets one timer for it; no polling).
    public static func nextExpiry(_ i: StatusInputs) -> Date? {
        i.config.plans.compactMap { p -> Date? in
            if case .fresh(_, let d)? = freshness(p, i), d > i.now { return d } else { return nil }
        }.min()
    }

    // MARK: the whole picture, for `macrest-run status` and any other front end

    public struct PlanState: Codable, Equatable {
        public let id: String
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
        public let plans: [PlanState]
        public let repositories: [RepositoryState]
    }

    public static func overview(_ i: StatusInputs, scheduler: Scheduler.State) -> Overview {
        let plans = i.config.plans.map { p -> PlanState in
            let h = health(p, i)
            let live = i.live[p.id]
            let privacy: String? = {
                switch Privacy.decide(Privacy.requirements(p.paths), i.grants) {
                case .ok: return nil
                case .needsFullDiskAccess: return Privacy.fullDiskAccessHint
                case .needsFolders(let f): return Privacy.folderHint(f)
                }
            }()
            return PlanState(id: p.id, repository: p.repositoryID, enabled: p.enabled,
                             tone: p.enabled || live != nil ? h.tone : .paused, symbol: p.enabled || live != nil ? h.symbol : Tone.paused.symbol,
                             text: p.enabled || live != nil ? h.text(now: i.now) : "Paused", schedule: p.schedule.summary,
                             nextRun: nextRun(p, now: i.now), snapshots: snapshotSummary(p, i),
                             phase: live.flatMap { s in s.progress.map(ProgressText.headline) ?? s.step },
                             fraction: live?.progress.flatMap(ProgressText.fraction), privacy: privacy,
                             restic: i.history.first { $0.planID == p.id && $0.kind == .backup }?.restic)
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
            var l = "\(p.tone.label.padding(toLength: 11, withPad: " ", startingAt: 0)) \(p.id): \(p.text)"
            if let ph = p.phase { l += " · " + ph }
            if let f = p.fraction { l += String(format: " · %.0f%%", f * 100) }
            lines.append(l)
            var sub = "            \(p.schedule)"
            if let n = p.nextRun { sub += " · next " + n.formatted(date: .abbreviated, time: .shortened) }
            if let s = p.snapshots { sub += " · " + s }
            lines.append(sub)
            if let pr = p.privacy { lines.append("            " + pr) }
        }
        if !o.repositories.isEmpty { lines.append(""); lines.append("Repositories") }
        for r in o.repositories {
            lines.append("  \(r.name) (\(r.location))" + (r.snapshots.map { " · " + $0 } ?? "")
                         + (r.usedBy.isEmpty ? " · unused" : " · used by " + r.usedBy.joined(separator: ", ")))
        }
        return lines.joined(separator: "\n")
    }
}

/// Assembles `StatusInputs` from what is on disk: the config, the execution log and the live run files.
public enum StatusStore {
    public static func load(now: Date = Date(), snapshots: [String: [Snapshot]] = [:]) -> StatusInputs {
        let history = History.load()
        let available = History.available
        let cleanup = Dictionary(CleanupState.pending(History.cleanupEvents()).map { ($0.planID, $0) }, uniquingKeysWith: { a, _ in a })
        return StatusInputs(config: ConfigStore.load(), history: history, observations: History.latestObservations(),
                            cleanup: cleanup, live: liveRuns(), hosts: HostIdentity.current().all, snapshots: snapshots,
                            grants: Privacy.grants(History.events(type: "privacy")), historyAvailable: available, now: now)
    }
    /// Backups running right now, by plan (from the run files their runners write).
    public static func liveRuns() -> [String: RunStatus] {
        Dictionary(RunFiles.active().map { ($0.planID, $0) }, uniquingKeysWith: { a, _ in a })
    }
    /// Calls `handler` when a run file appears, changes or goes (a directory watch, not a poll).
    public static func watchRuns(_ handler: @escaping () -> Void) -> AnyObject { Watcher(url: AppPaths.runDir, handler: handler) }
}
