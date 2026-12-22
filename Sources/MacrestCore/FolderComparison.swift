import Foundation
import Darwin

/// A single level of metadata. Never read file contents or descend into a link.
public struct CurrentFile: Codable {
    public let name: String
    public let type: String
    public let size: Int64?
    public let modified: Date?

    public static func source(for path: String, in paths: [String]) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return paths.map(ParentSelection.normalize).first {
            !$0.isEmpty && ($0 == "/" || path == $0 || path.hasPrefix($0 + "/"))
        }
    }

    static let limit = 2 * 1024 * 1024

    static func openPath(root: String, path: String, file: Bool = false) throws -> Int32 {
        guard source(for: path, in: [root]) == root else { throw CocoaError(.fileReadNoPermission) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let fileFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var fd = open(root, file && root == path ? fileFlags : flags)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let parts = path.dropFirst(root.count).split(separator: "/")
        for (index, part) in parts.enumerated() {
            let next = openat(fd, String(part), file && index == parts.count - 1 ? fileFlags : flags)
            close(fd)
            guard next >= 0 else { throw CocoaError(.fileReadUnknown) }
            fd = next
        }
        return fd
    }

    static func children(root: String, path: String, limit: Int = 100_000) throws -> [CurrentFile] {
        let fd = try openPath(root: root, path: path)
        guard let directory = fdopendir(fd) else { close(fd); throw CocoaError(.fileReadUnknown) }
        defer { closedir(directory) }
        var files = [CurrentFile]()
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw CocoaError(.fileReadUnknown) }
                return files
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            guard name != ".", name != ".." else { continue }
            guard files.count < limit else { throw ResticError(message: "This comparison exceeds 100,000 items. Choose a smaller folder.") }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                files.append(CurrentFile(name: name, type: "unknown", size: nil, modified: nil))
                continue
            }
            let kind = info.st_mode & S_IFMT
            let type = kind == S_IFDIR ? "dir" : kind == S_IFREG ? "file" : kind == S_IFLNK ? "symlink" : "other"
            let time = info.st_mtimespec
            let date = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec / 1_000_000) / 1000)
            files.append(CurrentFile(name: name, type: type, size: type == "file" ? info.st_size : nil, modified: date))
        }
    }
}

public struct BrowserEntry: Identifiable, Codable {
    public let id: String
    public let saved: Node?
    public let current: CurrentFile?
    public var name: String { saved?.name ?? current?.name ?? "" }
    public var isDirectory: Bool { saved?.isDir ?? (current?.type == "dir") }

    public var difference: String {
        guard let saved else { return "Added" }
        guard let current else { return "Removed" }
        guard current.type != "unknown" else { return "Unavailable" }
        guard current.type == saved.type else { return "Type changed" }
        if saved.isDir { return "Folder" }
        guard saved.type == "file", let then = saved.mtime, let now = current.modified,
              let size = saved.size else { return "Not compared" }
        return size == current.size && abs(then.timeIntervalSince(now)) < 0.0005 ? "Same metadata" : "Changed"
    }

    public static func rows(_ nodes: [Node], current: [CurrentFile]?, path: String) -> [BrowserEntry] {
        var byName = [String: CurrentFile]()
        for file in current ?? [] { byName[file.name] = file }
        let saved = nodes.map { BrowserEntry(id: $0.path, saved: $0, current: byName.removeValue(forKey: $0.name)) }
        guard !byName.isEmpty else { return saved }
        let prefix = path == "/" ? "/" : path + "/"
        return saved + byName.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { BrowserEntry(id: prefix + $0.name, saved: nil, current: $0) }
    }
}
