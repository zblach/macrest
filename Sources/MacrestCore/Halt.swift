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

/// A run's message: the summary on the first line, warnings after it ("failed after success": the backup is done, a
/// later step isn't). Warnings make the run an orange heads-up, never a failure (DECISIONS 32).
public enum RunMessage {
    public static let cleanupPrefix = "Cleanup failed: "
    /// Warnings about cleanup as that run saw it. Whether it is still outstanding is the log's to say.
    public static let cleanupNotes = [cleanupPrefix, "retrying on its own", "Retention changed: ", "Retention is on hold: "]
    public static func compose(_ summary: String, warnings: [String]) -> String {
        warnings.isEmpty ? summary : summary + "\n" + warnings.joined(separator: " · ")
    }
    public static func split(_ message: String) -> (summary: String, warnings: [String]) {
        let lines = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let warnings = lines.count > 1 ? lines[1].components(separatedBy: " · ").filter { !$0.isEmpty } : []
        return (lines.first ?? "", warnings)
    }
    public static func cleanupFailed(_ message: String) -> Bool { split(message).warnings.contains { $0.hasPrefix(cleanupPrefix) } }
}

/// Cleanup (forget --prune) that failed after a successful backup is retried on its own by the repository's cleanup
/// agent, not by the next backup (DECISIONS 32). History holds the facts: pending, attempt failed, done.
public struct CleanupEvent: Equatable {
    public enum Kind: String { case pending, confirmed, failed, done, incomplete }
    public let planID: String
    public let repoKey: String
    public let at: Date
    public let kind: Kind
    public let reason: String
    public init(planID: String, repoKey: String, at: Date, kind: Kind, reason: String = "") {
        self.planID = planID; self.repoKey = repoKey; self.at = at; self.kind = kind; self.reason = reason
    }
}

public enum CleanupState {
    public struct Pending: Equatable {
        public let planID: String
        public let since: Date
        public let failedAttempts: Int
        public let lastAt: Date
        public var confirmed = false
        public let reason: String
    }
    /// Retry delays after each failed attempt: 1 h, 2 h, 4 h, 8 h, then every 12 h.
    public static let delays: [TimeInterval] = [3600, 7200, 14400, 28800, 43200]
    public static let escalateAttempts = 5
    public static let escalateAge: TimeInterval = 3 * 86400

    /// Only replay work for the repository the plan still targets.
    public static func pending(in config: Config) -> [Pending] {
        History.projection().pending(in: config)
    }

    /// A partial backup suspends even previously queued cleanup until a complete backup clears it.
    static func suspended(_ events: [CleanupEvent]) -> Bool {
        events.last { $0.kind == .incomplete || $0.kind == .done }?.kind == .incomplete
    }

    public static func pending(_ events: [CleanupEvent]) -> [Pending] {
        Dictionary(grouping: events, by: \.planID).compactMap { plan, events in
            let sorted = events.sorted { $0.at < $1.at }
            guard !suspended(sorted) else { return nil }
            let start = sorted.lastIndex { $0.kind == .done }.map { $0 + 1 } ?? 0
            let open = sorted[start...]
            guard let first = open.first, let last = open.last else { return nil }
            return Pending(planID: plan, since: first.at, failedAttempts: open.filter { $0.kind == .failed }.count,
                           lastAt: last.at, confirmed: last.kind == .confirmed, reason: last.reason)
        }.sorted { $0.planID < $1.planID }
    }

    /// When the next automatic attempt is due.
    public static func nextAttempt(_ p: Pending) -> Date {
        p.lastAt.addingTimeInterval(delays[min(p.failedAttempts, delays.count - 1)])
    }

    /// Red needs-you: retention hasn't run for too many attempts or too long; the repository keeps growing.
    public static func escalated(_ p: Pending, now: Date = Date()) -> Bool {
        p.failedAttempts >= escalateAttempts || now.timeIntervalSince(p.since) >= escalateAge
    }
}

/// One writer per repository (DECISIONS 32): backup and forget/prune of plans sharing a repository take turns, so one
/// plan's prune never meets another's backup lock. A kernel lock, released if the holder dies.
@MainActor
public final class RepoWriteLock {
    private let fd: Int32
    private init(_ fd: Int32) { self.fd = fd }
    deinit { flock(fd, LOCK_UN); close(fd) }

    static func paths(_ repo: Repo) -> (lock: String, holder: String) {
        (AppPaths.runDir.appendingPathComponent("repo-\(repo.key).write").path,
         AppPaths.runDir.appendingPathComponent("repo-\(repo.key).writer").path)
    }

    /// Waits (without blocking the main actor) until no other plan writes to `repo`. `waiting` is called with the
    /// holder's plan id while waiting. Throws PreflightError after `timeout`, CancellationError on Stop.
    /// `planName` is what a waiting plan is told; the lock itself is on the location.
    public static func acquire(_ repo: Repo, planName: String, timeout: TimeInterval = 3 * 3600, job: ResticJob? = nil,
                               waiting: (String) -> Void = { _ in }) async throws -> RepoWriteLock {
        if job?.cancelled == true || Task.isCancelled { throw CancellationError() }
        let (lockPath, holderPath) = paths(repo)
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw PreflightError("Cannot open the repository's write lock") }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else { close(fd); throw PreflightError("Cannot lock destination") }
            let holder = (try? String(contentsOfFile: holderPath, encoding: .utf8)) ?? "another backup"
            guard timeout > 0 else { close(fd); throw PreflightError("\(repo.displayName) is busy with \(holder).") }
            waiting(holder)
            // The blocking syscall owns the descriptor. If cancellation or the deadline wins,
            // the waiter releases its descriptor as soon as the kernel wakes it.
            let (events, completion) = AsyncStream<Bool>.makeStream()
            let timer = DispatchWorkItem { completion.finish() }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
            job?.onCancel { completion.finish() }
            defer { timer.cancel(); job?.onCancel(nil) }
            DispatchQueue.global(qos: .utility).async {
                let acquired = flock(fd, LOCK_EX) == 0
                if case .terminated = completion.yield(acquired) { close(fd) }
                completion.finish()
            }
            var iterator = events.makeAsyncIterator()
            guard let acquired = await iterator.next() else {
                if job?.cancelled == true || Task.isCancelled { throw CancellationError() }
                throw PreflightError("\(repo.displayName) is busy with \(holder). Try again when it finishes.")
            }
            guard acquired else { close(fd); throw PreflightError("Cannot lock destination") }
            if job?.cancelled == true { close(fd); throw CancellationError() }
        }
        try? planName.write(toFile: holderPath, atomically: true, encoding: .utf8)
        return RepoWriteLock(fd)
    }
}
