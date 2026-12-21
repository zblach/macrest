import Foundation

/// Removing snapshots can't be undone, so retention is previewed before it acts (DECISIONS 38). Every forget starts as
/// a dry run; a removal that is out of the ordinary is held until someone has looked at the list.
public struct RetentionPreview: Equatable, Identifiable {
    public struct Item: Codable, Equatable, Identifiable {
        public let id: String
        public let time: Date
        public let host: String
        public let tags: [String]
        public var shortID: String { String(id.prefix(8)) }
    }
    public enum Reason: String {
        /// The first removal since the plan got its id: retention now treats all its snapshots as one group.
        case regrouped
        /// Far more at once than a schedule ages out.
        case large, changed
    }
    /// The `retention_preview` event this came from; a decision names it.
    public let id: Int64
    public let planID: String
    public let repoKey: String
    public let at: Date
    public let reason: Reason
    public let remove: [Item]
    public let total: Int

    public var text: String {
        let n = "\(remove.count) snapshot\(remove.count == 1 ? "" : "s") would be removed"
        return reason == .regrouped ? "Retention changed: \(n) — review" : "Retention is on hold: \(n) — review"
    }
}

public enum RetentionGuard {
    public enum Decision: String { case confirm, keep }

    /// Held: more than 3 at once, or more than a fifth of the plan's snapshots, or every one of them (a small plan could
    /// otherwise be emptied 3 at a time).
    public static func isLarge(_ removing: Int, of total: Int) -> Bool {
        (removing > 0 && removing >= total) || Double(removing) > max(3, Double(total) * 0.2)
    }

    /// A confirmation expires when its preview is superseded or applied.
    static func hold(removing: Set<String>, total: Int, regrouped: Bool, approved: Set<String>) -> RetentionPreview.Reason? {
        if removing.isSubset(of: approved) { return nil }
        if !approved.isEmpty { return .changed }
        if regrouped { return .regrouped }
        return isLarge(removing.count, of: total) ? .large : nil
    }

    // MARK: from the log

    /// The preview waiting for a decision, if any: the latest one, unless it was decided or retention has run since.
    public static func held(planID: String) -> RetentionPreview? { held()[planID] }
    public static func held() -> [String: RetentionPreview] {
        History.projection().holds
    }

    // MARK: acting

    public enum Outcome: Equatable { case applied(removed: Int), held(RetentionPreview, new: Bool) }

    /// Retention for one plan: dry run, then remove exactly the snapshots the dry run named, or hold them for review.
    /// The caller holds the repository's write lock.
    static func run(_ plan: Plan, hosts: [String], repo: Repo, restic: Restic, job: ResticJob? = nil, reclaim: () -> Void = {}) async throws -> Outcome {
        let (remove, total) = try await restic.forgetPreview(plan: plan, hosts: hosts, repo: repo, job: job)
        let projection = History.projection()
        guard History.available else { throw ResticError(message: "History unavailable. Cleanup skipped.") }
        let applied = projection.applied[plan.id]?[repo.ident]
        let preview = projection.previews[plan.id]?[repo.ident]
        let decision = projection.decisions[plan.id]
        let ids = Set(remove.map(\.id))
        var approved = Set<String>()
        var waiting: RetentionPreview?
        if let preview, let previous = History.preview(preview) {
            if let decision, History.confirmedPreview(decision) == preview.id {
                approved = Set(previous.remove.map(\.id))
            } else if preview.id > (decision?.id ?? 0) {
                waiting = previous
            }
        }
        let regrouped = !plan.legacyNames.isEmpty && applied == nil
        let reason: RetentionPreview.Reason? = waiting != nil ? .changed : hold(removing: ids, total: total, regrouped: regrouped, approved: approved)
        if let reason, !ids.isEmpty {
            if let waiting, Set(waiting.remove.map(\.id)) == ids { return .held(waiting, new: false) }
            History.recordPreview(planID: plan.id, repoKey: repo.ident, reason: reason, remove: remove, total: total)
            guard let p = held(planID: plan.id), Set(p.remove.map(\.id)) == ids else { throw ResticError(message: "Could not record the retention preview") }
            return .held(p, new: true)
        }
        if !remove.isEmpty { reclaim(); try await restic.forget(snapshots: remove.map(\.id), repo: repo, job: job) }
        History.recordRetentionApplied(planID: plan.id, repoKey: repo.ident, removed: remove.map(\.id))
        return .applied(removed: remove.count)
    }

    static func notify(_ p: RetentionPreview, plan: Plan) {
        Notifier.post("Retention is waiting for you: \(plan.name)",
                      "It would remove \(p.remove.count) of \(p.total) snapshots. Nothing is removed until you review them.", planID: plan.id)
    }
}

extension History {
    static func recordPreview(planID: String, repoKey: String, reason: RetentionPreview.Reason, remove: [RetentionPreview.Item], total: Int) {
        let f = ISO8601DateFormatter()
        append(events: [Event(at: Date(), planID: planID, repoKey: repoKey, type: "retention_preview", payload: json([
            "reason": reason.rawValue, "total": total,
            "remove": remove.map { ["id": $0.id, "time": f.string(from: $0.time), "host": $0.host, "tags": $0.tags] as [String: Any] },
        ]))])
    }
    static func preview(_ e: Event) -> RetentionPreview? {
        let d = dict(e.payload), f = ISO8601DateFormatter()
        guard let plan = e.planID, let reason = (d["reason"] as? String).flatMap(RetentionPreview.Reason.init(rawValue:)),
              let items = d["remove"] as? [[String: Any]] else { return nil }
        return RetentionPreview(id: e.id, planID: plan, repoKey: e.repoKey, at: e.at, reason: reason, remove: items.compactMap { i in
            guard let id = i["id"] as? String else { return nil }
            return .init(id: id, time: (i["time"] as? String).flatMap(f.date) ?? .distantPast, host: i["host"] as? String ?? "", tags: i["tags"] as? [String] ?? [])
        }, total: d["total"] as? Int ?? items.count)
    }
    static func recordRetentionApplied(planID: String, repoKey: String, removed: [String]) {
        append(events: [Event(at: Date(), planID: planID, repoKey: repoKey, type: "retention_applied", payload: json(["removed": removed]))])
    }
    /// The answer to a preview, by the preview's event id: it approves the snapshots listed there and no others.
    public static func recordRetentionDecision(_ p: RetentionPreview, _ d: RetentionGuard.Decision) {
        append(events: [Event(at: Date(), planID: p.planID, repoKey: "", type: "retention_decision",
                              payload: json(["preview": p.id, "decision": d.rawValue]))])
    }
    static func confirmedPreview(_ e: Event) -> Int64? {
        let d = dict(e.payload)
        guard d["decision"] as? String == RetentionGuard.Decision.confirm.rawValue else { return nil }
        return (d["preview"] as? NSNumber)?.int64Value
    }
    /// Confirmed removals become pending cleanup; returns the repositories to clean up.
    public static func queueConfirmed(_ events: [Event], config: Config, recording: Bool = false) -> [String] {
        var batch = recording ? events : []
        let previews = projection().previews
        var repos: [String] = []
        for e in events where e.type == "retention_decision" && confirmedPreview(e) != nil {
            guard let plan = config.plans.first(where: { $0.id == e.planID }),
                  let preview = previews[plan.id]?[plan.repo.ident],
                  preview.id == confirmedPreview(e) else { continue }
            batch.append(Event(at: Date(), planID: plan.id, repoKey: plan.repo.ident, type: "cleanup",
                               payload: json(["kind": "confirmed", "reason": "removal confirmed"])))
            if !repos.contains(plan.repositoryID) { repos.append(plan.repositoryID) }
        }
        append(events: batch)
        return repos
    }
}
