import SwiftUI
import MacrestCore

struct SelectionDifference: View {
    @EnvironmentObject var app: AppState
    let plan: Plan
    let snapshot: Snapshot
    let item: Node
    let cache: SnapshotFolders
    @State private var changes: [BrowserEntry] = []
    @State private var text: String?
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(item.name) · \(snapshot.time.formatted()) → This Mac")
                .lineLimit(1).truncationMode(.middle).help(item.path).padding(8)
            if loading {
                ProgressView("Comparing…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error {
                Text(error).textSelection(.enabled).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let text {
                ScrollView([.horizontal, .vertical]) {
                    Text(text).font(.callout.monospaced()).textSelection(.enabled).padding()
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                Table(changes) {
                    TableColumn("Change") { row in Text(row.difference) }
                    TableColumn("Item") { row in
                        Text(String(row.id.dropFirst(item.path.count + 1))).lineLimit(1).truncationMode(.middle).help(row.id)
                    }
                }.overlay {
                    if changes.isEmpty { Text("No size or date changes found").foregroundStyle(.secondary) }
                }
                Text("Compared by size and date. Added items can include excluded files.")
                    .font(.caption).foregroundStyle(.secondary).padding(8)
            }
        }
        .task { await compare() }
    }

    private func compare() async {
        defer { loading = false }
        guard CurrentFile.source(for: item.path, in: plan.paths) != nil else {
            error = "This item is outside the current backup sources."
            return
        }
        do {
            if item.isDir {
                let tree = try await cache.fill(tree: snapshot.contentsID) { try await snapshotTree() }
                try Task.checkCancellation()
                changes = try await app.commands.compareFolder(planID: plan.id, path: item.path, saved: tree)
            } else {
                let saved = try await cache.file(tree: snapshot.contentsID, path: item.path) {
                    try await app.commands.snapshotFile(plan.repo, snapshot: snapshot.id, node: item)
                }
                try Task.checkCancellation()
                text = try await app.commands.compareFile(planID: plan.id, path: item.path, saved: saved)
            }
        } catch {
            self.error = error is CocoaError ? "The current item is missing or inaccessible on this Mac." : error.localizedDescription
        }
    }

    private func snapshotTree() async throws -> [String: [Node]] {
        var result = [String: [Node]]()
        var remaining = SnapshotFolders.limit
        func charge(_ count: Int) throws {
            remaining -= max(1, count)
            if remaining < 0 { throw ResticError(message: "This comparison exceeds 100,000 items. Choose a smaller folder.") }
        }
        var pending = [item.path]
        var missing = [String]()
        while let path = pending.popLast() {
            try Task.checkCancellation()
            guard result[path] == nil else { continue }
            if let nodes = cache[snapshot.contentsID, path] {
                try charge(nodes.count)
                result[path] = nodes
                pending += nodes.filter(\.isDir).map(\.path)
            } else {
                missing.append(path)
            }
        }
        guard !missing.isEmpty else { return result }
        // Ask for all uncached branches together. Stay within the macOS argument limit.
        var repo = plan.repo
        repo.browseAhead = .tree
        var batch = [String]()
        var bytes = 0
        while let path = missing.popLast() {
            batch.append(path)
            bytes += path.utf8.count + 1
            if bytes < 48 * 1024 && !missing.isEmpty { continue }
            let tree = try await app.commands.readAhead(repo, snapshot: snapshot.id, paths: batch,
                                                        resticPath: app.config.resticPath, limit: remaining)
            for (folder, nodes) in tree {
                try charge(nodes.count)
                result[folder] = nodes
            }
            batch = []
            bytes = 0
        }
        return result
    }
}
