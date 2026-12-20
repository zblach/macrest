import Foundation

/// The operation a front end is running in its own process (restore, check: backups always run in macrest-run).
public struct ActiveOp {
    public var record: OperationRecord
    public let job: ResticJob
    public var progress: BackupProgress?
}

/// What the front end is doing right now.
///
///     idle ──start──▶ running ──finish──▶ idle
///                        │
///                        └─stop requested─▶ stopping ──process exits──▶ idle
public enum RunState {
    case idle
    case running(ActiveOp)
    case stopping(ActiveOp)

    public var active: ActiveOp? {
        switch self {
        case .idle: return nil
        case .running(let a), .stopping(let a): return a
        }
    }
    public var isIdle: Bool { if case .idle = self { return true } else { return false } }
    public var isStopping: Bool { if case .stopping = self { return true } else { return false } }
}

/// Restores and checks asked for from a front end, one at a time, each recorded in the log as it starts and ends
/// (through macrest-run when the front end can't write it, DECISIONS 33).
@MainActor
public final class Operations {
    public private(set) var state: RunState = .idle { didSet { onChange?() } }
    public var onChange: (() -> Void)?

    private struct Spec {
        var kind: OperationRecord.Kind
        var repoID: String
        var title: String
        var work: (ResticJob) async throws -> String
    }
    private var queue: [Spec] = []
    private var draining = false

    public init() {}

    public func check(_ repo: Repo, title: String, commands: Commands, resticPath: String?) {
        guard commands.resticAvailable(resticPath) else { return Self.recordFailure(.check, repoID: repo.key, title: title, error: Self.noRestic) }
        enqueue(Spec(kind: .check, repoID: repo.key, title: title) { job in
            try await commands.check(repo, resticPath: resticPath, job: job)
            return "Repository is healthy"
        })
    }

    public func restore(_ repo: Repo, snapshot: Snapshot, includes: [String], target: String, commands: Commands, resticPath: String?) {
        guard commands.resticAvailable(resticPath) else {
            return Self.recordFailure(.restore, repoID: repo.key, title: snapshot.shortId, error: Self.noRestic)
        }
        enqueue(Spec(kind: .restore, repoID: repo.key, title: snapshot.shortId) { job in
            try await commands.restore(repo, snapshot: snapshot.id, includes: includes, target: target, resticPath: resticPath, job: job)
            return "Restored to \(target)"
        })
    }

    public func cancelCurrent() {
        guard case .running(let a) = state else { return }
        state = .stopping(a)
        a.job.cancel()
    }

    private static let noRestic = ResticError(message: "restic not found. Run `brew install restic` or set its path in Settings.")

    private func enqueue(_ spec: Spec) {
        queue.append(spec)
        guard !draining else { return }
        draining = true
        Task {
            while !queue.isEmpty { await execute(queue.removeFirst()) }
            draining = false
        }
    }

    private func execute(_ s: Spec) async {
        var rec = OperationRecord(kind: s.kind, planID: nil, repoID: s.repoID, title: s.title)
        rec.pid = getpid()
        History.append(rec)
        let job = ResticJob()
        state = .running(ActiveOp(record: rec, job: job, progress: nil))
        do {
            rec.message = try await s.work(job)
            rec.status = .success
        } catch {
            if job.cancelled || error is CancellationError {
                rec.status = .cancelled
                rec.message = "Cancelled"
            } else {
                rec.status = .failed
                rec.message = error.localizedDescription
                Notifier.post("\(s.kind.rawValue.capitalized) failed: \(s.title)", rec.message.split(separator: "\n").first.map(String.init) ?? rec.message)
            }
        }
        rec.end = Date()
        History.append(rec)
        state = .idle
    }

    static func recordFailure(_ kind: OperationRecord.Kind, repoID: String, title: String, error: Error) {
        var rec = OperationRecord(kind: kind, planID: nil, repoID: repoID, title: title)
        rec.status = .failed
        rec.message = error.localizedDescription
        rec.end = Date()
        History.append(rec)
        Notifier.post("\(kind.rawValue.capitalized) failed: \(title)", rec.message.split(separator: "\n").first.map(String.init) ?? rec.message)
    }
}
