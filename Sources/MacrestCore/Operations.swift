import Foundation

/// The caller supplies only the saved destination ID. Its connection, credentials
/// and executable are resolved by the worker from the current configuration.
public enum RepositoryOperation: Codable {
    case check
    case restore(snapshot: String, includes: [String], target: String)

    public static func cancel(_ id: UUID) {
        DistributedNotificationCenter.default().postNotificationName(cancelName, object: id.uuidString,
                                                                     userInfo: nil, deliverImmediately: true)
    }
    private static let cancelName = Notification.Name(Identity.bundleID + ".cancel-operation")

    @MainActor public func execute(destination: String) async -> Int32 {
        let config = ConfigStore.load()
        guard let repo = config.repository(destination) else { return 2 }
        var record: OperationRecord
        switch self {
        case .check:
            record = OperationRecord(kind: .check, planID: nil, repoID: repo.ident, title: repo.displayName)
        case .restore(let snapshot, _, _):
            record = OperationRecord(kind: .restore, planID: nil, repoID: repo.ident, title: String(snapshot.prefix(8)))
        }
        let job = ResticJob()
        let center = DistributedNotificationCenter.default()
        let token = center.addObserver(forName: Self.cancelName, object: record.id.uuidString, queue: .main) { _ in job.cancel() }
        defer { center.removeObserver(token) }
        record.pid = getpid()
        History.append(record)
        do {
            guard !repo.hasHooks else { throw PreflightError(Repo.reviewMessage) }
            guard let bin = Restic.locate(override: config.resticPath) else { throw PreflightError("restic not found") }
            let writer = try await RepoWriteLock.acquire(repo, planName: record.kind.rawValue, job: job)
            defer { withExtendedLifetime(writer) {} }
            let restic = try await BackupRunner.resolved(bin, repo)
            switch self {
            case .check:
                try await restic.check(repo: repo, job: job)
                record.message = "Repository is healthy"
            case .restore(let snapshot, let includes, let target):
                try await restic.restore(snapshot: snapshot, includes: includes, target: target, repo: repo, job: job)
                record.message = "Restored to \(target)"
            }
            record.status = .success
        } catch {
            record.status = job.cancelled || error is CancellationError ? .cancelled : .failed
            record.message = Scrubber.current.scrub(error.localizedDescription)
            if record.status == .failed {
                Notifier.post("\(record.kind.rawValue.capitalized) failed: \(record.title)", Preflight.firstLine(record.message))
            }
        }
        record.end = Date()
        History.append(record)
        return record.status == .success ? 0 : 1
    }
}
