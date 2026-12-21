import Foundation

public enum Freshness: Equatable {
    /// A matching snapshot exists and is young enough; `deadline` is when it stops being.
    case fresh(snapshot: Date, deadline: Date)
    /// The newest matching snapshot is older than allowed; `deadline` is when it became overdue.
    case stale(snapshot: Date, deadline: Date)
    case missing

    public var isOK: Bool { if case .fresh = self { return true } else { return false } }
}

/// Backup health read from the repository itself, whoever made the snapshots.
public enum FreshnessCheck {
    /// `hosts`: names that count as this install (`HostIdentity.all`); nil or empty matches any host.
    public static func matches(_ plan: Plan, _ s: Snapshot, hosts: [String]?) -> Bool {
        if let h = hosts, !h.isEmpty, !h.contains(s.hostname) { return false }
        return plan.owns(tags: s.tags ?? [])
    }

    public static func latest(for plan: Plan, in snapshots: [Snapshot], hosts: [String]?) -> Snapshot? {
        snapshots.filter { matches(plan, $0, hosts: hosts) }.max { $0.time < $1.time }
    }

    /// From the newest matching snapshot time alone (as recorded in the execution log).
    public static func evaluate(_ plan: Plan, newest: Date?, now: Date = Date()) -> Freshness {
        guard let t = newest else { return .missing }
        let deadline = plan.monitorsAge ? t.addingTimeInterval(plan.freshnessHours * 3600) : .distantFuture
        return now <= deadline ? .fresh(snapshot: t, deadline: deadline) : .stale(snapshot: t, deadline: deadline)
    }

    /// What a snapshot listing says about one plan, as a fact for the log.
    public static func observation(_ plan: Plan, snapshots: [Snapshot], hosts: [String]?, at: Date = Date()) -> SnapshotObservation {
        let mine = snapshots.filter { matches(plan, $0, hosts: hosts) }
        return SnapshotObservation(planID: plan.id, repoKey: plan.repo.ident, at: at, count: mine.count, newest: mine.map(\.time).max())
    }

    public static func evaluate(_ plan: Plan, snapshots: [Snapshot], now: Date = Date(), hosts: [String]? = nil) -> Freshness {
        evaluate(plan, newest: latest(for: plan, in: snapshots, hosts: hosts)?.time, now: now)
    }
}

/// "At `at`, the repository showed `count` snapshots for this plan, the newest at `newest`." Written by macrest-run at
/// the end of each backup and by the app whenever it lists snapshots; the app's health reads only these and the runs.
public struct SnapshotObservation: Equatable {
    public let planID: String
    public let repoKey: String
    public let at: Date
    public let count: Int
    public let newest: Date?
    /// Failed checks preserve the last successful listing, if one exists.
    public var failedAt: Date?
    /// Historical schedule coverage survives later missing or unavailable listings.
    var coveredThrough: Date?
    public init(planID: String, repoKey: String, at: Date, count: Int, newest: Date?) {
        self.planID = planID; self.repoKey = repoKey; self.at = at; self.count = count; self.newest = newest
        coveredThrough = newest.flatMap { $0 <= at ? $0 : nil }
    }
}

/// Protection describes evidence from the destination, independently of the last attempt's outcome.
public struct Protection: Codable, Equatable {
    public enum State: String, Codable { case unchecked, unavailable, missing, fresh, stale }
    public let state: State
    public let lastSuccess: Date?
    public let lastListed: Date?
    public let latestSnapshot: Date?
    public let failedAt: Date?

    public init(_ plan: Plan, _ inputs: StatusInputs) {
        self = inputs.state(plan).protection
    }

    init(_ plan: Plan, _ inputs: StatusInputs, success: OperationRecord?) {
        lastSuccess = success?.end
        let fact = inputs.observations[plan.id].flatMap { $0.repoKey == plan.repo.ident ? $0 : nil }
        lastListed = fact.flatMap { $0.at == .distantPast ? nil : $0.at }
        latestSnapshot = fact?.newest
        failedAt = fact?.failedAt
        // The runner lists after transfer but before recording attempt_finished.
        if !inputs.historyAvailable || failedAt != nil { state = .unavailable }
        else if let fact, fact.count > 0 && fact.newest == nil { state = .unchecked }
        else if let lastListed, lastListed >= (success?.start ?? .distantPast) {
            switch FreshnessCheck.evaluate(plan, newest: latestSnapshot, now: inputs.now) {
            case .missing: state = .missing
            case .fresh: state = .fresh
            case .stale: state = .stale
            }
        } else { state = .unchecked }
    }
}
