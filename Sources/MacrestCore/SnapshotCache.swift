import Foundation

/// Waiters share an operation. Cancelling the last waiter also cancels the underlying request.
@MainActor
final class SharedRead<Value> {
    private let task: Task<Value, Error>
    private var waiters = Set<UUID>()

    init(_ operation: @escaping @MainActor () async throws -> Value) {
        task = Task { try await operation() }
    }

    private func leave(_ id: UUID) {
        if waiters.remove(id) != nil && waiters.isEmpty { task.cancel() }
    }

    func value() async throws -> Value {
        let id = UUID()
        waiters.insert(id)
        defer { leave(id) }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            Task { @MainActor in self.leave(id) }
        }
    }
}

/// Immutable data only. One active directory batch per tree lets foreground reads reuse
/// background results even when the original batch contained multiple folders.
@MainActor
public final class SnapshotFolders {
    public static let limit = 100_000
    private final class Folder {
        let nodes: [Node]
        init(_ nodes: [Node]) { self.nodes = nodes }
    }
    private let listings = NSCache<NSString, Folder>()
    private let files = NSCache<NSString, NSData>()
    private var batches = [String: SharedRead<[String: [Node]]>]()
    private var downloads = [String: SharedRead<Data>]()

    public init() {
        listings.totalCostLimit = Self.limit
        files.totalCostLimit = 8 * 1024 * 1024
    }

    public subscript(tree: String, path: String) -> [Node]? {
        listings.object(forKey: (tree + ":" + path) as NSString)?.nodes
    }

    public func file(tree: String, path: String, load: @escaping @MainActor () async throws -> Data) async throws -> Data {
        let key = tree + ":" + path
        if let data = files.object(forKey: key as NSString) { return data as Data }
        if let active = downloads[key] { return try await active.value() }
        let request = SharedRead { [self] in
            defer { downloads[key] = nil }
            let data = try await load()
            files.setObject(data as NSData, forKey: key as NSString, cost: max(1, data.count))
            return data
        }
        downloads[key] = request
        return try await request.value()
    }

    @discardableResult public func fill(tree: String, load: @escaping @MainActor () async throws -> [String: [Node]]) async throws -> [String: [Node]] {
        while let active = batches[tree] {
            // Failed speculative work is retried by the caller with its own scope.
            _ = try? await active.value()
            try Task.checkCancellation()
        }
        let request = SharedRead { [self] in
            defer { batches[tree] = nil }
            let result = try await load()
            for (path, nodes) in result {
                listings.setObject(Folder(nodes), forKey: (tree + ":" + path) as NSString, cost: max(nodes.count, 1))
            }
            return result
        }
        batches[tree] = request
        return try await request.value()
    }
}
