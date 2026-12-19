import Foundation

/// A plan halts after repeated failures and resumes on its own. Nothing is stored: "halted" is computed
/// from history (N consecutive failed backups since the last success), so it can't drift from the facts.
/// While halted, scheduled ticks only probe preconditions and stay quiet; the first tick that passes runs a
/// real backup, and its success ends the halt. ("Paused" is reserved for user intent: a disabled plan.)
public enum HaltPolicy {
    public static let threshold = 3

    /// Failed (or couldn't-start) backups since the last success, newest first in `history`. Cancelled and skipped
    /// runs count neither way.
    public static func consecutiveFailures(planID: String, in history: [OperationRecord]) -> Int {
        var n = 0
        for r in history where r.planID == planID && r.kind == .backup {
            switch r.status {
            case .failed, .couldntStart: n += 1
            case .success: return n
            case .cancelled, .skipped, .running: continue
            }
        }
        return n
    }

    public static func isHalted(_ planID: String, history: [OperationRecord]) -> Bool {
        consecutiveFailures(planID: planID, in: history) >= threshold
    }

    public enum Transition: Equatable { case none, halted, resumed }

    /// What a finished run did to the halt state.
    public static func transition(priorFailures: Int, status: OperationRecord.Status) -> Transition {
        let wasHalted = priorFailures >= threshold
        switch status {
        case .success: return wasHalted ? .resumed : .none
        case .failed, .couldntStart: return !wasHalted && priorFailures + 1 >= threshold ? .halted : .none
        default: return .none
        }
    }
}

/// "Back Up Now" marker. launchd's kickstart can't pass arguments, so the app drops this ephemeral file first;
/// a run that consumes it is manual: it ignores a halt and always reports its outcome.
public enum ManualRun {
    static func url(_ planID: String) -> URL { AppPaths.runDir.appendingPathComponent(planID + ".manual") }
    public static func request(_ planID: String) { FileManager.default.createFile(atPath: url(planID).path, contents: nil) }
    public static func cancel(_ planID: String) { try? FileManager.default.removeItem(at: url(planID)) }
    /// True (once) if a manual run was requested.
    public static func consume(_ planID: String) -> Bool { (try? FileManager.default.removeItem(at: url(planID))) != nil }
}
