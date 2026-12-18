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
        // Unreadable config: keep it for inspection instead of overwriting it on the next save.
        let bak = AppPaths.config.appendingPathExtension("bak")
        try? FileManager.default.removeItem(at: bak)
        try? FileManager.default.moveItem(at: AppPaths.config, to: bak)
        return Config()
    }
    public static func save(_ c: Config) {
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
