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

    public static func evaluate(_ plan: Plan, snapshots: [Snapshot], now: Date = Date(), hosts: [String]? = nil) -> Freshness {
        guard let s = latest(for: plan, in: snapshots, hosts: hosts) else { return .missing }
        let deadline = s.time.addingTimeInterval(plan.freshnessHours * 3600)
        return now <= deadline ? .fresh(snapshot: s.time, deadline: deadline) : .stale(snapshot: s.time, deadline: deadline)
    }
}
