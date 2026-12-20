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
        public static let appTypes: Set<String> = ["attempt_started", "attempt_finished", "observation", "scheduler", "prompt_answer"]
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
    private static func openForRead() -> OpaquePointer? { open(write: !readOnly) }

    private static func bind(_ st: OpaquePointer?, _ i: Int32, _ s: String?) {
        if let s = s { sqlite3_bind_text(st, i, s, -1, transient) } else { sqlite3_bind_null(st, i) }
    }
    private static func text(_ st: OpaquePointer?, _ i: Int32) -> String? {
        sqlite3_column_text(st, i).map { String(cString: $0) }
    }
    private static func json(_ d: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
    private static func dict(_ s: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
    }

    /// Creates the database and schema if needed (macrest-run only).
    public static func ensureExists() { if !readOnly { sqlite3_close(open(write: true)) } }

    // MARK: writing (append only)

    /// Appends events. In the app (read-only) they are handed to the forwarder instead.
    public static func append(events: [Event]) {
        guard !events.isEmpty else { return }
        if readOnly { forwarder?(events); return }
        guard let db = open(write: true) else { return }
        defer { sqlite3_close(db) }
        insert(db, events)
        DistributedNotificationCenter.default().postNotificationName(.init(notification), object: nil, userInfo: nil, deliverImmediately: true)
    }

    private static func insert(_ db: OpaquePointer?, _ events: [Event]) {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO events (at, plan_id, repo_key, type, payload) VALUES (?1, ?2, ?3, ?4, ?5)", -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        let scrubber = Scrubber.current
        for e in events {
            sqlite3_reset(st)
            sqlite3_bind_double(st, 1, e.at.timeIntervalSince1970)
            bind(st, 2, e.planID); bind(st, 3, e.repoKey); bind(st, 4, e.type); bind(st, 5, scrubber.scrubJSON(e.payload))
            sqlite3_step(st)
        }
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
    public static func claimSlot(planID: String, repoKey: String, slot: Date, now: Date = Date()) -> Int64? {
        insertIntent(planID: planID, repoKey: repoKey, type: "scheduled", payload: ["slot": slot.timeIntervalSince1970], at: now)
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
        let sql = "SELECT MAX(json_extract(payload, '$.slot')) FROM intents WHERE plan_id = ?1 AND type IN ('scheduled', 'skipped')"
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        bind(st, 1, planID)
        guard sqlite3_step(st) == SQLITE_ROW, sqlite3_column_type(st, 0) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(st, 0))
    }

    public struct Intent: Equatable { public let id: Int64; public let at: Date; public let planID: String; public let type: String; public let payload: String }
    public static func intents(planID: String? = nil) -> [Intent] {
        guard let db = openForRead() else { return [] }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        let sql = "SELECT id, at, plan_id, type, payload FROM intents" + (planID == nil ? "" : " WHERE plan_id = ?1") + " ORDER BY id"
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        if let p = planID { bind(st, 1, p) }
        var out: [Intent] = []
        while sqlite3_step(st) == SQLITE_ROW {
            out.append(Intent(id: sqlite3_column_int64(st, 0), at: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)),
                              planID: text(st, 2) ?? "", type: text(st, 3) ?? "", payload: text(st, 4) ?? "{}"))
        }
        return out
    }

    /// Records an operation: a start event while it runs, a finish event (with its log) when it ends. Nothing is
    /// ever overwritten; the run as shown is computed from the two.
    public static func append(_ r: OperationRecord, log: String? = nil, intent: Int64? = nil) {
        if r.status == .running {
            var p: [String: Any] = ["id": r.id.uuidString, "kind": r.kind.rawValue, "title": r.title,
                                    "start": r.start.timeIntervalSince1970]
            if let i = intent { p["intent"] = i }
            if let r = r.restic { p["restic"] = r }
            if let pid = r.pid { p["pid"] = Int(pid) }
            p["app_version"] = BuildInfo.version; p["commit"] = BuildInfo.commit
            append(events: [Event(at: r.start, planID: r.planID, repoKey: r.repoID, type: "attempt_started", payload: json(p))])
        } else {
            var p: [String: Any] = ["id": r.id.uuidString, "kind": r.kind.rawValue, "title": r.title,
                                    "start": r.start.timeIntervalSince1970, "status": r.status.rawValue, "message": r.message]
            if let e = r.end { p["end"] = e.timeIntervalSince1970 }
            if let l = log { p["log"] = l }
            p["app_version"] = BuildInfo.version; p["commit"] = BuildInfo.commit
            append(events: [Event(at: r.end ?? Date(), planID: r.planID, repoKey: r.repoID, type: "attempt_finished", payload: json(p))])
        }
    }

    public static func observe(_ o: SnapshotObservation) {
        var p: [String: Any] = ["count": o.count]
        if let n = o.newest { p["newest"] = n.timeIntervalSince1970 }
        append(events: [Event(at: o.at, planID: o.planID, repoKey: o.repoKey, type: "observation", payload: json(p))])
    }

    public static func recordStats(_ r: RunStats) {
        append(events: [Event(at: r.at, planID: r.planID, repoKey: "", type: "run_stats", payload: json(
            ["total_files": r.totalFiles, "total_bytes": r.totalBytes, "data_added": r.dataAdded, "duration": r.duration]))])
    }

    public static func recordMark(planID: String, _ m: Churn.Mark) {
        guard let data = try? JSONEncoder().encode(m) else { return }
        append(events: [Event(at: m.at, planID: planID, repoKey: "", type: "churn_mark", payload: String(decoding: data, as: UTF8.self))])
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
                              withoutText: Bool = false) -> [Event] {
        guard let db = openForRead() else { available = false; return [] }
        defer { sqlite3_close(db) }
        let col = withoutLog ? "json_remove(payload, '$.log')" : withoutText ? "json_remove(payload, '$.text')" : "payload"
        var sql = "SELECT id, at, plan_id, repo_key, type, \(col) FROM events WHERE type = ?1"
        if planID != nil { sql += " AND plan_id = ?2" }
        if repoKey != nil { sql += planID == nil ? " AND repo_key = ?2" : " AND repo_key = ?3" }
        sql += " ORDER BY id"
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { available = false; return [] }
        available = true
        defer { sqlite3_finalize(st) }
        bind(st, 1, type)
        if let p = planID { bind(st, 2, p) }
        if let r = repoKey { bind(st, planID == nil ? 2 : 3, r) }
        var out: [Event] = []
        while sqlite3_step(st) == SQLITE_ROW {
            var e = Event(at: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)), planID: text(st, 2),
                          repoKey: text(st, 3) ?? "", type: text(st, 4) ?? "", payload: text(st, 5) ?? "{}")
            e.id = sqlite3_column_int64(st, 0)
            out.append(e)
        }
        return out
    }

    /// Every event after `id`, optionally from one time on, one plan or one type, oldest first (`macrest-run events`).
    public static func events(after id: Int64, since: Date? = nil, planID: String? = nil, type: String? = nil, limit: Int = 10_000) -> [Event] {
        guard let db = openForRead() else { available = false; return [] }
        defer { sqlite3_close(db) }
        var sql = "SELECT id, at, plan_id, repo_key, type, payload FROM events WHERE id > ?1 AND at >= ?2"
        if planID != nil { sql += " AND plan_id = ?3" }
        if type != nil { sql += " AND type = ?4" }
        sql += " ORDER BY id LIMIT ?5"
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { available = false; return [] }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, id)
        sqlite3_bind_double(st, 2, since?.timeIntervalSince1970 ?? 0)
        if let p = planID { bind(st, 3, p) }
        if let t = type { bind(st, 4, t) }
        sqlite3_bind_int64(st, 5, Int64(limit))
        var out: [Event] = []
        while sqlite3_step(st) == SQLITE_ROW {
            var e = Event(at: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)), planID: text(st, 2),
                          repoKey: text(st, 3) ?? "", type: text(st, 4) ?? "", payload: text(st, 5) ?? "{}")
            e.id = sqlite3_column_int64(st, 0)
            out.append(e)
        }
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
    public static func promptsAsked(planID: String) -> Set<Date> {
        Set(events(type: "prompt_asked", planID: planID).compactMap { (dict($0.payload)["slot"] as? Double).map(Date.init(timeIntervalSince1970:)) })
    }
    /// The latest answer per slot.
    public static func promptAnswers(planID: String) -> [Date: PreStartPrompt.Answer] {
        var out: [Date: PreStartPrompt.Answer] = [:]
        for e in events(type: "prompt_answer", planID: planID) {
            let d = dict(e.payload)
            if let s = d["slot"] as? Double, let a = (d["answer"] as? String).flatMap(PreStartPrompt.Answer.init(rawValue:)) {
                out[Date(timeIntervalSince1970: s)] = a
            }
        }
        return out
    }

    public static func intentCount(planID: String) -> Int {
        guard let db = openForRead() else { return 0 }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM intents WHERE plan_id = ?1", -1, &st, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(st) }
        bind(st, 1, planID)
        return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
    }

    /// Runs, newest first, computed from start and finish events. A run with no finish whose process is gone is
    /// reported as interrupted.
    public static func load(limit: Int = 500) -> [OperationRecord] {
        runs(starts: events(type: "attempt_started"), finishes: events(type: "attempt_finished", withoutLog: true),
             chunks: events(type: "log_chunk", withoutText: true), limit: limit)
    }

    /// The pure fold behind `load` (also used to check that replaying gives the same state).
    public static func runs(starts: [Event], finishes: [Event], chunks: [Event] = [], limit: Int = 500,
                            alive: (OperationRecord) -> Bool = History.isAlive) -> [OperationRecord] {
        var byID: [String: OperationRecord] = [:]
        func record(_ e: Event, _ p: [String: Any]) -> OperationRecord? {
            guard let id = p["id"] as? String, let uuid = UUID(uuidString: id),
                  let kind = (p["kind"] as? String).flatMap(OperationRecord.Kind.init(rawValue:)) else { return nil }
            var r = byID[id] ?? OperationRecord(kind: kind, planID: e.planID, repoID: e.repoKey, title: p["title"] as? String ?? "")
            r.id = uuid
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
            r.message = p["message"] as? String ?? ""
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
            out[i].status = .failed
            out[i].message = "Interrupted · runner exited without finishing"
                + ((last?.phase.isEmpty ?? true) ? "" : " (last phase: \(last!.phase.lowercased()))")
            out[i].end = last?.at ?? out[i].start
        }
        out.sort { $0.start > $1.start }
        return Array(out.prefix(limit))
    }

    /// Whether a run's process (or anything holding its plan's run lock) is still there.
    public static func isAlive(_ r: OperationRecord) -> Bool {
        if let pid = r.pid, pidAlive(pid) { return true }
        if let plan = r.planID, r.kind == .backup { return RunLock.isHeld(AppPaths.lock(plan)) }
        return r.pid == nil
    }

    /// The stored log of one run: the finished log, or for a run that never finished, what it appended as it went.
    public static func log(for id: UUID) -> String? {
        if let l = finishedLog(id) { return l }
        let parts = events(type: "log_chunk").map { dict($0.payload) }.filter { ($0["attempt"] as? String) == id.uuidString }
            .sorted { ($0["seq"] as? Int ?? 0) < ($1["seq"] as? Int ?? 0) }.compactMap { $0["text"] as? String }
        return parts.isEmpty ? nil : parts.joined() + "\n(the run ended without finishing)\n"
    }
    private static func finishedLog(_ id: UUID) -> String? {
        events(type: "attempt_finished").reversed().lazy.map { dict($0.payload) }
            .first { ($0["id"] as? String) == id.uuidString && $0["log"] != nil }.flatMap { $0["log"] as? String }
    }

    public static func latestObservations() -> [String: SnapshotObservation] {
        var out: [String: SnapshotObservation] = [:]
        for e in events(type: "observation") {
            guard let plan = e.planID else { continue }
            let p = dict(e.payload)
            let o = SnapshotObservation(planID: plan, repoKey: e.repoKey, at: e.at, count: p["count"] as? Int ?? 0,
                                        newest: (p["newest"] as? Double).map { Date(timeIntervalSince1970: $0) })
            if (out[plan]?.at ?? .distantPast) <= o.at { out[plan] = o }
        }
        return out
    }

    public static func recentStats(planID: String, limit: Int = 10) -> [RunStats] {
        events(type: "run_stats", planID: planID).reversed().prefix(limit).map { e in
            let p = dict(e.payload)
            return RunStats(planID: planID, at: e.at, totalFiles: p["total_files"] as? Int ?? 0,
                            totalBytes: (p["total_bytes"] as? NSNumber)?.int64Value ?? 0,
                            dataAdded: (p["data_added"] as? NSNumber)?.int64Value ?? 0, duration: p["duration"] as? Double ?? 0)
        }
    }

    public static func latestMark(planID: String) -> Churn.Mark? {
        events(type: "churn_mark", planID: planID).last.flatMap { try? JSONDecoder().decode(Churn.Mark.self, from: Data($0.payload.utf8)) }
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
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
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
        insert(db, evs)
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
    public static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev" }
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
