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
    /// An existing generic-password Keychain item, read in-process by macrest-run (DECISIONS 24).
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

/// Where backups go: a restic repository, a first-class object that plans reference by `id` (DECISIONS 25).
/// It owns everything about reaching the destination: location, password, backend credentials and the
/// setup/teardown hooks (a pool that has to be mounted is a property of the destination, not of a plan).
public struct Repo: Codable, Equatable, Hashable {
    /// Generated once (a UUID, DECISIONS 37) and never edited: what plans, history and Keychain slots are keyed on.
    /// Empty only for an unsaved repository.
    public var id: String
    /// What it was filed under before it had an id (location key, old id): older Keychain slots are still found there.
    public var legacyKeys: [String] = []
    /// What the user calls it. Defaults to the location.
    public var name: String
    public var volumeID: String?
    public enum BrowseAhead: String, Codable { case level, tree }
    public var browseAhead: BrowseAhead?
    public var uri: String         // restic repository string: /path, sftp:..., s3:..., b2:..., rclone:...
    public var flags: [String]     // extra restic global flags, e.g. ["-o", "sftp.args=..."]
    public var password: SecretSource
    public var env: [String: SecretSource]
    /// Legacy fields retained for review only. Never execute these commands.
    public var setupCommand: String
    public var setupTimeout: Double
    public var teardownCommand: String
    public static let defaultSetupTimeout: Double = 120

    public init(id: String = "", name: String = "", uri: String = "", flags: [String] = [], password: SecretSource = .stored,
                env: [String: SecretSource] = [:], setupCommand: String = "", setupTimeout: Double = Repo.defaultSetupTimeout,
                teardownCommand: String = "") {
        self.id = id; self.name = name; self.uri = uri; self.flags = flags; self.password = password; self.env = env
        self.setupCommand = setupCommand; self.setupTimeout = setupTimeout; self.teardownCommand = teardownCommand
    }

    enum CodingKeys: String, CodingKey { case id, legacyKeys, name, uri, volumeID, browseAhead, flags, password, env, setupCommand, setupTimeout, teardownCommand }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        legacyKeys = try c.decodeIfPresent([String].self, forKey: .legacyKeys) ?? []
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        volumeID = try c.decodeIfPresent(String.self, forKey: .volumeID)
        browseAhead = try c.decodeIfPresent(BrowseAhead.self, forKey: .browseAhead)
        uri = try c.decodeIfPresent(String.self, forKey: .uri) ?? ""
        flags = try c.decodeIfPresent([String].self, forKey: .flags) ?? []
        password = try c.decodeIfPresent(SecretSource.self, forKey: .password) ?? .stored
        env = try c.decodeIfPresent([String: SecretSource].self, forKey: .env) ?? [:]
        setupCommand = try c.decodeIfPresent(String.self, forKey: .setupCommand) ?? ""
        setupTimeout = try c.decodeIfPresent(Double.self, forKey: .setupTimeout) ?? Repo.defaultSetupTimeout
        teardownCommand = try c.decodeIfPresent(String.self, forKey: .teardownCommand) ?? ""
    }

    /// The id plans use: the stored id, or (for one built in code or lifted from an old config) the location key.
    public var ref: String { id.isEmpty ? key : id }
    public var displayName: String { name.isEmpty ? uri : name }
    /// The key for history rows and Keychain slots: the generated id (the location's key only before conversion).
    public var ident: String { StableID.isValid(id) ? id : key }
    /// Where a typed value may be: its own slot, then where an earlier build put it.
    public var slotKeys: [String] { [ident] + legacyKeys.filter { $0 != ident } }
    /// macrest's own Keychain slots for this repository: values typed into macrest (`.stored`), never picked items.
    public var storedSlots: Set<String> {
        var s = Set<String>()
        for k in slotKeys {
            if password == .stored { s.insert(k + "/password") }
            for (name, v) in env where v == .stored { s.insert(k + "/env/" + name) }
        }
        return s
    }
    public static let reviewMessage = "Review this destination before use. Macrest no longer runs setup or teardown scripts."
    public mutating func removeLegacyHooks() {
        setupCommand = ""; teardownCommand = ""; setupTimeout = Self.defaultSetupTimeout
    }
    public var hasHooks: Bool {
        !setupCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !teardownCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The location itself, hashed. Not an identity: it names the shared physical thing, so the locks around it (one
    /// writer, shared setup and teardown) hold even when two repositories here point at the same place.
    public var key: String {
        var u = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        while u.count > 1 && u.hasSuffix("/") { u.removeLast() }
        if let volumeID, let root = MountedVolumes.root(u) { u = volumeID + u.dropFirst(root.count) }
        let digest = SHA256.hash(data: Data(u.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

public struct Plan: Codable, Identifiable, Equatable, Hashable {
    /// Generated once (a UUID, DECISIONS 37) and never edited: everything about the plan is keyed on it.
    public var id: String
    /// What the user calls it. A label: it can change at any time and nothing is keyed on it.
    public var name: String
    /// The names earlier builds used as the key; snapshots tagged `plan:<name>` before ids still count as this plan's.
    public var legacyNames: [String] = []
    /// The repository this plan backs up to (`Repo.ref`). Persisted; `repo` is filled in from the config.
    public var repositoryID: String
    /// The referenced repository, linked by `Config` (not saved with the plan).
    public var repo: Repo
    public var volumeIDs: [String: String] = [:]
    public var backupFlags: [String] = []
    public var rotationID: String?
    public var scheduleStart: Date?
    public var selectedExclusions: [String]?
    public var adoptionTags: [String]?
    public var monitorsAge: Bool { schedule.isCalendar || expectedWithinHours != nil }
    public var paths: [String]
    public var excludes: [String]
    /// Files of exclude patterns, referenced by path (not copied) and passed as --exclude-file.
    public var excludeFiles: [String]
    /// A bundled exclude preset (`ExcludePreset`), by name, and the entries of it this plan turned off.
    public var excludePreset: String?
    public var presetDisabled: [String] = []
    public var schedule: Schedule
    public var retention: Retention
    /// Keep every snapshot for now, whatever the rules say ("Keep all and pause retention").
    public var retentionPaused = false
    /// Older configurations may predate pause events. Keep their opt-out until explicitly resumed.
    public internal(set) var legacyPaused = false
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

    public init(id: String = "", name: String? = nil, repo: Repo = Repo(), paths: [String] = [], excludes: [String] = [], excludeFiles: [String] = [],
                schedule: Schedule = Schedule(kind: .daily), retention: Retention = Retention(),
                extraTags: [String] = [],
                expectedWithinHours: Double? = nil, excludeCaches: Bool = true, oneFileSystem: Bool = false, askFirst: Bool = false) {
        self.id = id; self.name = name ?? id; self.repo = repo; self.repositoryID = repo.uri.isEmpty && repo.id.isEmpty ? "" : repo.ref
        self.paths = paths; self.excludes = excludes; self.excludeFiles = excludeFiles
        self.schedule = schedule; self.retention = retention
        self.extraTags = extraTags; self.expectedWithinHours = expectedWithinHours
        self.excludeCaches = excludeCaches; self.oneFileSystem = oneFileSystem; self.askFirst = askFirst
    }

    enum CodingKeys: String, CodingKey {
        case volumeIDs, backupFlags, rotationID, scheduleStart, selectedExclusions, adoptionTags
        case id, name, legacyNames, repositoryID, paths, excludes, excludeFiles, excludePreset, presetDisabled, schedule, retention, retentionPaused, enabled, extraTags, expectedWithinHours, excludeCaches, oneFileSystem, askFirst
    }
    /// Configs from before repositories were objects embedded the destination (and, briefly, hooks) in the plan.
    enum LegacyKeys: String, CodingKey { case repo, setupCommand, setupTimeout, teardownCommand }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        legacyNames = try c.decodeIfPresent([String].self, forKey: .legacyNames) ?? []
        volumeIDs = try c.decodeIfPresent([String: String].self, forKey: .volumeIDs) ?? [:]
        backupFlags = try c.decodeIfPresent([String].self, forKey: .backupFlags) ?? []
        rotationID = try c.decodeIfPresent(String.self, forKey: .rotationID)
        scheduleStart = try c.decodeIfPresent(Date.self, forKey: .scheduleStart)
        selectedExclusions = try c.decodeIfPresent([String].self, forKey: .selectedExclusions)
        adoptionTags = try c.decodeIfPresent([String].self, forKey: .adoptionTags)
        paths = try c.decodeIfPresent([String].self, forKey: .paths) ?? []
        excludes = try c.decodeIfPresent([String].self, forKey: .excludes) ?? []
        excludeFiles = try c.decodeIfPresent([String].self, forKey: .excludeFiles) ?? []
        excludePreset = try c.decodeIfPresent(String.self, forKey: .excludePreset)
        presetDisabled = try c.decodeIfPresent([String].self, forKey: .presetDisabled) ?? []
        schedule = try c.decodeIfPresent(Schedule.self, forKey: .schedule) ?? Schedule(kind: .daily)
        retention = try c.decodeIfPresent(Retention.self, forKey: .retention) ?? Retention()
        retentionPaused = try c.decodeIfPresent(Bool.self, forKey: .retentionPaused) ?? false
        legacyPaused = try c.decodeIfPresent(Bool.self, forKey: .enabled) == false
        extraTags = try c.decodeIfPresent([String].self, forKey: .extraTags) ?? []
        expectedWithinHours = try c.decodeIfPresent(Double.self, forKey: .expectedWithinHours)
        excludeCaches = try c.decodeIfPresent(Bool.self, forKey: .excludeCaches) ?? true
        oneFileSystem = try c.decodeIfPresent(Bool.self, forKey: .oneFileSystem) ?? false
        askFirst = try c.decodeIfPresent(Bool.self, forKey: .askFirst) ?? false
        if let rid = try c.decodeIfPresent(String.self, forKey: .repositoryID) {
            repositoryID = rid
            repo = Repo()
        } else {  // legacy: lift the embedded destination; Config adds it to its repositories
            let l = try d.container(keyedBy: LegacyKeys.self)
            var r = try l.decodeIfPresent(Repo.self, forKey: .repo) ?? Repo()
            r.setupCommand = try l.decodeIfPresent(String.self, forKey: .setupCommand) ?? r.setupCommand
            r.setupTimeout = try l.decodeIfPresent(Double.self, forKey: .setupTimeout) ?? r.setupTimeout
            r.teardownCommand = try l.decodeIfPresent(String.self, forKey: .teardownCommand) ?? r.teardownCommand
            repo = r
            repositoryID = r.uri.isEmpty ? "" : r.ref
        }
    }

    public func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
        if !legacyNames.isEmpty { try c.encode(legacyNames, forKey: .legacyNames) }
        try c.encode(repositoryID, forKey: .repositoryID)
        if !volumeIDs.isEmpty { try c.encode(volumeIDs, forKey: .volumeIDs) }
        if !backupFlags.isEmpty { try c.encode(backupFlags, forKey: .backupFlags) }
        try c.encodeIfPresent(rotationID, forKey: .rotationID)
        try c.encodeIfPresent(scheduleStart, forKey: .scheduleStart)
        try c.encodeIfPresent(selectedExclusions, forKey: .selectedExclusions)
        try c.encodeIfPresent(adoptionTags, forKey: .adoptionTags)
        try c.encode(paths, forKey: .paths); try c.encode(excludes, forKey: .excludes); try c.encode(excludeFiles, forKey: .excludeFiles)
        try c.encodeIfPresent(excludePreset, forKey: .excludePreset)
        if !presetDisabled.isEmpty { try c.encode(presetDisabled, forKey: .presetDisabled) }
        try c.encode(schedule, forKey: .schedule); try c.encode(retention, forKey: .retention)
        if retentionPaused { try c.encode(true, forKey: .retentionPaused) }
        if legacyPaused { try c.encode(false, forKey: .enabled) }
        try c.encode(extraTags, forKey: .extraTags)
        try c.encodeIfPresent(expectedWithinHours, forKey: .expectedWithinHours)
        try c.encode(excludeCaches, forKey: .excludeCaches); try c.encode(oneFileSystem, forKey: .oneFileSystem)
        try c.encode(askFirst, forKey: .askFirst)
    }

    /// Whether cleanup removes anything for this plan at all.
    public var prunes: Bool { !retention.isEmpty && !retentionPaused }
    public var retentionSummary: String { retentionPaused ? "Paused, keeping everything" : retention.summary }

    /// The tag snapshots are matched by: the id, whatever the plan is called.
    public var idTag: String { "plan-id:\(id)" }
    /// Tags from before ids, matched only on snapshots that carry no `plan-id:` tag.
    public var legacyTags: [String] { (StableID.isValid(id) ? [] : [id]).map { "plan:\($0)" } + legacyNames.map { "plan:\($0)" } }
    /// The readable label new snapshots also get (Backrest's convention). Never matched on. nil when another plan's
    /// pre-id snapshots are tagged that way, so its retention can't reach these. restic splits tags at commas.
    public func labelTag(others: [Plan] = []) -> String? {
        let t = "plan:" + name.replacingOccurrences(of: ",", with: " ")
        return others.contains { $0.id != id && $0.legacyTags.contains(t) } ? nil : t
    }

    /// Whether a snapshot with these tags is this plan's: its id; or every one of the extra tags (how backups made
    /// before macrest are adopted); or, on a snapshot from before ids, the plan's name back then.
    public func owns(tags: [String]) -> Bool {
        if tags.contains(idTag) { return true }
        guard !tags.contains(where: { $0.hasPrefix("plan-id:") }) else { return false }
        let adopt = adoptionTags ?? extraTags // preserve pre-migration matching of unowned snapshots
        return (!adopt.isEmpty && adopt.allSatisfy(tags.contains)) || legacyTags.contains(where: tags.contains)
    }
    public var freshnessHours: Double { expectedWithinHours ?? schedule.expectedWindowHours }
}

public struct Config: Codable, Equatable {
    public var repositories: [Repo] = []
    public var plans: [Plan] = [] { didSet { adoptPlanRepositories() } }
    /// Optional restic binary override (shared by the app and the headless runner).
    public var resticPath: String?
    /// Set when config.json exists but could not be read (it is left where it is). Never saved. Nothing runs, saves or
    /// deletes state (LaunchAgents, Keychain slots) on a config that failed to load.
    public var loadFailed = false
    /// Why it failed to load, for the alert.
    public var loadError: String?
    /// Repositories lifted from an old config whose plans disagreed on hooks (the first non-empty set was kept).
    public var legacyHookConflicts: [String] = []
    public init() {}

    enum CodingKeys: String, CodingKey { case repositories, plans, resticPath }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        repositories = try c.decodeIfPresent([Repo].self, forKey: .repositories) ?? []
        var decoded = try c.decodeIfPresent([Plan].self, forKey: .plans) ?? []
        // Old "restore-only" plans were a repository kept for browsing: keep the repository (lifted below), drop the plan.
        struct RestoreOnlyFlag: Decodable { let restoreOnly: Bool? }
        let flags = (try? c.decodeIfPresent([RestoreOnlyFlag].self, forKey: .plans)) ?? nil
        let restoreOnlyIDs = Set(zip(decoded, flags ?? []).filter { $0.1.restoreOnly == true }.map { $0.0.id })
        resticPath = try c.decodeIfPresent(String.self, forKey: .resticPath)
        // Old shape: each plan embedded its destination. Lift them, one repository per location.
        for p in decoded where !p.repositoryID.isEmpty && !repositories.contains(where: { $0.ref == p.repositoryID }) {
            repositories.append(p.repo)
        }
        for p in decoded where p.repo.hasHooks {
            guard let i = repositories.firstIndex(where: { $0.ref == p.repositoryID }) else { continue }
            if !repositories[i].hasHooks {
                repositories[i].setupCommand = p.repo.setupCommand; repositories[i].setupTimeout = p.repo.setupTimeout
                repositories[i].teardownCommand = p.repo.teardownCommand
            } else if repositories[i].setupCommand != p.repo.setupCommand || repositories[i].teardownCommand != p.repo.teardownCommand {
                legacyHookConflicts.append(repositories[i].displayName)
            }
        }
        for p in decoded where restoreOnlyIDs.contains(p.id) && !p.repo.uri.isEmpty && repository(p.repositoryID) == nil {
            repositories.append(p.repo)
        }
        decoded.removeAll { restoreOnlyIDs.contains($0.id) }
        plans = decoded
        link()
    }

    public func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        try c.encode(repositories, forKey: .repositories)
        try c.encode(plans, forKey: .plans)
        try c.encodeIfPresent(resticPath, forKey: .resticPath)
    }

    public func repository(_ ref: String) -> Repo? { repositories.first { $0.ref == ref } }

    /// Adds or replaces a repository and refreshes every plan's copy of it.
    public mutating func upsert(_ r: Repo) {
        if let i = repositories.firstIndex(where: { $0.ref == r.ref }) { repositories[i] = r } else { repositories.append(r) }
        link()
    }

    /// Plans that use a repository (deleting it is refused while any do).
    public func plans(using ref: String) -> [Plan] { plans.filter { $0.repositoryID == ref } }

    public enum DeleteRefusal: Error, Equatable { case inUse(plans: [String]) }

    /// Removes a plan. Its repository and its history stay (the log is append-only).
    @discardableResult
    public mutating func deletePlan(_ id: String) -> Plan? {
        guard let i = plans.firstIndex(where: { $0.id == id }) else { return nil }
        return plans.remove(at: i)
    }

    /// Removes a repository from macrest. Refused while plans use it, unless `cascade` (then those plans go too).
    /// Returns the removed plans and the Keychain slots to delete: only values typed into macrest for it, never items
    /// the user picked from their Keychain, and never a slot another repository at the same location still uses.
    /// Nothing in the repository itself is touched.
    public mutating func deleteRepository(_ ref: String, cascade: Bool) throws -> (plans: [String], slots: [String]) {
        guard let repo = repository(ref) else { return ([], []) }
        let users = plans(using: ref).map(\.id)
        if !users.isEmpty && !cascade { throw DeleteRefusal.inUse(plans: plans(using: ref).map(\.name)) }
        plans.removeAll { $0.repositoryID == ref }
        repositories.removeAll { $0.ref == ref }
        let stillUsed = repositories.reduce(into: Set<String>()) { $0.formUnion($1.storedSlots) }
        return (users, repo.storedSlots.subtracting(stillUsed).sorted())
    }

    /// Fills each plan's `repo` from `repositories`.
    public mutating func link() {
        for i in plans.indices { if let r = repository(plans[i].repositoryID), plans[i].repo != r { plans[i].repo = r } }
    }

    /// A plan built in code (`Plan(repo:)`) brings its repository along: register it if it is new.
    private mutating func adoptPlanRepositories() {
        for p in plans where !p.repositoryID.isEmpty && repository(p.repositoryID) == nil && !p.repo.uri.isEmpty {
            repositories.append(p.repo)
        }
        link()  // assigns only where a plan's copy differs, so this settles after one pass
    }
}

/// Values typed into the editor for `.stored` slots, used before (or instead of) reading the Keychain.
public struct StoredSecrets: Equatable, Hashable, Codable {
    public var password: String?
    public var env: [String: String]
    public init(password: String? = nil, env: [String: String] = [:]) {
        self.password = password; self.env = env
    }
}

enum BackupNotice: String, CaseIterable, Codable {
    case cleanupCancelled, historyUnavailable, finishingInterrupted, partialInterrupted, finishNotRecorded

    var text: String {
        switch self {
        case .cleanupCancelled: return CopyText.get("notice.cleanupCancelled", "Cleanup cancelled")
        case .historyUnavailable: return CopyText.get("notice.historyUnavailable", "History unavailable · cleanup skipped")
        case .finishingInterrupted: return CopyText.get("notice.finishingInterrupted", "Finishing interrupted")
        case .partialInterrupted: return CopyText.get("notice.partialInterrupted", "Partial backup · finishing interrupted")
        case .finishNotRecorded: return CopyText.get("notice.finishNotRecorded", "Could not record completion in history")
        }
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
    public var summary: String?
    public var warnings: [String]?
    public var cleanupWarning: Bool?
    public var partial: Bool?
    // Positional codes let readers translate known warnings while preserving arbitrary diagnostics.
    var warningCodes: [String]?
    var interruptedPhase: String?
    mutating func interrupted(phase: String) {
        interruptedPhase = phase
        status = .failed
        let label = BackupPhase(rawValue: phase)?.label ?? phase.lowercased()
        message = phase.isEmpty ? CopyText.get("run.interrupted", "Interrupted · runner exited without finishing")
            : CopyText.get("run.interruptedPhase", "Interrupted · runner exited without finishing (last phase: %@)", label)
    }
    mutating func savedWithWarning(_ summary: String, _ warning: BackupNotice) {
        self.summary = summary
        status = .success
        warningCodes = (warningCodes ?? Array(repeating: "", count: warnings?.count ?? 0)) + [warning.rawValue]
        warnings = (warnings ?? []) + [warning.text]
        cleanupWarning = false
        message = RunMessage.compose(summary, warnings: warnings ?? [])
    }
    public var accessIssue: AccessIssue?
    public var parts: (summary: String, warnings: [String]) {
        if let summary { return (summary, warnings ?? []) }
        return RunMessage.split(message) // pre-structured history
    }
    public var message: String = ""
    /// Process that owns this operation; lets readers detect a crashed run.
    public var pid: Int32?
    public var intentID: Int64?
    /// The restic that ran it: "0.20.0 (/opt/homebrew/bin/restic)", from the attempt's start event.
    public var restic: String?
    public init(kind: Kind, planID: String?, repoID: String, title: String) {
        self.kind = kind; self.planID = planID; self.repoID = repoID; self.title = title
    }
}

/// A repository location as structured fields per backend, for the repository editor. `uri` is what restic gets.
public struct RepoLocation: Equatable {
    public enum Backend: String, CaseIterable, Identifiable {
        case local = "Local or volume", sftp = "SFTP", rest = "REST server", s3 = "S3", b2 = "Backblaze B2"
        case rclone = "rclone", other = "Other"
        public var id: String { rawValue }

        public struct Credential: Equatable { public let label: String; public let key: String; public let required: Bool }
        /// What restic needs for this kind, as environment variables. Shown in the repository's main form.
        public var credentials: [Credential] {
            switch self {
            case .b2: return [.init(label: "Account ID", key: "B2_ACCOUNT_ID", required: true),
                              .init(label: "Account Key", key: "B2_ACCOUNT_KEY", required: true)]
            case .s3: return [.init(label: "Access Key ID", key: "AWS_ACCESS_KEY_ID", required: true),
                              .init(label: "Secret Access Key", key: "AWS_SECRET_ACCESS_KEY", required: true),
                              .init(label: "Region", key: "AWS_DEFAULT_REGION", required: false)]
            case .rest: return [.init(label: "Username", key: "RESTIC_REST_USERNAME", required: false),
                                .init(label: "Password", key: "RESTIC_REST_PASSWORD", required: false)]
            case .local, .sftp, .rclone, .other: return []
            }
        }
    }
    public var backend: Backend = .local
    public var path = ""       // local path; or the path within the host / bucket / remote
    public var host = ""       // sftp host, s3 endpoint
    public var user = ""       // sftp user
    public var bucket = ""     // s3 / b2 bucket; rclone remote
    public var url = ""        // rest URL; other: the whole string
    public init() {}

    public init(uri: String) {
        func split(_ s: Substring, _ sep: Character) -> (String, String) {
            guard let i = s.firstIndex(of: sep) else { return (String(s), "") }
            return (String(s[..<i]), String(s[s.index(after: i)...]))
        }
        if uri.isEmpty || uri.hasPrefix("/") || uri.hasPrefix("~") { backend = .local; path = uri }
        else if uri.hasPrefix("sftp:") && !uri.hasPrefix("sftp://") {
            backend = .sftp
            let (who, p) = split(uri.dropFirst(5), ":")
            if who.contains("@") { let (u, h) = split(Substring(who), "@"); user = u; host = h } else { host = who }
            path = p
        } else if uri.hasPrefix("rest:") { backend = .rest; url = String(uri.dropFirst(5)) }
        else if uri.hasPrefix("s3:") {
            backend = .s3
            let r = Substring(uri.dropFirst(3))
            // Keep an explicit scheme (http:// for a local MinIO) as part of the endpoint.
            var scheme = "", body = r
            if let s = r.range(of: "://") { scheme = String(r[..<s.upperBound]); body = r[s.upperBound...] }
            let (h, rest) = split(body, "/"); host = scheme + h
            let (b, p) = split(Substring(rest), "/"); bucket = b; path = p
        } else if uri.hasPrefix("b2:") { backend = .b2; let (b, p) = split(uri.dropFirst(3), ":"); bucket = b; path = p }
        else if uri.hasPrefix("rclone:") { backend = .rclone; let (b, p) = split(uri.dropFirst(7), ":"); bucket = b; path = p }
        else { backend = .other; url = uri }
    }

    public var uri: String {
        switch backend {
        case .local: return path
        case .sftp: return "sftp:" + (user.isEmpty ? "" : user + "@") + host + ":" + path
        case .rest: return url.isEmpty ? "" : "rest:" + url
        case .s3: return "s3:" + (host.isEmpty ? "s3.amazonaws.com" : host) + "/" + bucket + (path.isEmpty ? "" : "/" + path)
        case .b2: return "b2:" + bucket + ":" + path
        case .rclone: return "rclone:" + bucket + ":" + path
        case .other: return url
        }
    }
}
