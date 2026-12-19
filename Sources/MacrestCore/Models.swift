import CryptoKit
import Foundation

public struct Retention: Codable, Equatable, Hashable {
    public var keepLast: Int?
    public var keepHourly: Int?
    public var keepDaily: Int?
    public var keepWeekly: Int?
    public var keepMonthly: Int?
    public var keepYearly: Int?

    public init(keepLast: Int? = nil, keepHourly: Int? = nil, keepDaily: Int? = 7,
                keepWeekly: Int? = 4, keepMonthly: Int? = 12, keepYearly: Int? = nil) {
        self.keepLast = keepLast; self.keepHourly = keepHourly; self.keepDaily = keepDaily
        self.keepWeekly = keepWeekly; self.keepMonthly = keepMonthly; self.keepYearly = keepYearly
    }

    public var args: [String] {
        var a: [String] = []
        func add(_ flag: String, _ v: Int?) { if let v = v, v > 0 { a += [flag, String(v)] } }
        add("--keep-last", keepLast); add("--keep-hourly", keepHourly)
        add("--keep-daily", keepDaily); add("--keep-weekly", keepWeekly)
        add("--keep-monthly", keepMonthly); add("--keep-yearly", keepYearly)
        return a
    }
    public var isEmpty: Bool { args.isEmpty }
    public var summary: String {
        isEmpty ? "keep everything" : args.chunked2().map { "\($0.0.dropFirst(7)) \($0.1)" }.joined(separator: ", ")
    }
}

extension Array where Element == String {
    func chunked2() -> [(String, String)] {
        stride(from: 0, to: count - 1, by: 2).map { (self[$0], self[$0 + 1]) }
    }
}

/// Where a secret (repo password, cloud credential) comes from. macrest only ever *reads* the
/// referenced sources; it writes to the Keychain only for `.stored` values the user typed into macrest.
public enum SecretSource: Codable, Equatable, Hashable {
    case none
    /// A value typed into macrest, kept in macrest's own Keychain item.
    case stored
    /// An existing generic-password Keychain item, read via `/usr/bin/security`.
    case keychain(service: String, account: String)
    /// A shell command that prints the secret (e.g. `op read op://…`).
    case command(String)
    /// A file containing the secret.
    case file(String)

    public var summary: String {
        switch self {
        case .none: return "none"
        case .stored: return "stored in macrest"
        case .keychain(let s, let a): return "Keychain: \(s) / \(a)"
        case .command(let c): return "command: \(c)"
        case .file(let p): return "file: \(p)"
        }
    }
}

/// Where a backup goes. There is no separate repository entity: each plan carries its own destination,
/// and two plans that point at the same location are recognised by `key`.
public struct Repo: Codable, Equatable, Hashable {
    public var uri: String         // restic repository string: /path, sftp:..., s3:..., b2:..., rclone:...
    public var flags: [String]     // extra restic global flags, e.g. ["-o", "sftp.args=..."]
    public var password: SecretSource
    public var env: [String: SecretSource]
    public init(uri: String = "", flags: [String] = [], password: SecretSource = .stored,
                env: [String: SecretSource] = [:]) {
        self.uri = uri; self.flags = flags; self.password = password; self.env = env
    }

    enum CodingKeys: String, CodingKey { case uri, flags, password, env }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        uri = try c.decodeIfPresent(String.self, forKey: .uri) ?? ""
        flags = try c.decodeIfPresent([String].self, forKey: .flags) ?? []
        password = try c.decodeIfPresent(SecretSource.self, forKey: .password) ?? .stored
        env = try c.decodeIfPresent([String: SecretSource].self, forKey: .env) ?? [:]
    }

    /// Identity of the repository itself, derived from its location. Keys the shared cache of snapshots
    /// and the Keychain slots for typed secrets, so plans sharing a repository share both.
    public var key: String {
        var u = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        while u.count > 1 && u.hasSuffix("/") { u.removeLast() }
        let digest = SHA256.hash(data: Data(u.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

public struct Plan: Codable, Identifiable, Equatable, Hashable {
    public var id: String
    public var repo: Repo
    public var paths: [String]
    public var excludes: [String]
    /// Files of exclude patterns, referenced by path (not copied) and passed as --exclude-file.
    public var excludeFiles: [String]
    public var schedule: Schedule
    public var retention: Retention
    public var enabled: Bool
    /// A destination kept only for browsing and restoring: no sources, no schedule, no agent.
    public var restoreOnly: Bool
    /// Extra tags put on new snapshots. When set, existing snapshots carrying all of them count towards
    /// freshness too, which is how a plan adopts backups made before macrest.
    public var extraTags: [String]
    /// Override for how long without a matching snapshot counts as overdue; derived from the schedule if nil.
    public var expectedWithinHours: Double?
    /// restic --exclude-caches: skip directories holding a CACHEDIR.TAG.
    public var excludeCaches: Bool
    /// restic --one-file-system: don't cross into other mounted volumes under the sources.
    public var oneFileSystem: Bool
    /// Scheduled runs ask first (native notification: Run Now / Postpone 1 Hour / Skip); no answer means run.
    public var askFirst: Bool
    /// Shell command run before the preflight checks, e.g. `anylinuxfs mount …` (DECISIONS 23). Must be idempotent.
    /// Non-zero exit or timeout: the run couldn't start. Empty: none.
    public var setupCommand: String
    /// Seconds the setup command may take (a microVM boots, so generous).
    public var setupTimeout: Double
    /// Shell command run after the run whatever the outcome, e.g. unmount. Its failure is a note, not a status.
    public var teardownCommand: String
    public static let defaultSetupTimeout: Double = 120

    public init(id: String = "", repo: Repo = Repo(), paths: [String] = [], excludes: [String] = [], excludeFiles: [String] = [],
                schedule: Schedule = Schedule(kind: .daily), retention: Retention = Retention(),
                enabled: Bool = true, restoreOnly: Bool = false, extraTags: [String] = [],
                expectedWithinHours: Double? = nil, excludeCaches: Bool = true, oneFileSystem: Bool = false, askFirst: Bool = false,
                setupCommand: String = "", setupTimeout: Double = Plan.defaultSetupTimeout, teardownCommand: String = "") {
        self.id = id; self.repo = repo; self.paths = paths; self.excludes = excludes; self.excludeFiles = excludeFiles
        self.schedule = schedule; self.retention = retention; self.enabled = enabled
        self.restoreOnly = restoreOnly; self.extraTags = extraTags; self.expectedWithinHours = expectedWithinHours
        self.excludeCaches = excludeCaches; self.oneFileSystem = oneFileSystem; self.askFirst = askFirst
        self.setupCommand = setupCommand; self.setupTimeout = setupTimeout; self.teardownCommand = teardownCommand
    }

    enum CodingKeys: String, CodingKey {
        case id, repo, paths, excludes, excludeFiles, schedule, retention, enabled, restoreOnly, extraTags, expectedWithinHours, excludeCaches, oneFileSystem, askFirst
        case setupCommand, setupTimeout, teardownCommand
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        repo = try c.decodeIfPresent(Repo.self, forKey: .repo) ?? Repo()
        paths = try c.decodeIfPresent([String].self, forKey: .paths) ?? []
        excludes = try c.decodeIfPresent([String].self, forKey: .excludes) ?? []
        excludeFiles = try c.decodeIfPresent([String].self, forKey: .excludeFiles) ?? []
        schedule = try c.decodeIfPresent(Schedule.self, forKey: .schedule) ?? Schedule(kind: .daily)
        retention = try c.decodeIfPresent(Retention.self, forKey: .retention) ?? Retention()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        restoreOnly = try c.decodeIfPresent(Bool.self, forKey: .restoreOnly) ?? false
        extraTags = try c.decodeIfPresent([String].self, forKey: .extraTags) ?? []
        expectedWithinHours = try c.decodeIfPresent(Double.self, forKey: .expectedWithinHours)
        excludeCaches = try c.decodeIfPresent(Bool.self, forKey: .excludeCaches) ?? true
        oneFileSystem = try c.decodeIfPresent(Bool.self, forKey: .oneFileSystem) ?? false
        askFirst = try c.decodeIfPresent(Bool.self, forKey: .askFirst) ?? false
        setupCommand = try c.decodeIfPresent(String.self, forKey: .setupCommand) ?? ""
        setupTimeout = try c.decodeIfPresent(Double.self, forKey: .setupTimeout) ?? Plan.defaultSetupTimeout
        teardownCommand = try c.decodeIfPresent(String.self, forKey: .teardownCommand) ?? ""
    }

    /// Same tag convention as Backrest, so snapshots stay interchangeable.
    public var tag: String { "plan:\(id)" }
    /// Tags a snapshot must carry to count as this plan's.
    public var matchTags: [String] { extraTags.isEmpty ? [tag] : extraTags }
    public var freshnessHours: Double { expectedWithinHours ?? schedule.expectedWindowHours }
}

public struct Config: Codable, Equatable {
    public var plans: [Plan] = []
    /// Optional restic binary override (shared by the app and the headless runner).
    public var resticPath: String?
    public init() {}

    enum CodingKeys: String, CodingKey { case plans, resticPath }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        plans = try c.decodeIfPresent([Plan].self, forKey: .plans) ?? []
        resticPath = try c.decodeIfPresent(String.self, forKey: .resticPath)
    }
}

/// Values typed into the editor for `.stored` slots, used before (or instead of) reading the Keychain.
public struct StoredSecrets: Equatable {
    public var password: String?
    public var env: [String: String]
    public init(password: String? = nil, env: [String: String] = [:]) {
        self.password = password; self.env = env
    }
}

public struct OperationRecord: Codable, Identifiable, Equatable {
    public enum Kind: String, Codable { case backup, forget, check, restore, initialize }
    /// `failed`: restic erred after takeoff (or the plan is invalid). `couldntStart`: setup or a preflight check failed,
    /// restic never ran (DECISIONS 23); counts toward a halt like `failed`. `cancelled`: you stopped it.
    /// `skipped`: deliberately not started (prompt Skip). Neither of the last two counts toward a halt.
    public enum Status: String, Codable { case running, success, failed, couldntStart = "couldnt_start", cancelled, skipped }
    public var id = UUID()
    public var kind: Kind
    public var planID: String?
    public var repoID: String
    public var title: String
    public var start = Date()
    public var end: Date?
    public var status: Status = .running
    public var message: String = ""
    /// Process that owns this operation; lets readers detect a crashed run.
    public var pid: Int32?
    public init(kind: Kind, planID: String?, repoID: String, title: String) {
        self.kind = kind; self.planID = planID; self.repoID = repoID; self.title = title
    }
}
