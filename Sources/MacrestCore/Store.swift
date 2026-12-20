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
    public static func load() -> Config {
        guard let d = try? Data(contentsOf: AppPaths.config) else { return Config() }
        if let c = try? JSONDecoder().decode(Config.self, from: d) { return c }
        // Unreadable config: keep it for inspection instead of overwriting it on the next save, and say so, so
        // nothing treats "unreadable" as "no plans" (that would remove every LaunchAgent).
        let bak = AppPaths.config.appendingPathExtension("bak")
        try? FileManager.default.removeItem(at: bak)
        try? FileManager.default.moveItem(at: AppPaths.config, to: bak)
        var c = Config()
        c.loadFailed = true
        return c
    }
    public static func save(_ c: Config) {
        guard !c.loadFailed else { return }  // never overwrite with the empty stand-in for an unreadable file
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? e.encode(c) { try? writePrivate(d, to: AppPaths.config) }
    }
}

/// Values the user typed into macrest (`SecretSource.stored`) live in the login Keychain, not in config.json.
/// Account is "<repo key>/password" or "<repo key>/env/<KEY>", so plans sharing a repository share its secrets.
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
        deleteValue(account: repo.key + "/password")
        for k in repo.env.keys { deleteValue(account: repo.key + "/env/" + k) }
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
