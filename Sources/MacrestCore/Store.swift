import Foundation
import Security

public func pidAlive(_ pid: Int32) -> Bool {
    kill(pid, 0) == 0 || errno == EPERM
}

public enum AppPaths {
    /// `MACREST_HOME` overrides the location (used by tests).
    public static var support: URL {
        let u: URL
        if let h = ProcessInfo.processInfo.environment["MACREST_HOME"], !h.isEmpty {
            u = URL(fileURLWithPath: h, isDirectory: true)
        } else {
            u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("macrest", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    public static var config: URL { support.appendingPathComponent("config.json") }
    public static var history: URL { support.appendingPathComponent("history.sqlite") }
    public static var runDir: URL {
        let u = support.appendingPathComponent("run", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    public static var logs: URL {
        let u = support.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    public static func lock(_ planID: String) -> URL { runDir.appendingPathComponent(planID + ".lock") }
    public static func status(_ planID: String) -> URL { runDir.appendingPathComponent(planID + ".json") }
}

func writePrivate(_ data: Data, to url: URL) throws {
    try data.write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
}

public enum ConfigStore {
    public static let changed = Notification.Name(Identity.bundleID + ".config-changed")
    /// Missing file: an empty config (a new install). Unreadable or invalid file: `loadFailed`, and the file is left
    /// untouched for the person to fix. Loading never changes anything on disk: every process (app, runner, CLI) loads.
    public static func load() -> Config {
        let d: Data
        do { d = try Data(contentsOf: AppPaths.config) } catch {
            if (error as NSError).code == NSFileReadNoSuchFileError { return Config() }
            return failed("cannot read it (\(error.localizedDescription))")
        }
        do { return try JSONDecoder().decode(Config.self, from: d) } catch {
            return failed(describe(error))
        }
    }

    private static func failed(_ why: String) -> Config {
        var c = Config()
        c.loadFailed = true
        c.loadError = why
        return c
    }

    /// A decoding error as a person can act on it: what and where.
    static func describe(_ error: Error) -> String {
        func path(_ c: DecodingError.Context) -> String {
            let p = c.codingPath.map { $0.intValue.map { "[\($0)]" } ?? "." + $0.stringValue }.joined()
            return p.isEmpty ? "" : " at \(p.hasPrefix(".") ? String(p.dropFirst()) : p)"
        }
        switch error as? DecodingError {
        case .dataCorrupted(let c): return "not valid JSON\(path(c)): \(c.debugDescription)"
        case .keyNotFound(let k, let c): return "missing “\(k.stringValue)”\(path(c))"
        case .typeMismatch(_, let c), .valueNotFound(_, let c): return "wrong value\(path(c)): \(c.debugDescription)"
        default: return error.localizedDescription
        }
    }

    public static func save(_ c: Config) {
        guard !c.loadFailed else { return }  // never overwrite with the empty stand-in for an unreadable file
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? e.encode(c), (try? writePrivate(d, to: AppPaths.config)) != nil {
            DistributedNotificationCenter.default().postNotificationName(changed, object: nil, userInfo: nil, deliverImmediately: true)
        }
    }
}

/// Values the user typed into macrest (`SecretSource.stored`) live in the login Keychain, not in config.json.
/// Account is "<repository id>/password" or "<repository id>/env/<KEY>" (a value typed into an earlier build sits under
/// the location's key until it is first read), so plans sharing a repository share its secrets.
/// The runner's side of an unreadable config: say so once per version of the file (a tick runs every minute), then bail.
public enum ConfigAlert {
    public static let exitCode: Int32 = 78  // EX_CONFIG

    public static func raise(_ config: Config) {
        let why = config.loadError ?? "unknown error"
        FileHandle.standardError.write(Data("config.json can't be read: \(why). Nothing runs until it is fixed.\n".utf8))
        let attrs = try? FileManager.default.attributesOfItem(atPath: AppPaths.config.path)
        let stamp = "\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)/\(attrs?[.size] ?? 0)"
        let marker = AppPaths.runDir.appendingPathComponent("config-alert")
        guard (try? String(contentsOf: marker, encoding: .utf8)) != stamp else { return }
        try? stamp.write(to: marker, atomically: true, encoding: .utf8)
        Notifier.post("macrest can't read its settings", "config.json: \(why). No backups run until it is fixed.")
    }
}

public enum Keychain {
    static let service = Identity.bundleID + ".repo"

    static func base(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
    /// Existing generic-password items (service + account only; secrets are never read) for a picker,
    /// excluding macrest's own. Searches the default keychain list, which covers the login keychain.
    public static func existingItems() -> [(service: String, account: String)] {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecReturnAttributes as String: true,
                                kSecMatchLimit as String: kSecMatchLimitAll]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let items = out as? [[String: Any]] else { return [] }
        let pairs = items.compactMap { d -> (service: String, account: String)? in
            guard let s = d[kSecAttrService as String] as? String, !s.isEmpty,
                  let a = d[kSecAttrAccount as String] as? String,
                  !s.hasPrefix(Identity.bundleID) else { return nil }
            return (s, a)
        }
        var seen = Set<String>()
        return pairs.filter { seen.insert($0.service + "\u{0}" + $0.account).inserted }
            .sorted { ($0.service, $0.account) < ($1.service, $1.account) }
    }

    /// Any generic password's secret, by service + account (a "Keychain item" source). Only macrest-run calls this.
    public static func readItem(service: String, account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        var s = String(decoding: d, as: UTF8.self)
        while s.hasSuffix("\n") || s.hasSuffix("\r") { s.removeLast() }
        return s
    }

    public static func loadValue(account: String) -> String? {
        var q = base(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    public static func saveValue(_ value: String, account: String) throws {
        let data = Data(value.utf8)
        var status = SecItemUpdate(base(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base(account); add[kSecValueData as String] = data
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ResticError(message: "Keychain error \(status)") }
    }
    public static func deleteValue(account: String) { SecItemDelete(base(account) as CFDictionary) }

    /// Removes every stored slot a repo can own.
    public static func deleteSlots(of repo: Repo) {
        for s in repo.slotKeys {
            deleteValue(account: s + "/password")
            for k in repo.env.keys { deleteValue(account: s + "/env/" + k) }
        }
    }
}

/// How a chosen Keychain item is shown. A generic password is identified by service + account together, so the
/// account is shown only when another item shares the service (otherwise it is noise).
public enum KeychainLabel {
    public static func label(service: String, account: String, among items: [(service: String, account: String)]) -> String {
        let shared = items.filter { $0.service == service }.count > 1
        return shared ? "\(service) · \(account)" : service
    }
}

/// The Test Connection light in the plan editor: untested (orange), testing, connected (green), failed (red).
/// `key` fingerprints the inputs (repository, password and credential sources, typed values): any change makes it
/// untested again, and a result for inputs that changed while the test ran is dropped.
public struct ConnectionLight: Equatable {
    /// `empty`: reachable, but there is no repository there yet (orange: initialize it, never silently).
    public enum State: Equatable { case untested, testing, connected, empty, failed(String) }
    public private(set) var state: State = .untested
    private var key: Int?
    public init() {}

    public mutating func begin(_ key: Int) { state = .testing; self.key = key }
    public mutating func finish(_ key: Int, error: String?) {
        guard key == self.key, state == .testing else { return }
        state = error.map { .failed($0) } ?? .connected
    }
    /// The editors' shared save rule: Save is allowed once the fields are valid, but without a passing test it asks
    /// first ("Save without a passing test?"), so an offline destination can still be saved on purpose.
    public var saveNeedsConfirmation: Bool { state != .connected }

    public mutating func finishEmpty(_ key: Int) {
        guard key == self.key, state == .testing else { return }
        state = .empty
    }
    public mutating func inputsChanged(_ key: Int) {
        guard key != self.key else { return }
        state = .untested; self.key = nil
    }
}
