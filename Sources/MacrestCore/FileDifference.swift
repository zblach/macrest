import Foundation
import Darwin

enum LiveComparison {
    static func compareFolder(root: String, path: String, saved: [String: [Node]], limit: Int = 100_000) async throws -> [BrowserEntry] {
        var changes = [BrowserEntry]()
        var pending = [path]
        var remaining = limit
        var seen = Set<String>()
        while let folder = pending.popLast() {
            try Task.checkCancellation()
            guard seen.insert(folder).inserted, CurrentFile.source(for: folder, in: [path]) != nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let live = try CurrentFile.children(root: root, path: folder, limit: remaining)
            remaining -= live.count
            guard let nodes = saved[folder] else { throw CocoaError(.fileReadCorruptFile) }
            for row in BrowserEntry.rows(nodes, current: live, path: folder) {
                if row.saved?.isDir == true && row.current?.type == "dir" {
                    pending.append(row.id)
                } else if row.difference != "Same metadata" {
                    changes.append(row)
                }
            }
        }
        return changes
    }

    static func compareFile(root: String, path: String, saved: Data) async throws -> String {
        let fd = try CurrentFile.openPath(root: root, path: path, file: true)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= CurrentFile.limit else {
            throw ResticError(message: "The current item must be a regular file up to 2 MB.")
        }
        var current = Data()
        while let data = try handle.read(upToCount: 65536), !data.isEmpty {
            try Task.checkCancellation()
            current.append(data)
            guard current.count <= CurrentFile.limit else { throw CocoaError(.fileReadTooLarge) }
        }
        return Self.fileDifference(saved, current)
    }

    static func fileDifference(_ saved: Data, _ current: Data) -> String {
        if saved == current { return "Identical files" }
        guard !saved.contains(0), !current.contains(0),
              let old = String(data: saved, encoding: .utf8), let new = String(data: current, encoding: .utf8) else {
            return "Binary contents differ (\(saved.count) → \(current.count) bytes)."
        }
        let before = old.components(separatedBy: "\n")
        let after = new.components(separatedBy: "\n")
        guard before.count + after.count <= 4000 else { return "Contents differ. Too many lines to preview." }
        let delta = after.difference(from: before)
        guard !delta.isEmpty else { return "File encodings differ." }
        let removed = Set(delta.removals.compactMap { change -> Int? in
            if case let .remove(i, _, _) = change { return i }
            return nil
        })
        let added = Set(delta.insertions.compactMap { change -> Int? in
            if case let .insert(i, _, _) = change { return i }
            return nil
        })
        // Walk both versions together, keeping two lines of context around each edit.
        var lines = [String](), context = [String]()
        var i = 0, j = 0, trailing = 0
        while i < before.count || j < after.count {
            if removed.contains(i) || added.contains(j) {
                if context.count > 2 { lines.append("…") }
                lines += context.suffix(2)
                context.removeAll()
                while removed.contains(i) { lines.append("− \(i + 1)  \(before[i])"); i += 1 }
                while added.contains(j) { lines.append("+ \(j + 1)  \(after[j])"); j += 1 }
                trailing = 2
            } else {
                let line = "  \(j + 1)  \(after[j])"
                if trailing > 0 { lines.append(line); trailing -= 1 }
                else { context.append(line) }
                i += 1
                j += 1
            }
        }
        return lines.joined(separator: "\n")
    }
}
