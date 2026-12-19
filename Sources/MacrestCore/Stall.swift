import Foundation

/// A plan stalls after repeated failures and resumes on its own. Nothing is stored: "stalled" is computed
/// from history (N consecutive failed backups since the last success), so it can't drift from the facts.
/// While stalled, scheduled ticks only probe preconditions and stay quiet; the first tick that passes runs a
/// real backup, and its success ends the stall. ("Paused" is reserved for user intent: a disabled plan.)
public enum StallPolicy {
    public static let threshold = 3

    /// Failed backups since the last success, newest first in `history`. Cancelled runs count neither way.
    public static func consecutiveFailures(planID: String, in history: [OperationRecord]) -> Int {
        var n = 0
        for r in history where r.planID == planID && r.kind == .backup {
            switch r.status {
            case .failed: n += 1
            case .success: return n
            case .cancelled, .running: continue
            }
        }
        return n
    }

    public static func isStalled(_ planID: String, history: [OperationRecord]) -> Bool {
        consecutiveFailures(planID: planID, in: history) >= threshold
    }

    public enum Transition: Equatable { case none, stalled, resumed }

    /// What a finished run did to the stall state.
    public static func transition(priorFailures: Int, status: OperationRecord.Status) -> Transition {
        let wasStalled = priorFailures >= threshold
        switch status {
        case .success: return wasStalled ? .resumed : .none
        case .failed: return !wasStalled && priorFailures + 1 >= threshold ? .stalled : .none
        default: return .none
        }
    }
}

/// "Back Up Now" marker. launchd's kickstart can't pass arguments, so the app drops this ephemeral file first;
/// a run that consumes it is manual: it ignores a stall and always reports its outcome.
public enum ManualRun {
    static func url(_ planID: String) -> URL { AppPaths.runDir.appendingPathComponent(planID + ".manual") }
    public static func request(_ planID: String) { FileManager.default.createFile(atPath: url(planID).path, contents: nil) }
    public static func cancel(_ planID: String) { try? FileManager.default.removeItem(at: url(planID)) }
    /// True (once) if a manual run was requested.
    public static func consume(_ planID: String) -> Bool { (try? FileManager.default.removeItem(at: url(planID))) != nil }
}
