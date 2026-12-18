import Foundation
import SystemConfiguration

/// The name this install records as every snapshot's host (`restic backup --host`).
/// It identifies the install, not the network: generated once on first use, kept in `identity.json`, and never
/// re-derived, so DHCP/DNS hostname changes can't make snapshots "someone else's" or split forget groups.
public struct HostIdentity: Codable, Equatable {
    public var name: String
    /// Earlier names whose snapshots still count as this install's: the machine hostname restic used before
    /// macrest pinned one, and every name this install was renamed from.
    public var knownHosts: [String]
    public var created: Date

    public init(name: String, knownHosts: [String] = [], created: Date = Date()) {
        self.name = name; self.knownHosts = knownHosts; self.created = created
    }

    /// `name` first, then the older names.
    public var all: [String] { HostIdentity.dedup([name] + knownHosts) }

    static var url: URL { AppPaths.support.appendingPathComponent("identity.json") }
    static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e
    }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    /// Loads the identity, creating it on first use. The app and a runner may race here: creation is a
    /// `link(2)` of a fully written temp file, so exactly one wins and everyone reads the winner.
    public static func current() -> HostIdentity {
        if let i = read() { return i }
        if FileManager.default.fileExists(atPath: url.path) {  // unreadable: keep it for inspection
            let bak = url.appendingPathExtension("bak")
            try? FileManager.default.removeItem(at: bak)
            try? FileManager.default.moveItem(at: url, to: bak)
        }
        let fresh = make(seed: localHostNameSetting(), machineHostname: localHostname())
        if let d = try? encoder.encode(fresh) {
            let tmp = url.deletingLastPathComponent().appendingPathComponent(".identity.\(getpid()).tmp")
            if (try? writePrivate(d, to: tmp)) != nil {
                _ = Darwin.link(tmp.path, url.path)  // fails with EEXIST if someone else won
                try? FileManager.default.removeItem(at: tmp)
            }
        }
        return read() ?? fresh
    }

    static func read() -> HostIdentity? {
        guard let d = try? Data(contentsOf: url), let i = try? decoder.decode(HostIdentity.self, from: d),
              !i.name.isEmpty else { return nil }
        return i
    }

    /// Renames the install. The old name moves to `knownHosts`, so its snapshots keep counting.
    @discardableResult
    public static func rename(to newName: String) throws -> HostIdentity {
        let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValid(n) else { throw ResticError(message: "Use letters, digits, '-', '_' or '.' (up to 64).") }
        var i = current()
        guard n != i.name else { return i }
        i.knownHosts = dedup([i.name] + i.knownHosts).filter { $0 != n }
        i.name = n
        try writePrivate(try encoder.encode(i), to: url)
        return i
    }

    public static func isValid(_ n: String) -> Bool {
        !n.isEmpty && n.count <= 64 && n.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

    /// First-run identity: the Bonjour name (System Settings > Sharing > Local hostname, already the short form
    /// without a domain) if set, else a random `mac-xxxxxx`. The current machine hostname, full and short, is
    /// remembered so snapshots restic made before the pin still count.
    static func make(seed: String?, machineHostname: String, now: Date = Date()) -> HostIdentity {
        let short = { (s: String) in s.split(separator: ".").first.map(String.init) ?? s }
        var name = short(seed ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !isValid(name) { name = "mac-" + String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(6)) }
        let known = dedup([machineHostname, short(machineHostname)]).filter { $0 != name && !$0.isEmpty }
        return HostIdentity(name: name, knownHosts: known, created: now)
    }

    static func dedup(_ a: [String]) -> [String] {
        var seen = Set<String>()
        return a.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

/// `scutil --get LocalHostName`, without spawning a process.
func localHostNameSetting() -> String? {
    SCDynamicStoreCopyLocalHostName(nil) as String?
}
