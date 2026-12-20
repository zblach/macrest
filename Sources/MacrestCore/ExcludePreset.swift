import Foundation

/// A curated, versioned exclude list shipped in the app (`Resources/excludes/<name>.txt`), so improvements arrive with
/// app updates. A plan names the preset and may turn individual entries off; restic gets the bundled file itself, or,
/// when entries are off, a filtered copy written for the run.
public struct ExcludePreset: Equatable {
    public struct Entry: Equatable { public let pattern: String; public let reason: String }
    public let name: String
    public let version: Int
    public let entries: [Entry]
    public let url: URL

    public static let macOSHome = "macos-home"

    /// Where presets live: the app's Resources, or the source tree's (a bare `swift run`).
    static func directory() -> URL? {
        var candidates: [URL] = []
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent("excludes")) }
        let exe = Bundle.main.bundleURL
        candidates.append(exe.appendingPathComponent("Contents/Resources/excludes"))
        candidates.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/excludes").standardized)
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public static func load(_ name: String) -> ExcludePreset? {
        guard let dir = directory() else { return nil }
        let url = dir.appendingPathComponent(name + ".txt")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return parse(text, name: name, url: url)
    }

    /// Comment lines before an entry are its reason; the header line carries the version.
    public static func parse(_ text: String, name: String, url: URL) -> ExcludePreset {
        var version = 0, entries: [Entry] = [], reason: [String] = [], previous = ""
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                let c = line.dropFirst().trimmingCharacters(in: .whitespaces)
                if let r = c.range(of: "version "), entries.isEmpty, version == 0, let v = Int(c[r.upperBound...].prefix { $0.isNumber }) { version = v; continue }
                reason.append(c)
            } else if line.isEmpty {
                reason = []; previous = ""
            } else {
                // Consecutive entries under one comment share it.
                let r = reason.isEmpty ? previous : reason.joined(separator: " ")
                entries.append(Entry(pattern: line, reason: r))
                reason = []; previous = r
            }
        }
        return ExcludePreset(name: name, version: version, entries: entries, url: url)
    }

    /// The pattern with `$HOME` shown as `~` (for the editor).
    public static func display(_ pattern: String) -> String { pattern.replacingOccurrences(of: "$HOME", with: "~") }

    /// The file restic reads for a plan: the bundled one, or a filtered copy when the plan turned entries off.
    public static func file(for plan: Plan) -> String? {
        guard let name = plan.excludePreset, let p = load(name) else { return nil }
        let off = Set(plan.presetDisabled)
        if off.isEmpty || !p.entries.contains(where: { off.contains($0.pattern) }) { return p.url.path }
        let kept = p.entries.filter { !off.contains($0.pattern) }.map(\.pattern)
        let url = AppPaths.runDir.appendingPathComponent("preset-\(plan.id).txt")
        try? FileManager.default.createDirectory(at: AppPaths.runDir, withIntermediateDirectories: true)
        guard (try? (kept.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)) != nil else { return p.url.path }
        return url.path
    }

    /// New plans get the home-folder preset when a source is a home folder (or above it).
    public static func suggested(for paths: [String], home: String = NSHomeDirectory()) -> String? {
        paths.contains { Privacy.need($0, home: home) == .fullDiskAccess && !(($0 as NSString).expandingTildeInPath.hasPrefix(home + "/Library")) }
            ? macOSHome : nil
    }
}
