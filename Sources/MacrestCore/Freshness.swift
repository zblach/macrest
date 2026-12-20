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
        let tags = s.tags ?? []
        return plan.matchTags.allSatisfy { tags.contains($0) }
    }

    public static func latest(for plan: Plan, in snapshots: [Snapshot], hosts: [String]?) -> Snapshot? {
        snapshots.filter { matches(plan, $0, hosts: hosts) }.max { $0.time < $1.time }
    }

    /// From the newest matching snapshot time alone (as recorded in the execution log).
    public static func evaluate(_ plan: Plan, newest: Date?, now: Date = Date()) -> Freshness {
        guard let t = newest else { return .missing }
        let deadline = t.addingTimeInterval(plan.freshnessHours * 3600)
        return now <= deadline ? .fresh(snapshot: t, deadline: deadline) : .stale(snapshot: t, deadline: deadline)
    }

    /// What a snapshot listing says about one plan, as a fact for the log.
    public static func observation(_ plan: Plan, snapshots: [Snapshot], hosts: [String]?, at: Date = Date()) -> SnapshotObservation {
        let mine = snapshots.filter { matches(plan, $0, hosts: hosts) }
        return SnapshotObservation(planID: plan.id, repoKey: plan.repo.key, at: at, count: mine.count, newest: mine.map(\.time).max())
    }

    /// Newest known matching snapshot, from the log only: the latest observation, or a later successful backup
    /// (which always ends with a new snapshot). No repository access.
    public static func newestKnown(_ plan: Plan, observation: SnapshotObservation?, history: [OperationRecord]) -> Date? {
        let lastSuccess = history.first { $0.planID == plan.id && $0.kind == .backup && $0.status == .success }.flatMap { $0.end }
        return [observation?.newest, lastSuccess].compactMap { $0 }.max()
    }

    public static func evaluate(_ plan: Plan, snapshots: [Snapshot], now: Date = Date(), hosts: [String]? = nil) -> Freshness {
        guard let s = latest(for: plan, in: snapshots, hosts: hosts) else { return .missing }
        let deadline = s.time.addingTimeInterval(plan.freshnessHours * 3600)
        return now <= deadline ? .fresh(snapshot: s.time, deadline: deadline) : .stale(snapshot: s.time, deadline: deadline)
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
    public init(planID: String, repoKey: String, at: Date, count: Int, newest: Date?) {
        self.planID = planID; self.repoKey = repoKey; self.at = at; self.count = count; self.newest = newest
    }
}
