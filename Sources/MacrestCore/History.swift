import Foundation
import SQLite3

/// The execution log (DECISIONS 13, 15, 16, 17): two append-only tables in one SQLite database (WAL).
///
/// - `intents`: what was wanted ("a backup of plan P was due at T", or asked for by hand).
/// - `events`: what happened: attempts starting and finishing (with their log), observations of the repository,
///   run stats, FSEvents marks, cleanup pending/failed/done. Each row: increasing id, time, plan, repository, type,
///   JSON payload.
/// - Rows are never changed or removed: BEFORE UPDATE and BEFORE DELETE triggers abort. Runs, health, halts, cleanup
///   state, overdue and estimates are all computed from these rows.
/// - Only macrest-run writes. The app opens the database read-only and hands what it records (a restore it ran, a
///   snapshot listing it saw) to macrest-run (`macrest-run record`).
/// - The old upserted `runs` table (and this cycle's side tables) are converted to events once, then kept renamed as
///   `*_legacy`, read-only.
/// - After each write a distributed notification tells other processes to reload; nothing polls the file.
public enum History {
    public static let notification = Identity.bundleID + ".history-changed"

    /// The app sets this: it opens the database read-only and forwards writes (to macrest-run).
    public static var readOnly = false
    public static var forwarder: (([Event]) -> Void)?
    /// False after a read that couldn't open the log (no database yet, or not converted): "unknown", never "no runs".
    public private(set) static var available = true

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// One fact. `payload` is JSON.
    public struct Event: Codable, Equatable {
        public var id: Int64 = 0
        public let at: Date
        public let planID: String?
        public let repoKey: String
        public let type: String
        public let payload: String
        public init(at: Date, planID: String?, repoKey: String, type: String, payload: String) {
            self.at = at; self.planID = planID; self.repoKey = repoKey; self.type = type; self.payload = payload
        }
        /// Event types the app may hand to macrest-run to record.
        public static let appTypes: Set<String> = ["attempt_started", "attempt_finished", "observation", "scheduler", "prompt_answer", "renamed", "retention_decision"]
        /// Attempts the app runs itself. Backups and forgets are macrest-run's alone, so nobody can record one as done.
        static let appAttemptKinds: Set<String> = ["restore", "check", "initialize"]

        /// What `macrest-run record` keeps of what it was handed. Anything on this machine can call it, so it is checked
        /// like input: known types only, attempts only of the kinds the app runs, and a retention answer only for the
        /// preview that is waiting on that plan now (no answering a stale or made-up preview).
        public static func fromApp(_ events: [Event], held: [String: RetentionPreview] = RetentionGuard.held()) -> [Event] {
            var waiting = held
            return events.filter { e in
                guard appTypes.contains(e.type) else { return false }
                let d = History.dict(e.payload)
                switch e.type {
                case "attempt_started", "attempt_finished":
                    return appAttemptKinds.contains(d["kind"] as? String ?? "backup")
                case "retention_decision":
                    guard let plan = e.planID, let preview = waiting[plan],
                          (d["preview"] as? NSNumber)?.int64Value == preview.id,
                          RetentionGuard.Decision(rawValue: d["decision"] as? String ?? "") != nil else { return false }
                    waiting[plan] = nil
                    return true
                default:
                    return true
                }
            }
        }
    }

    private static let schema = """
    CREATE TABLE IF NOT EXISTS intents (
        id        INTEGER PRIMARY KEY AUTOINCREMENT,
        at        REAL NOT NULL,
        plan_id   TEXT NOT NULL,
        repo_key  TEXT NOT NULL DEFAULT '',
        type      TEXT NOT NULL,
        payload   TEXT NOT NULL DEFAULT '{}'
    );
    CREATE TABLE IF NOT EXISTS events (
        id        INTEGER PRIMARY KEY AUTOINCREMENT,
        at        REAL NOT NULL,
        plan_id   TEXT,
        repo_key  TEXT NOT NULL DEFAULT '',
        type      TEXT NOT NULL,
        payload   TEXT NOT NULL DEFAULT '{}'
    );
    CREATE INDEX IF NOT EXISTS events_type_plan ON events (type, plan_id, id);
    CREATE INDEX IF NOT EXISTS intents_plan ON intents (plan_id, id);
    CREATE UNIQUE INDEX IF NOT EXISTS intents_slot ON intents (plan_id, json_extract(payload, '$.slot')) WHERE type IN ('scheduled', 'skipped');
    CREATE TRIGGER IF NOT EXISTS events_append_only_u BEFORE UPDATE ON events BEGIN SELECT RAISE(ABORT, 'events are append-only'); END;
    CREATE TRIGGER IF NOT EXISTS events_append_only_d BEFORE DELETE ON events BEGIN SELECT RAISE(ABORT, 'events are append-only'); END;
    CREATE TRIGGER IF NOT EXISTS intents_append_only_u BEFORE UPDATE ON intents BEGIN SELECT RAISE(ABORT, 'intents are append-only'); END;
    CREATE TRIGGER IF NOT EXISTS intents_append_only_d BEFORE DELETE ON intents BEGIN SELECT RAISE(ABORT, 'intents are append-only'); END;
    """

    private static func open(write: Bool) -> OpaquePointer? {
        var db: OpaquePointer?
        let path = AppPaths.history.path
        let flags = write ? (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) : SQLITE_OPEN_READONLY
        guard sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 5000)
        if write {
            sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;", nil, nil, nil)
            // Keep -wal/-shm after the last writer closes, so the app's read-only connection can always open.
            var persist: Int32 = 1
            sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persist)
            sqlite3_exec(db, schema, nil, nil, nil)
            convertLegacy(db)
            chmod(path, 0o600)
        }
        return db
    }
    /// For reading: read-only in the app, read-write (creating the schema) in macrest-run.
    private static func openForRead() -> OpaquePointer? { open(write: false) ?? (readOnly ? nil : open(write: true)) }

    private static func bind(_ st: OpaquePointer?, _ i: Int32, _ s: String?) {
        if let s = s { sqlite3_bind_text(st, i, s, -1, transient) } else { sqlite3_bind_null(st, i) }
    }
    private static func text(_ st: OpaquePointer?, _ i: Int32) -> String? {
        sqlite3_column_text(st, i).map { String(cString: $0) }
    }
    static func json(_ d: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
    static func dict(_ s: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
    }

    /// Creates the database and schema if needed (macrest-run only).
    public static func ensureExists() { if !readOnly { sqlite3_close(open(write: true)) } }

    // MARK: identity (DECISIONS 37)

    /// Rows are never rewritten, so what an earlier build filed under a plan's name (or a repository's location) is
    /// read as the id that replaced it, from the `identity` events.
    private struct Aliases {
        private var ids: [IdentityAlias.Kind: [String: String]] = [:]
        init(_ db: OpaquePointer?) {
            for a in History.aliases(db) where ids[a.kind]?[a.was] == nil { ids[a.kind, default: [:]][a.was] = a.id }
        }
        func current(_ k: IdentityAlias.Kind, _ key: String) -> String { ids[k]?[key] ?? key }
        /// The id and everything it was filed under.
        func keys(_ k: IdentityAlias.Kind, _ key: String) -> [String] {
            let id = current(k, key)
            return [id] + (ids[k] ?? [:]).filter { $0.value == id }.map(\.key).sorted()
        }
        func read(_ e: Event) -> Event {
            guard e.type != "identity" else { return e }
            return Event(at: e.at, planID: e.planID.map { current(.plan, $0) }, repoKey: current(.repository, e.repoKey),
                         type: e.type, payload: e.payload)
        }
    }
    private static func aliases(_ db: OpaquePointer?) -> [IdentityAlias] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT payload FROM events WHERE type = 'identity' ORDER BY id", -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        var out: [IdentityAlias] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let d = dict(text(st, 0) ?? "{}")
            if let k = (d["kind"] as? String).flatMap(IdentityAlias.Kind.init(rawValue:)), let was = d["was"] as? String, let id = d["id"] as? String {
                out.append(IdentityAlias(kind: k, was: was, id: id))
            }
        }
        return out
    }
    public static func identityAliases() -> [IdentityAlias] {
        guard let db = openForRead() else { return [] }
        defer { sqlite3_close(db) }
        return aliases(db)
    }
    static func append(aliases: [IdentityAlias]) {
        append(events: aliases.map { a in
            Event(at: Date(), planID: nil, repoKey: "", type: "identity", payload: json(["kind": a.kind.rawValue, "was": a.was, "id": a.id]))
        })
    }
    /// A name changed: for reading history, nothing depends on it.
    public static func recordRename(_ kind: IdentityAlias.Kind, id: String, from: String, to: String) {
        append(events: [Event(at: Date(), planID: kind == .plan ? id : nil, repoKey: kind == .repository ? id : "", type: "renamed",
                              payload: json(["kind": kind.rawValue, "from": from, "to": to]))])
    }

    private static func marks(_ v: [String], from: Int) -> String { v.indices.map { "?\($0 + from)" }.joined(separator: ", ") }
    private static func bind(_ st: OpaquePointer?, _ v: [String], from: Int) {
        for (i, s) in v.enumerated() { bind(st, Int32(i + from), s) }
    }

    // MARK: writing (append only)

    /// Appends events. In the app (read-only) they are handed to the forwarder instead.
    @discardableResult
    public static func append(events: [Event]) -> Bool {
        guard !events.isEmpty else { return true }
        if readOnly { forwarder?(events); return false }
        guard let db = open(write: true) else { available = false; return false }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK,
              insert(db, events), sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            available = false
            return false
        }
        notifyReaders()
        return true
    }

    static func notifyReaders() {
        DistributedNotificationCenter.default().postNotificationName(.init(notification), object: nil, userInfo: nil, deliverImmediately: true)
    }

    private static func insert(_ db: OpaquePointer?, _ events: [Event]) -> Bool {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO events (at, plan_id, repo_key, type, payload) VALUES (?1, ?2, ?3, ?4, ?5)", -1, &st, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(st) }
        let scrubber = Scrubber.current
        for e in events {
            sqlite3_reset(st)
            sqlite3_bind_double(st, 1, e.at.timeIntervalSince1970)
            bind(st, 2, e.planID); bind(st, 3, e.repoKey); bind(st, 4, e.type); bind(st, 5, scrubber.scrubJSON(e.payload))
            guard sqlite3_step(st) == SQLITE_DONE else { return false }
        }
        return true
    }

    /// Inserts an intent; nil when it already existed (one per plan and slot) or couldn't be written.
    private static func insertIntent(planID: String, repoKey: String, type: String, payload: [String: Any], at: Date) -> Int64? {
        guard !readOnly, let db = open(write: true) else { return nil }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO intents (at, plan_id, repo_key, type, payload) VALUES (?1, ?2, ?3, ?4, ?5)", -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_double(st, 1, at.timeIntervalSince1970)
        bind(st, 2, planID); bind(st, 3, repoKey); bind(st, 4, type); bind(st, 5, json(payload))
        guard sqlite3_step(st) == SQLITE_DONE, sqlite3_changes(db) == 1 else { return nil }
        notifyReaders()
        return sqlite3_last_insert_rowid(db)
    }

    /// "A backup of this plan was wanted now", asked for by hand (Back Up Now, `macrest-run run <plan>`).
    @discardableResult
    public static func intent(planID: String, repoKey: String, manual: Bool, at: Date = Date()) -> Int64? {
        insertIntent(planID: planID, repoKey: repoKey, type: manual ? "manual" : "scheduled",
                     payload: manual ? [:] : ["slot": at.timeIntervalSince1970], at: at)
    }

    /// Claims a scheduled slot. Only one caller ever gets the id for a plan and slot, so overlapping ticks can't
    /// start the same backup twice.
    public static func claimSlot(planID: String, repoKey: String, slot: Date, due: Date? = nil, now: Date = Date()) -> Int64? {
        insertIntent(planID: planID, repoKey: repoKey, type: "scheduled",
                     payload: ["slot": slot.timeIntervalSince1970, "due": (due ?? slot).timeIntervalSince1970], at: now)
    }

    /// Serialize overlapping ticks and throttle a missing worker or a quiet halt probe.
    static func claimRetry(_ plan: Plan, intent: Int64, now: Date) -> Bool {
        guard !readOnly, let db = open(write: true) else { return false }
        defer { sqlite3_close(db) }
        let sql = """
        INSERT INTO events (at, plan_id, repo_key, type, payload)
        SELECT ?1, ?2, ?3, 'retry_requested', json_object('intent', ?4)
        WHERE NOT EXISTS (SELECT 1 FROM events WHERE type = 'retry_requested' AND plan_id = ?2
                          AND at > ?5 AND json_extract(payload, '$.intent') = ?4)
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_double(st, 1, now.timeIntervalSince1970)
        bind(st, 2, plan.id); bind(st, 3, plan.repo.ident)
        sqlite3_bind_int64(st, 4, intent)
        sqlite3_bind_double(st, 5, now.timeIntervalSince1970 - Scheduler.retryInterval)
        guard sqlite3_step(st) == SQLITE_DONE, sqlite3_changes(db) == 1 else { return false }
        notifyReaders()
        return true
    }

    /// Slots that came and went without a run (the Mac was asleep or off): one intent for the lot, keyed by the latest.
    public static func skipSlots(planID: String, repoKey: String, _ slots: [Date], reason: String, now: Date = Date()) {
        guard let first = slots.first, let last = slots.last else { return }
        _ = insertIntent(planID: planID, repoKey: repoKey, type: "skipped",
                         payload: ["slot": last.timeIntervalSince1970, "first": first.timeIntervalSince1970,
                                   "count": slots.count, "reason": reason], at: now)
    }

    /// The latest slot already decided for a plan (run or skipped).
    public static func lastCoveredSlot(planID: String) -> Date? {
        guard let db = openForRead() else { return nil }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        let ids = Aliases(db).keys(.plan, planID)
        let sql = "SELECT MAX(json_extract(payload, '$.slot')) FROM intents WHERE plan_id IN (\(marks(ids, from: 1))) AND type IN ('scheduled', 'skipped')"
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        bind(st, ids, from: 1)
        guard sqlite3_step(st) == SQLITE_ROW, sqlite3_column_type(st, 0) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(st, 0))
    }

    public struct Intent: Equatable {
        public let id: Int64
        public let at: Date
        public let planID: String
        public let repoKey: String
        public let type: String
        public let payload: String
        public var due: Date? { (History.dict(payload)["due"] as? Double).map(Date.init(timeIntervalSince1970:)) ?? slot }
        public var slot: Date? { (History.dict(payload)["slot"] as? Double).map(Date.init(timeIntervalSince1970:)) }
    }
    public static func intents(planID: String? = nil) -> [Intent] {
        guard let db = openForRead() else { return [] }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        let aliases = Aliases(db), ids = planID.map { aliases.keys(.plan, $0) } ?? []
        let sql = "SELECT id, at, plan_id, type, payload, repo_key FROM intents" + (planID == nil ? "" : " WHERE plan_id IN (\(marks(ids, from: 1)))") + " ORDER BY id"
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        bind(st, ids, from: 1)
        var out: [Intent] = []
        while sqlite3_step(st) == SQLITE_ROW {
            out.append(Intent(id: sqlite3_column_int64(st, 0), at: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)),
                              planID: aliases.current(.plan, text(st, 2) ?? ""), repoKey: aliases.current(.repository, text(st, 5) ?? ""),
                              type: text(st, 3) ?? "", payload: text(st, 4) ?? "{}"))
        }
        return out
    }

    /// Records an operation: a start event while it runs, a finish event (with its log) when it ends. Nothing is
    /// ever overwritten; the run as shown is computed from the two.
    @discardableResult
    public static func append(_ r: OperationRecord, log: String? = nil, intent: Int64? = nil, scheduleCursor: Int64? = nil) -> Bool {
        if r.status == .running {
            var p: [String: Any] = ["id": r.id.uuidString, "kind": r.kind.rawValue, "title": r.title,
                                    "start": r.start.timeIntervalSince1970]
            if let i = intent ?? r.intentID { p["intent"] = i }
            if let r = r.restic { p["restic"] = r }
            if let pid = r.pid { p["pid"] = Int(pid) }
            p["app_version"] = BuildInfo.version; p["commit"] = BuildInfo.commit
            let start = Event(at: r.start, planID: r.planID, repoKey: r.repoID, type: "attempt_started", payload: json(p))
            if let scheduleCursor { return startScheduled(start, after: scheduleCursor) }
            return append(events: [start])
        } else {
            var p: [String: Any] = ["id": r.id.uuidString, "kind": r.kind.rawValue, "title": r.title,
                                    "start": r.start.timeIntervalSince1970, "status": r.status.rawValue, "message": r.message]
            if let summary = r.summary { p["summary"] = summary }
            if let partial = r.partial { p["partial"] = partial }
            if let warnings = r.warnings { p["warnings"] = warnings }
            if let codes = r.warningCodes { p["warningCodes"] = codes }
            if let phase = r.interruptedPhase { p["interruptedPhase"] = phase }
            if let cleanup = r.cleanupWarning { p["cleanupWarning"] = cleanup }
            if let issue = r.accessIssue { p["access"] = issue.rawValue }
            if let i = r.intentID { p["intent"] = i }
            if let e = r.end { p["end"] = e.timeIntervalSince1970 }
            if let l = log { p["log"] = l }
            p["app_version"] = BuildInfo.version; p["commit"] = BuildInfo.commit
            return append(events: [Event(at: r.end ?? Date(), planID: r.planID, repoKey: r.repoID, type: "attempt_finished", payload: json(p))])
        }
    }

    static func saved(_ r: OperationRecord, snapshot: String, partial: Bool) -> Bool {
        let now = Date()
        var batch = [Event(at: now, planID: r.planID, repoKey: r.repoID, type: "snapshot_saved",
                           payload: json(["id": r.id.uuidString, "snapshot": snapshot, "summary": r.summary ?? "", "partial": partial]))]
        if partial {
            batch.append(Event(at: now, planID: r.planID, repoKey: r.repoID, type: "cleanup", payload: json(["kind": "incomplete"])))
        }
        return append(events: batch)
    }

    public static func observe(_ o: SnapshotObservation) {
        append(events: [observationEvent(o)])
    }

    private static func observationEvent(_ o: SnapshotObservation) -> Event {
        var p: [String: Any] = ["count": o.count]
        if let n = o.newest { p["newest"] = n.timeIntervalSince1970 }
        return Event(at: o.at, planID: o.planID, repoKey: o.repoKey, type: "observation", payload: json(p))
    }

    /// One listing produces a single batch, with a common check time for all shared plans.
    public static func observeListing(_ snapshots: [Snapshot], repo: Repo, plans: [Plan], hosts: [String], at: Date = Date()) {
        var facts = plans.filter { $0.repo.ident == repo.ident }.map {
            FreshnessCheck.observation($0, snapshots: snapshots, hosts: hosts, at: at)
        }
        facts.append(SnapshotObservation(planID: Status.repoObservationKey(repo), repoKey: repo.ident,
                                         at: at, count: snapshots.count, newest: snapshots.map(\.time).max()))
        append(events: facts.map(observationEvent))
    }

    /// A failed listing is not an observation of zero snapshots. Do not persist command output.
    public static func listingFailed(_ repo: Repo, plans: [Plan], at: Date = Date()) {
        let keys = plans.filter { $0.repo.ident == repo.ident }.map(\.id) + [Status.repoObservationKey(repo)]
        append(events: keys.map { Event(at: at, planID: $0, repoKey: repo.ident, type: "observation",
                                        payload: json(["unavailable": true])) })
    }

    public static func recordStats(_ r: RunStats) {
        append(events: [Event(at: r.at, planID: r.planID, repoKey: "", type: "run_stats", payload: json(
            ["total_files": r.totalFiles, "total_bytes": r.totalBytes, "data_added": r.dataAdded, "duration": r.duration]))])
    }


    /// Part of a running attempt's log, appended as it happens.
    public static func logChunk(attempt: UUID, planID: String, seq: Int, phase: String?, text: String) {
        var p: [String: Any] = ["attempt": attempt.uuidString, "seq": seq, "text": text]
        if let ph = phase { p["phase"] = ph }
        append(events: [Event(at: Date(), planID: planID, repoKey: "", type: "log_chunk", payload: json(p))])
    }

    public static func cleanup(_ e: CleanupEvent) {
        append(events: [Event(at: e.at, planID: e.planID, repoKey: e.repoKey, type: "cleanup", payload: json(["kind": e.kind.rawValue, "reason": e.reason]))])
    }

    // MARK: reading (everything computed from the rows)

    public static func events(type: String, planID: String? = nil, repoKey: String? = nil, withoutLog: Bool = false,
                              withoutText: Bool = false, attempt: UUID? = nil) -> [Event] {
        guard let db = openForRead() else { available = false; return [] }
        defer { sqlite3_close(db) }
        let col = withoutLog ? "json_remove(payload, '$.log')" : withoutText ? "json_remove(payload, '$.text')" : "payload"
        var sql = "SELECT id, at, plan_id, repo_key, type, \(col) FROM events WHERE type = ?1"
        let aliases = Aliases(db)
        let plans = planID.map { aliases.keys(.plan, $0) } ?? [], repos = repoKey.map { aliases.keys(.repository, $0) } ?? []
        if attempt != nil {
            sql += type == "log_chunk" ? " AND json_extract(payload,'$.attempt') = ?2" : " AND json_extract(payload,'$.id') = ?2"
        }
        if planID != nil { sql += " AND plan_id IN (\(marks(plans, from: 2)))" }
        if repoKey != nil { sql += " AND repo_key IN (\(marks(repos, from: 2 + plans.count)))" }
        sql += " ORDER BY id"
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { available = false; return [] }
        available = true
        defer { sqlite3_finalize(st) }
        bind(st, 1, type)
        if let attempt { bind(st, 2, attempt.uuidString) }
        bind(st, plans, from: 2)
        bind(st, repos, from: 2 + plans.count)
        var out: [Event] = []
        while sqlite3_step(st) == SQLITE_ROW {
            var e = aliases.read(Event(at: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)), planID: text(st, 2),
                                       repoKey: text(st, 3) ?? "", type: text(st, 4) ?? "", payload: text(st, 5) ?? "{}"))
            e.id = sqlite3_column_int64(st, 0)
            out.append(e)
        }
        return out
    }

    /// Every event after `id`, optionally from one time on, one plan or one type, oldest first (`macrest-run events`).
    public static func events(after id: Int64, since: Date? = nil, planID: String? = nil, type: String? = nil, limit: Int = 10_000, projection: Bool = false) -> [Event] {
        guard let db = openForRead() else { available = false; return [] }
        defer { sqlite3_close(db) }
        let payload = projection ? "json_remove(payload,'$.log','$.text')" : "payload"
        var sql = "SELECT id, at, plan_id, repo_key, type, \(payload) FROM events WHERE id > ?1 AND at >= ?2"
        if projection { sql += " AND type IN ('identity','plan_paused','plan_resumed','attempt_started','attempt_finished','snapshot_saved','log_chunk','observation','retry_requested','cleanup','retention_preview','retention_decision','retention_applied','privacy','prompt_asked','prompt_answer','availability','scheduler')" }
        let aliases = Aliases(db), plans = planID.map { aliases.keys(.plan, $0) } ?? []
        if type != nil { sql += " AND type = ?3" }
        if planID != nil { sql += " AND plan_id IN (\(marks(plans, from: 5)))" }
        sql += " ORDER BY id LIMIT ?4"
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { available = false; return [] }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, id)
        available = true
        sqlite3_bind_double(st, 2, since?.timeIntervalSince1970 ?? Date.distantPast.timeIntervalSince1970)
        if let t = type { bind(st, 3, t) }
        sqlite3_bind_int64(st, 4, Int64(limit))
        bind(st, plans, from: 5)
        var out: [Event] = []
        var result = sqlite3_step(st)
        while result == SQLITE_ROW {
            var e = aliases.read(Event(at: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)), planID: text(st, 2),
                                       repoKey: text(st, 3) ?? "", type: text(st, 4) ?? "", payload: text(st, 5) ?? "{}"))
            e.id = sqlite3_column_int64(st, 0)
            out.append(e)
            result = sqlite3_step(st)
        }
        // An incomplete page can omit the user's latest pause.
        guard result == SQLITE_DONE else { available = false; return [] }
        return out
    }

    /// One event as a line of the CLI's newline-delimited JSON (schema 1, docs/CLI.md).
    public static func cliLine(_ e: Event) -> String {
        var d: [String: Any] = ["schema": 1, "id": e.id, "at": ISO8601DateFormatter().string(from: e.at), "type": e.type,
                                "repository": e.repoKey, "payload": dict(e.payload)]
        if let p = e.planID { d["plan"] = p }
        return Scrubber().scrubJSON(json(d))
    }

    /// Slots whose pre-start question was asked.
    public static var privacyGrants: Privacy.Grants { projection().grants }

    public static func promptsAsked(planID: String) -> Set<Date> {
        projection().asked[planID] ?? []
    }
    public static func promptAnswers(planID: String) -> [Date: PreStartPrompt.Answer] {
        projection().answers[planID] ?? [:]
    }

    public static func intentCount(planID: String) -> Int {
        guard let db = openForRead() else { return 0 }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        let ids = Aliases(db).keys(.plan, planID)
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM intents WHERE plan_id IN (\(marks(ids, from: 1)))", -1, &st, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(st) }
        bind(st, ids, from: 1)
        return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
    }

    /// Runs, newest first, computed from start and finish events. A run with no finish whose process is gone is
    /// reported as interrupted.
    public static func load(limit: Int = 500) -> [OperationRecord] {
        projection().runs(limit: limit)
    }

    enum ScheduleControl: Equatable {
        case paused, resumed(Date)
    }

    /// The user can pause while a worker probes a halted destination. Commit the
    /// start only if the scheduling decision is still current, even after a quick resume.
    private static func startScheduled(_ start: Event, after cursor: Int64) -> Bool {
        guard !readOnly, let db = open(write: true) else { return false }
        defer { sqlite3_close(db) }
        let sql = """
        INSERT INTO events (at, plan_id, repo_key, type, payload)
        SELECT ?1, ?2, ?3, 'attempt_started', ?4
        WHERE NOT EXISTS (SELECT 1 FROM events WHERE plan_id = ?2 AND id > ?5
                          AND type IN ('plan_paused','plan_resumed'))
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_double(st, 1, start.at.timeIntervalSince1970)
        bind(st, 2, start.planID); bind(st, 3, start.repoKey)
        bind(st, 4, Scrubber.current.scrubJSON(start.payload))
        sqlite3_bind_int64(st, 5, cursor)
        guard sqlite3_step(st) == SQLITE_DONE, sqlite3_changes(db) == 1 else { return false }
        notifyReaders()
        return true
    }

    /// One conditional insert keeps overlapping commands idempotent. Only a real
    /// transition to resumed starts a new schedule generation.
    public static func setPaused(_ paused: Bool, for plan: Plan) -> Bool {
        guard !readOnly, let db = open(write: true) else { return false }
        defer { sqlite3_close(db) }
        let sql = """
        INSERT INTO events (at, plan_id, repo_key, type, payload)
        SELECT ?1, ?2, '', ?3, '{}'
        WHERE COALESCE((SELECT type FROM events WHERE plan_id = ?2
                        AND type IN ('plan_paused','plan_resumed') ORDER BY id DESC LIMIT 1), ?4) != ?3
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_double(st, 1, Date().timeIntervalSince1970)
        bind(st, 2, plan.id)
        bind(st, 3, paused ? "plan_paused" : "plan_resumed")
        bind(st, 4, plan.legacyPaused ? "plan_paused" : "plan_resumed")
        guard sqlite3_step(st) == SQLITE_DONE else { return false }
        if sqlite3_changes(db) > 0 { notifyReaders() }
        return true
    }

    /// Only active starts need liveness checks. Never cache log bodies or an inferred interruption.
    struct Projection {
        var path = AppPaths.history.path
        var file: UInt64 = 0
        var cursor: Int64 = 0
        var aliasVersion: Int64 = 0
        var completed = [UUID: OperationRecord]()
        var starts = [String: Event]()
        var saved = [String: Event]()
        var chunks = [String: Event]()
        var observations = [String: [String: SnapshotObservation]]()
        var reservations = [Int64: Date]()
        var grants = Privacy.Grants()
        var scheduler: Event?
        var scheduling = [String: ScheduleControl]()
        func paused(_ plan: Plan) -> Bool {
            scheduling[plan.id].map { $0 == .paused } ?? plan.legacyPaused
        }
        var availability = [String: [String: Event]]()
        var asked = [String: Set<Date>]()
        var answers = [String: [Date: PreStartPrompt.Answer]]()
        struct Review {
            let preview: RetentionPreview
            var decision: RetentionGuard.Decision?
            var waiting: RetentionPreview? { decision == nil ? preview : nil }
        }
        var reviews = [String: [String: Review]]()
        var applied = [String: [String: Int64]]()
        func cleanup(for plan: Plan) -> [CleanupEvent] { openCleanup[plan.id]?[plan.repo.ident] ?? [] }
        func holds(in config: Config) -> [String: RetentionPreview] {
            var result = [String: RetentionPreview]()
            for plan in config.plans { result[plan.id] = reviews[plan.id]?[plan.repo.ident]?.waiting }
            return result
        }

        func observations(in config: Config) -> [String: SnapshotObservation] {
            var result = [String: SnapshotObservation]()
            for plan in config.plans { result[plan.id] = observations[plan.repo.ident]?[plan.id] }
            for repo in config.repositories {
                let key = Status.repoObservationKey(repo)
                result[key] = observations[repo.ident]?[key]
            }
            return result
        }
        fileprivate var openCleanup = [String: [String: [CleanupEvent]]]()

        func pending(in config: Config) -> [CleanupState.Pending] {
            CleanupState.pending(config.plans.flatMap { openCleanup[$0.id]?[$0.repo.ident] ?? [] })
        }

        mutating func apply(_ events: [Event]) {
            for event in events {
                cursor = event.id
                let fields = dict(event.payload)
                switch event.type {
                case "scheduler": scheduler = event
                case "plan_paused", "plan_resumed":
                    guard let id = event.planID else { continue }
                    scheduling[id] = event.type == "plan_paused" ? .paused : .resumed(event.at)
                    asked[id] = nil
                    answers[id] = nil
                case "privacy": grants.apply(fields)
                case "availability":
                    if let id = event.planID { availability[id, default: [:]][event.repoKey] = event }
                case "prompt_asked", "prompt_answer":
                    guard let id = event.planID, let seconds = fields["slot"] as? Double else { continue }
                    let slot = Date(timeIntervalSince1970: seconds)
                    if event.type == "prompt_asked" { asked[id, default: []].insert(slot) }
                    else if let value = fields["answer"] as? String, let answer = PreStartPrompt.Answer(rawValue: value) {
                        answers[id, default: [:]][slot] = answer
                    }
                case "cleanup":
                    guard let id = event.planID, let kind = (fields["kind"] as? String).flatMap(CleanupEvent.Kind.init(rawValue:)) else { continue }
                    if kind == .done || kind == .incomplete { openCleanup[id]?[event.repoKey] = nil }
                    if kind != .done {
                        openCleanup[id, default: [:]][event.repoKey, default: []].append(
                            CleanupEvent(planID: id, repoKey: event.repoKey, at: event.at, kind: kind, reason: fields["reason"] as? String ?? ""))
                    }
                case "retention_preview":
                    guard let preview = History.preview(event) else { continue }
                    reviews[preview.planID, default: [:]][event.repoKey] = Review(preview: preview)
                case "retention_decision":
                    // Older answers have no repository key. The preview event ID is unique.
                    guard let id = event.planID, let preview = fields["preview"] as? NSNumber,
                          let decision = RetentionGuard.Decision(rawValue: fields["decision"] as? String ?? ""),
                          let repo = reviews[id]?.first(where: { $0.value.waiting?.id == preview.int64Value })?.key else { continue }
                    reviews[id]?[repo]?.decision = decision
                case "retention_applied":
                    guard let id = event.planID else { continue }
                    applied[id, default: [:]][event.repoKey] = event.id
                    reviews[id]?[event.repoKey] = nil
                case "retry_requested":
                    if let id = fields["intent"] as? NSNumber { reservations[id.int64Value] = event.at }
                case "observation": History.observe(event, fields, in: &observations[event.repoKey, default: [:]])
                case "snapshot_saved":
                    if let id = fields["id"] as? String, starts[id] != nil { saved[id] = event }
                case "log_chunk":
                    if let key = fields["attempt"] as? String, starts[key] != nil { chunks[key] = event }
                case "attempt_started":
                    if let key = fields["id"] as? String { starts[key] = event }
                case "attempt_finished":
                    guard let key = fields["id"] as? String else { continue }
                    let start = starts.removeValue(forKey: key)
                    chunks[key] = nil
                    let commit = saved.removeValue(forKey: key)
                    if var record = History.runs(starts: start.map { [$0] } ?? [], finishes: [event]).first {
                        if let commit { record.partial = dict(commit.payload)["partial"] as? Bool }
                        completed[record.id] = record
                    }
                default: break
                }
            }
        }

        func openAttempts() -> [OperationRecord] {
            History.runs(starts: Array(starts.values), finishes: [], chunks: Array(chunks.values), saved: saved, limit: .max)
        }

        func runs(limit: Int) -> [OperationRecord] {
            let live = openAttempts()
            return Array((Array(completed.values) + live).sorted { $0.start > $1.start }.prefix(limit))
        }
    }

    private static let cache = Locked(Projection())
    static func projection() -> Projection {
        cache.with { state in
            var info = stat()
            guard stat(AppPaths.history.path, &info) == 0 else {
                available = false
                return Projection()
            }
            let file = UInt64(info.st_ino)
            if state.file != file || state.path != AppPaths.history.path {
                ensureExists()
                state = Projection(file: file)
            }
            while true {
                let page = events(after: state.cursor, projection: true)
                if state.cursor > 0 && page.contains(where: { $0.type == "identity" && $0.id > state.aliasVersion }) {
                    state = Projection(file: file, aliasVersion: page.last?.id ?? 0)
                    continue
                }
                if !available { return Projection() }
                state.apply(page)
                if page.count < 10_000 { return state }
            }
        }
    }

    /// The pure fold behind `load` (also used to check that replaying gives the same state).
    public static func runs(starts: [Event], finishes: [Event], chunks: [Event] = [], saved: [String: Event] = [:], limit: Int = 500,
                            alive: (OperationRecord) -> Bool = History.isAlive) -> [OperationRecord] {
        var byID: [String: OperationRecord] = [:]
        func record(_ e: Event, _ p: [String: Any]) -> OperationRecord? {
            guard let id = p["id"] as? String, let uuid = UUID(uuidString: id),
                  let kind = (p["kind"] as? String).flatMap(OperationRecord.Kind.init(rawValue:)) else { return nil }
            var r = byID[id] ?? OperationRecord(kind: kind, planID: e.planID, repoID: e.repoKey, title: p["title"] as? String ?? "")
            r.id = uuid
            if let intent = p["intent"] as? NSNumber { r.intentID = intent.int64Value }
            if let s = p["start"] as? Double { r.start = Date(timeIntervalSince1970: s) }
            return r
        }
        for e in starts {
            let p = dict(e.payload)
            guard var r = record(e, p), let id = p["id"] as? String else { continue }
            if let pid = p["pid"] as? Int { r.pid = Int32(pid) }
            r.restic = p["restic"] as? String
            if byID[id]?.status ?? .running == .running { r.status = .running }
            byID[id] = r
        }
        for e in finishes {
            let p = dict(e.payload)
            guard var r = record(e, p), let id = p["id"] as? String,
                  let status = (p["status"] as? String).flatMap(OperationRecord.Status.init(rawValue:)) else { continue }
            r.status = status
            r.summary = p["summary"] as? String
            r.partial = p["partial"] as? Bool
            r.warnings = p["warnings"] as? [String]
            r.cleanupWarning = p["cleanupWarning"] as? Bool
            r.accessIssue = (p["access"] as? String).flatMap(AccessIssue.init(rawValue:))
            r.message = p["message"] as? String ?? ""
            if let codes = p["warningCodes"] as? [String], var warnings = r.warnings, codes.count == warnings.count {
                r.warningCodes = codes
                for index in codes.indices {
                    if let notice = BackupNotice(rawValue: codes[index]) { warnings[index] = notice.text }
                }
                r.warnings = warnings
                if let summary = r.summary { r.message = RunMessage.compose(summary, warnings: warnings) }
            }
            if status == .failed, let phase = p["interruptedPhase"] as? String { r.interrupted(phase: phase) }
            r.end = (p["end"] as? Double).map { Date(timeIntervalSince1970: $0) }
            byID[id] = r
        }
        var out = Array(byID.values)
        // A start with no finish whose runner is gone: interrupted. Orange like any failure, and it counts toward halting.
        var lastPhase: [String: (seq: Int, phase: String, at: Date)] = [:]
        for c in chunks {
            let p = dict(c.payload)
            guard let a = p["attempt"] as? String, let seq = p["seq"] as? Int else { continue }
            if (lastPhase[a]?.seq ?? -1) < seq { lastPhase[a] = (seq, p["phase"] as? String ?? lastPhase[a]?.phase ?? "", c.at) }
        }
        for i in out.indices where out[i].status == .running && !alive(out[i]) {
            let last = lastPhase[out[i].id.uuidString]
            if let commit = saved[out[i].id.uuidString] {
                let fields = dict(commit.payload)
                out[i].partial = fields["partial"] as? Bool
                out[i].end = max(commit.at, last?.at ?? commit.at)
                out[i].savedWithWarning(fields["summary"] as? String ?? CopyText.get("run.saved", "Snapshot saved"),
                                        fields["partial"] as? Bool == true ? .partialInterrupted : .finishingInterrupted)
                continue
            }
            out[i].interrupted(phase: last?.phase ?? "")
            out[i].end = last?.at ?? out[i].start
        }
        out.sort { $0.start > $1.start }
        return Array(out.prefix(limit))
    }

    /// Only the agent seals interruptions. A worker may have committed between
    /// the initial read and the exit check, so refresh after observing its death.
    public static func reconcileWorkers() -> [OperationRecord] {
        let attempts = projection().openAttempts()
        let dead = Set(attempts.filter { $0.status != .running && $0.pid != nil }.map(\.id))
        if !dead.isEmpty {
            for record in projection().openAttempts() where dead.contains(record.id) && record.status != .running {
                append(record)
            }
        }
        return attempts.filter { $0.status == .running }
    }

    /// The plan lock can belong to a later attempt.
    public static func isAlive(_ r: OperationRecord) -> Bool {
        guard let pid = r.pid else { return false }
        return workerAlive(pid, since: r.start)
    }

    /// The stored log of one run: the finished log, or for a run that never finished, what it appended as it went.
    public static func log(for id: UUID) -> String? {
        if let l = finishedLog(id) { return l }
        let parts = events(type: "log_chunk", attempt: id).map { dict($0.payload) }.filter { ($0["attempt"] as? String) == id.uuidString }
            .sorted { ($0["seq"] as? Int ?? 0) < ($1["seq"] as? Int ?? 0) }.compactMap { $0["text"] as? String }
        return parts.isEmpty ? nil : parts.joined() + "\n(the run ended without finishing)\n"
    }
    private static func finishedLog(_ id: UUID) -> String? {
        events(type: "attempt_finished", attempt: id).reversed().lazy.map { dict($0.payload) }
            .first { ($0["id"] as? String) == id.uuidString && $0["log"] != nil }.flatMap { $0["log"] as? String }
    }

    public static func latestObservations() -> [String: SnapshotObservation] { projection().observations(in: ConfigStore.load()) }

    private static func observe(_ e: Event, _ p: [String: Any], in out: inout [String: SnapshotObservation]) {
        guard let plan = e.planID else { return }
        let previous = out[plan].flatMap { $0.repoKey == e.repoKey ? $0 : nil }
        if p["unavailable"] as? Bool == true {
            guard e.at >= (previous?.failedAt ?? previous?.at ?? .distantPast) else { return }
            var fact = previous ?? SnapshotObservation(planID: plan, repoKey: e.repoKey, at: .distantPast, count: 0, newest: nil)
            fact.failedAt = e.at
            out[plan] = fact
            return
        }
        guard let count = p["count"] as? Int, count >= 0 else { return }
        var o = SnapshotObservation(planID: plan, repoKey: e.repoKey, at: e.at, count: count,
                                    newest: (p["newest"] as? Double).map { Date(timeIntervalSince1970: $0) })
        if let failed = previous?.failedAt, failed > o.at { o.failedAt = failed }
        o.coveredThrough = [previous?.coveredThrough, o.coveredThrough].compactMap { $0 }.max()
        if (out[plan]?.at ?? .distantPast) <= o.at { out[plan] = o }
    }

    public static func recentStats(planID: String, limit: Int = 10) -> [RunStats] {
        events(type: "run_stats", planID: planID).reversed().prefix(limit).map { e in
            let p = dict(e.payload)
            return RunStats(planID: planID, at: e.at, totalFiles: p["total_files"] as? Int ?? 0,
                            totalBytes: (p["total_bytes"] as? NSNumber)?.int64Value ?? 0,
                            dataAdded: (p["data_added"] as? NSNumber)?.int64Value ?? 0, duration: p["duration"] as? Double ?? 0)
        }
    }


    public static func cleanupEvents(repoKey: String? = nil) -> [CleanupEvent] {
        events(type: "cleanup", repoKey: repoKey).compactMap { e in
            let p = dict(e.payload)
            guard let plan = e.planID, let kind = (p["kind"] as? String).flatMap(CleanupEvent.Kind.init(rawValue:)) else { return nil }
            return CleanupEvent(planID: plan, repoKey: e.repoKey, at: e.at, kind: kind, reason: p["reason"] as? String ?? "")
        }
    }

    // MARK: one-time conversion of the old tables

    private static func tableExists(_ db: OpaquePointer?, _ name: String) -> Bool {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1", -1, &st, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(st) }
        bind(st, 1, name)
        return sqlite3_step(st) == SQLITE_ROW
    }

    private static func rows(_ db: OpaquePointer?, _ sql: String) -> [[String: Any]] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        var out: [[String: Any]] = []
        while sqlite3_step(st) == SQLITE_ROW {
            var r: [String: Any] = [:]
            for i in 0..<sqlite3_column_count(st) {
                let name = String(cString: sqlite3_column_name(st, i))
                switch sqlite3_column_type(st, i) {
                case SQLITE_INTEGER: r[name] = Int(sqlite3_column_int64(st, i))
                case SQLITE_FLOAT: r[name] = sqlite3_column_double(st, i)
                case SQLITE_TEXT: r[name] = text(st, i)
                default: break
                }
            }
            out.append(r)
        }
        return out
    }

    /// Converts the old upserted `runs` table (and the side tables of this development cycle) into events once,
    /// keeping each old table renamed `<name>_legacy`. Lossless: every row becomes the equivalent events.
    static func convertLegacy(_ db: OpaquePointer?) {
        let legacy = ["runs", "observations", "run_stats", "churn_marks", "cleanup_events"].filter { tableExists(db, $0) }
        guard !legacy.isEmpty else { return }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return }
        var evs: [Event] = []
        func num(_ v: Any?) -> Double? { (v as? Double) ?? (v as? Int).map(Double.init) }
        if legacy.contains("runs") {
            for r in rows(db, "SELECT * FROM runs ORDER BY started") {
                guard let id = r["id"] as? String, let start = num(r["started"]) else { continue }
                let plan = r["plan_id"] as? String, repo = r["repo_key"] as? String ?? ""
                var sp: [String: Any] = ["id": id, "kind": r["kind"] ?? "backup", "title": r["title"] ?? "", "start": start]
                if let pid = r["pid"] { sp["pid"] = pid }
                evs.append(Event(at: Date(timeIntervalSince1970: start), planID: plan, repoKey: repo, type: "attempt_started", payload: json(sp)))
                if let status = r["status"] as? String, status != "running" {
                    var fp = sp
                    fp["status"] = status; fp["message"] = r["message"] ?? ""
                    if let end = num(r["ended"]) { fp["end"] = end }
                    if let log = r["log"] { fp["log"] = log }
                    evs.append(Event(at: Date(timeIntervalSince1970: num(r["ended"]) ?? start), planID: plan, repoKey: repo,
                                     type: "attempt_finished", payload: json(fp)))
                }
            }
        }
        if legacy.contains("observations") {
            for r in rows(db, "SELECT * FROM observations ORDER BY at") {
                var p: [String: Any] = ["count": r["count"] ?? 0]
                if let n = num(r["newest"]) { p["newest"] = n }
                evs.append(Event(at: Date(timeIntervalSince1970: num(r["at"]) ?? 0), planID: r["plan_id"] as? String,
                                 repoKey: r["repo_key"] as? String ?? "", type: "observation", payload: json(p)))
            }
        }
        if legacy.contains("run_stats") {
            for r in rows(db, "SELECT * FROM run_stats ORDER BY at") {
                evs.append(Event(at: Date(timeIntervalSince1970: num(r["at"]) ?? 0), planID: r["plan_id"] as? String, repoKey: "",
                                 type: "run_stats", payload: json(["total_files": r["total_files"] ?? 0, "total_bytes": r["total_bytes"] ?? 0,
                                                                   "data_added": r["data_added"] ?? 0, "duration": num(r["duration"]) ?? 0])))
            }
        }
        if legacy.contains("churn_marks") {
            for r in rows(db, "SELECT * FROM churn_marks ORDER BY at") {
                evs.append(Event(at: Date(timeIntervalSince1970: num(r["at"]) ?? 0), planID: r["plan_id"] as? String, repoKey: "",
                                 type: "churn_mark", payload: r["mark"] as? String ?? "{}"))
            }
        }
        if legacy.contains("cleanup_events") {
            for r in rows(db, "SELECT * FROM cleanup_events ORDER BY at") {
                evs.append(Event(at: Date(timeIntervalSince1970: num(r["at"]) ?? 0), planID: r["plan_id"] as? String,
                                 repoKey: r["repo_key"] as? String ?? "", type: "cleanup",
                                 payload: json(["kind": r["kind"] ?? "", "reason": r["reason"] ?? ""])))
            }
        }
        guard insert(db, evs) else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return
        }
        // An older build may have recreated a table after an earlier conversion: keep every generation.
        for t in legacy {
            var name = "\(t)_legacy", n = 2
            while tableExists(db, name) { name = "\(t)_legacy_\(n)"; n += 1 }
            sqlite3_exec(db, "ALTER TABLE \(t) RENAME TO \(name)", nil, nil, nil)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }
}

/// The build that wrote a fact (stamped by build-app.sh into Info.plist).
public enum BuildInfo {
    public static var releaseTag: String? { Bundle.main.infoDictionary?["MacrestReleaseTag"] as? String }
    public static var version: String { releaseTag.map { String($0.dropFirst()) } ?? "dev" }
    public static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0" }
    public static var commit: String { Bundle.main.infoDictionary?["MacrestGitCommit"] as? String ?? "unknown" }
    public static var summary: String { "macrest \(version) (\(build), \(commit))" }
}

public final class HistoryObserver {
    private var token: NSObjectProtocol?
    public init(queue: OperationQueue = .main, _ handler: @escaping () -> Void) {
        token = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(History.notification), object: nil, queue: queue) { _ in handler() }
    }
    deinit { if let t = token { DistributedNotificationCenter.default().removeObserver(t) } }
}
