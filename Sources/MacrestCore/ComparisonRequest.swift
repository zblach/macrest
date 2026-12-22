import Foundation

/// Only the historical side travels to the runner. Live reads are confined to the saved plan.
public struct ComparisonRequest: Codable {
    enum Selection: Codable {
        case file(Data)
        case folder([String: [Node]])
    }
    let planID: String
    let path: String
    let selection: Selection

    public func perform(config: Config) async throws -> Data {
        guard !config.loadFailed, let plan = config.plans.first(where: { $0.id == planID }),
              let root = CurrentFile.source(for: path, in: plan.paths) else { throw CocoaError(.fileReadNoPermission) }
        let requirements = Privacy.requirements([path])
        if !requirements.isEmpty && !Privacy.hasFullDiskAccess() {
            var grants = History.privacyGrants
            grants.fullDiskAccess = false
            guard Privacy.decide(requirements, grants) == .ok else { throw CocoaError(.fileReadNoPermission) }
        }
        let encoder = JSONEncoder()
        switch selection {
        case .folder(let tree):
            return try await encoder.encode(LiveComparison.compareFolder(root: root, path: path, saved: tree))
        case .file(let data):
            return try await encoder.encode(LiveComparison.compareFile(root: root, path: path, saved: data))
        }
    }
}

extension Commands {
    private func compare<T: Decodable>(_ request: ComparisonRequest) async throws -> T {
        let input = try JSONEncoder().encode(request)
        try Task.checkCancellation()
        let process = try SpawnedProcess.launch(runner, ["compare-selection"], env: env, input: input)
        async let errors: Void = PipeLines.read(process.stderr) { _ in }
        var output = ""
        await withTaskCancellationHandler {
            await PipeLines.read(process.stdout) { output = $0 }
        } onCancel: {
            if !process.hasExited { process.stop() }
        }
        await errors
        let status = await process.wait()
        try Task.checkCancellation()
        guard status == 0 else {
            throw ResticError(message: output.isEmpty ? "Comparison unavailable. Check the backup’s source access." : output)
        }
        return try JSONDecoder().decode(T.self, from: Data(output.utf8))
    }

    public func compareFolder(planID: String, path: String, saved: [String: [Node]]) async throws -> [BrowserEntry] {
        try await compare(ComparisonRequest(planID: planID, path: path, selection: .folder(saved)))
    }

    public func compareFile(planID: String, path: String, saved: Data) async throws -> String {
        try await compare(ComparisonRequest(planID: planID, path: path, selection: .file(saved)))
    }
}
