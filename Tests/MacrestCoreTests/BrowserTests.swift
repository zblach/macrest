import Foundation
import Testing
@testable import MacrestCore

struct BrowserTests {
    @MainActor @Test func sharedDownloads() async throws {
        let cache = SnapshotFolders()
        var count = 0
        let load: @MainActor () async throws -> Data = {
            count += 1
            try await Task.sleep(for: .milliseconds(30))
            return Data([42])
        }
        let first = Task { try await cache.file(tree: "tree", path: "/file", load: load) }
        let second = Task { try await cache.file(tree: "tree", path: "/file", load: load) }
        let a = try await first.value
        let b = try await second.value
        #expect(a == b && count == 1)
        _ = try await cache.file(tree: "tree", path: "/file", load: load)
        #expect(count == 1)
        _ = try await cache.file(tree: "another", path: "/file", load: load)
        #expect(count == 2)
    }

    @MainActor @Test func overlappingBatches() async throws {
        let cache = SnapshotFolders()
        var requests = 0
        let fetch: @MainActor () async throws -> [String: [Node]] = {
            if let nodes = cache["tree", "/folder"] { return ["/folder": nodes] }
            requests += 1
            try await Task.sleep(for: .milliseconds(30))
            return ["/folder": [], "/other": []]
        }
        let a = Task { try await cache.fill(tree: "tree", load: fetch) }
        let b = Task { try await cache.fill(tree: "tree", load: fetch) }
        _ = try await a.value
        _ = try await b.value
        #expect(requests == 1)
        #expect(cache["tree", "/other"]?.isEmpty == true)
    }

    @Test func rejectUnrelatedSelection() async throws {
        var config = Config()
        config.plans = [Plan(id: "saved", paths: ["/photos"])]
        let request = ComparisonRequest(planID: "saved", path: "/other/file", selection: .file(Data()))
        await #expect(throws: CocoaError.self) { try await request.perform(config: config) }
    }

    @Test func textAndBinaryDifferences() {
        let saved = Data("old\nkeep\n".utf8), current = Data("new\nkeep\n".utf8)
        #expect(LiveComparison.fileDifference(saved, current) == "− 1  old\n+ 1  new\n  2  keep\n  3  ")
        let edits = LiveComparison.fileDifference(Data("a\nold\nmiddle\nb\nlast".utf8), Data("a\nnew\nmiddle\nc\nlast".utf8))
        #expect(edits == "  1  a\n− 2  old\n+ 2  new\n  3  middle\n− 4  b\n+ 4  c\n  5  last")
        #expect(LiveComparison.fileDifference(saved, saved) == "Identical files")
        #expect(LiveComparison.fileDifference(Data([0]), Data([1])).contains("Binary contents differ"))
    }

    @Test func compareSelectedSubtree() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("recipes")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("added".utf8).write(to: folder.appendingPathComponent("tea"))
        try Data("unrelated".utf8).write(to: root.appendingPathComponent("outside"))
        let old = try JSONDecoder().decode(Node.self, from: JSONSerialization.data(withJSONObject: [
            "name": "bread", "type": "file", "path": folder.path + "/bread"
        ]))
        let rows = try await LiveComparison.compareFolder(root: root.path, path: folder.path, saved: [folder.path: [old]])
        #expect(rows.map(\.name) == ["bread", "tea"])
        #expect(rows.map(\.difference) == ["Removed", "Added"])
    }

    @Test func sourceBoundaries() {
        let roots = ["/photos/"]
        #expect(CurrentFile.source(for: "/photos/trip", in: roots) == "/photos")
        for path in ["/photos2", "/photos/../private", "/photos/./trip", "photos", "/photos/\0"] {
            #expect(CurrentFile.source(for: path, in: roots) == nil)
        }
    }

    @Test func comparisonBudgetSpansFolders() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let child = root.appendingPathComponent("child")
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data().write(to: child.appendingPathComponent("one"))
        let node = try JSONDecoder().decode(Node.self, from: JSONSerialization.data(withJSONObject: [
            "name": "child", "type": "dir", "path": child.path
        ]))
        let saved = [root.path: [node], child.path: []]
        await #expect(throws: ResticError.self) {
            try await LiveComparison.compareFolder(root: root.path, path: root.path, saved: saved, limit: 1)
        }
    }

    @Test func compareFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.deletingLastPathComponent())
        try Data("abc".utf8).write(to: root.appendingPathComponent("new"))
        let files = try CurrentFile.children(root: root.path, path: root.path)
        #expect(files.first { $0.name == "new" }?.size == 3)
        #expect(files.first { $0.name == "link" }?.type == "symlink")
        #expect(throws: (any Error).self) { try CurrentFile.children(root: root.path, path: root.path + "/link") }
    }

    @Test func comparisonStates() throws {
        func node(_ name: String) throws -> Node {
            let json = #"{"path":"/\#(name)","name":"\#(name)","type":"file","size":3,"mtime":"2026-01-01T00:00:00Z"}"#
            return try JSONDecoder().decode(Node.self, from: Data(json.utf8))
        }
        let saved = try ["old", "same", "edit", "replaced"].map(node)
        let date = saved[0].mtime
        let files = [
            CurrentFile(name: "new", type: "file", size: 3, modified: date),
            CurrentFile(name: "same", type: "file", size: 3, modified: date),
            CurrentFile(name: "edit", type: "file", size: 4, modified: date),
            CurrentFile(name: "replaced", type: "dir", size: nil, modified: date)
        ]
        let rows = BrowserEntry.rows(saved, current: files, path: "/")
        #expect(rows.map(\.difference) == ["Removed", "Same metadata", "Changed", "Type changed", "Added"])
        #expect(rows.last?.saved == nil)
    }

    @Test func browsingDefaults() throws {
        let decoder = JSONDecoder()
        var repo = try decoder.decode(Repo.self, from: Data("{}".utf8))
        #expect(repo.browseAhead == nil)
        for mode in [Repo.BrowseAhead.level, .tree] {
            repo.browseAhead = mode
            #expect(try decoder.decode(Repo.self, from: JSONEncoder().encode(repo)).browseAhead == mode)
        }
    }

    @Test func listings() async throws {
        let fm = FileManager.default
        let script = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: script) }
        try """
        #!/bin/sh
        case "$*" in
          "ls --json --recursive snap /docs"|"ls --json snap /docs/a /docs/b") ;;
          *) exit 1 ;;
        esac
        cat <<'EOF'
        {"hostname":"test","struct_type":"snapshot"}
        {"name":"a","type":"dir","path":"/docs/a"}
        {"name":"file","type":"file","path":"/docs/a/file"}
        {"name":"b","type":"dir","path":"/docs/b"}
        EOF
        """.write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let restic = Restic(binary: script, env: ["PATH": "/usr/bin:/bin"])
        for recursive in [false, true] {
            let result = try await restic.listFolders(snapshot: "snap", paths: recursive ? ["/docs"] : ["/docs/a", "/docs/b"],
                                                      recursive: recursive, repo: Repo(), job: ResticJob(), ahead: true)
            #expect(result["/docs/a"]?.map(\.name) == ["file"])
            #expect(result["/docs/b"]?.isEmpty == true)
            #expect(result["/docs"]?.count == (recursive ? 2 : nil))
        }
    }
}
