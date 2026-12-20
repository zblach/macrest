import Foundation
import SQLite3

/// Run history shared by the headless runner and the app: one SQLite database (system libsqlite3, WAL).
///
/// - Each operation writes a row when it starts and updates it when it finishes (upsert by id).
/// - A finished backup also stores its log text in the same row, so there is no second store of per-run files.
/// - Connections are short-lived: opened per call, so the runner and the UI never share handles.
/// - After each write a distributed notification tells other processes to reload; nothing polls or watches the file.
/// - Finished rows are pruned by count and age, but the latest success and latest failure per plan always survive.
public enum History {
    public static let notification = Identity.bundleID + ".history-changed"
    public static var maxRunsPerPlan = 500
    public static var maxAgeDays = 90.0

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static let schema = """
    CREATE TABLE IF NOT EXISTS runs (
        id        TEXT PRIMARY KEY,
        kind      TEXT NOT NULL,
        plan_id   TEXT,
        repo_key  TEXT NOT NULL DEFAULT '',
        title     TEXT NOT NULL DEFAULT '',
        started   REAL NOT NULL,
        ended     REAL,
        status    TEXT NOT NULL,
        message   TEXT NOT NULL DEFAULT '',
        pid       INTEGER,
        log       TEXT
    );
    CREATE INDEX IF NOT EXISTS runs_plan_started ON runs (plan_id, started DESC);
    CREATE TABLE IF NOT EXISTS observations (
        plan_id   TEXT NOT NULL,
        repo_key  TEXT NOT NULL,
        at        REAL NOT NULL,
        count     INTEGER NOT NULL,
        newest    REAL
    );
    CREATE INDEX IF NOT EXISTS observations_plan_at ON observations (plan_id, at DESC);
    CREATE TABLE IF NOT EXISTS run_stats (
        plan_id     TEXT NOT NULL,
        at          REAL NOT NULL,
        total_files INTEGER NOT NULL,
        total_bytes INTEGER NOT NULL,
        data_added  INTEGER NOT NULL,
        duration    REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS run_stats_plan_at ON run_stats (plan_id, at DESC);
    CREATE TABLE IF NOT EXISTS churn_marks (
        plan_id   TEXT NOT NULL,
        at        REAL NOT NULL,
        mark      TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS churn_marks_plan_at ON churn_marks (plan_id, at DESC);
    """

    private static func open() -> OpaquePointer? {
        var db: OpaquePointer?
        let path = AppPaths.history.path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 5000)
        sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;", nil, nil, nil)
        sqlite3_exec(db, schema, nil, nil, nil)
        chmod(path, 0o600)
        return db
    }

    private static func bind(_ st: OpaquePointer?, _ i: Int32, _ s: String?) {
        if let s = s { sqlite3_bind_text(st, i, s, -1, transient) } else { sqlite3_bind_null(st, i) }
    }
    private static func bind(_ st: OpaquePointer?, _ i: Int32, _ d: Double?) {
        if let d = d { sqlite3_bind_double(st, i, d) } else { sqlite3_bind_null(st, i) }
    }
    private static func text(_ st: OpaquePointer?, _ i: Int32) -> String? {
        sqlite3_column_text(st, i).map { String(cString: $0) }
    }

    /// Creates the database and schema if needed.
    public static func ensureExists() { sqlite3_close(open()) }

    /// Insert or update a run. `log` is kept when a later write passes nil.
    public static func append(_ r: OperationRecord, log: String? = nil) {
        guard let db = open() else { return }
        defer { sqlite3_close(db) }
        let sql = """
        INSERT INTO runs (id, kind, plan_id, repo_key, title, started, ended, status, message, pid, log)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
        ON CONFLICT(id) DO UPDATE SET
            kind = excluded.kind, plan_id = excluded.plan_id, repo_key = excluded.repo_key, title = excluded.title,
            started = excluded.started, ended = excluded.ended, status = excluded.status, message = excluded.message,
            pid = excluded.pid, log = COALESCE(excluded.log, runs.log)
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        bind(st, 1, r.id.uuidString)
        bind(st, 2, r.kind.rawValue)
        bind(st, 3, r.planID)
        bind(st, 4, r.repoID)
        bind(st, 5, r.title)
        bind(st, 6, r.start.timeIntervalSince1970)
        bind(st, 7, r.end?.timeIntervalSince1970)
        bind(st, 8, r.status.rawValue)
        bind(st, 9, r.message)
        if let p = r.pid { sqlite3_bind_int(st, 10, p) } else { sqlite3_bind_null(st, 10) }
        bind(st, 11, log)
        sqlite3_step(st)
        sqlite3_finalize(st)
        if r.status != .running { prune(db) }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(notification), object: nil, userInfo: nil, deliverImmediately: true)
    }

    /// Newest first. A row still marked running whose process is gone is reported as interrupted.
    public static func load(limit: Int = 500) -> [OperationRecord] {
        guard let db = open() else { return [] }
        defer { sqlite3_close(db) }
        let sql = "SELECT id, kind, plan_id, repo_key, title, started, ended, status, message, pid FROM runs ORDER BY started DESC LIMIT ?1"
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int(st, 1, Int32(limit))
        var out: [OperationRecord] = []
        while sqlite3_step(st) == SQLITE_ROW {
            guard let id = text(st, 0).flatMap(UUID.init(uuidString:)),
                  let kind = text(st, 1).flatMap(OperationRecord.Kind.init(rawValue:)),
                  let status = text(st, 7).flatMap(OperationRecord.Status.init(rawValue:)) else { continue }
            var r = OperationRecord(kind: kind, planID: text(st, 2), repoID: text(st, 3) ?? "", title: text(st, 4) ?? "")
            r.id = id
            r.start = Date(timeIntervalSince1970: sqlite3_column_double(st, 5))
            r.end = sqlite3_column_type(st, 6) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(st, 6))
            r.status = status
            r.message = text(st, 8) ?? ""
            r.pid = sqlite3_column_type(st, 9) == SQLITE_NULL ? nil : sqlite3_column_int(st, 9)
            if r.status == .running, let pid = r.pid, !pidAlive(pid) {
                r.status = .failed
                r.message = "Interrupted (process exited)"
                r.end = r.start
            }
            out.append(r)
        }
        return out
    }

    /// Records what a repository showed for a plan (insert only: an observation is a fact, DECISIONS 26).
    public static func observe(_ o: SnapshotObservation) {
        guard let db = open() else { return }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO observations (plan_id, repo_key, at, count, newest) VALUES (?1, ?2, ?3, ?4, ?5)",
                                 -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        bind(st, 1, o.planID); bind(st, 2, o.repoKey)
        sqlite3_bind_double(st, 3, o.at.timeIntervalSince1970)
        sqlite3_bind_int(st, 4, Int32(o.count))
        bind(st, 5, o.newest?.timeIntervalSince1970)
        sqlite3_step(st)
        sqlite3_exec(db, "DELETE FROM observations WHERE rowid IN (SELECT rowid FROM (SELECT rowid, ROW_NUMBER() OVER (PARTITION BY plan_id ORDER BY at DESC) AS rn FROM observations) WHERE rn > 50)", nil, nil, nil)
        DistributedNotificationCenter.default().postNotificationName(.init(notification), object: nil, userInfo: nil, deliverImmediately: true)
    }

    /// What a successful run read and added (insert only), for the next run's estimate.
    public static func recordStats(_ r: RunStats) {
        guard let db = open() else { return }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO run_stats (plan_id, at, total_files, total_bytes, data_added, duration) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                                 -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        bind(st, 1, r.planID)
        sqlite3_bind_double(st, 2, r.at.timeIntervalSince1970)
        sqlite3_bind_int64(st, 3, Int64(r.totalFiles)); sqlite3_bind_int64(st, 4, r.totalBytes); sqlite3_bind_int64(st, 5, r.dataAdded)
        sqlite3_bind_double(st, 6, r.duration)
        sqlite3_step(st)
    }

    /// Where a successful run started in the FSEvents journal (insert only), for the next run's change estimate.
    public static func recordMark(planID: String, _ m: Churn.Mark) {
        guard let db = open(), let json = try? JSONEncoder().encode(m) else { return }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO churn_marks (plan_id, at, mark) VALUES (?1, ?2, ?3)", -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        bind(st, 1, planID); sqlite3_bind_double(st, 2, m.at.timeIntervalSince1970); bind(st, 3, String(decoding: json, as: UTF8.self))
        sqlite3_step(st)
    }

    public static func latestMark(planID: String) -> Churn.Mark? {
        guard let db = open() else { return nil }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT mark FROM churn_marks WHERE plan_id = ?1 ORDER BY at DESC LIMIT 1", -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        bind(st, 1, planID)
        guard sqlite3_step(st) == SQLITE_ROW, let t = text(st, 0) else { return nil }
        return try? JSONDecoder().decode(Churn.Mark.self, from: Data(t.utf8))
    }

    /// A plan's recent run stats, newest first.
    public static func recentStats(planID: String, limit: Int = 10) -> [RunStats] {
        guard let db = open() else { return [] }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT at, total_files, total_bytes, data_added, duration FROM run_stats WHERE plan_id = ?1 ORDER BY at DESC LIMIT ?2",
                                 -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        bind(st, 1, planID); sqlite3_bind_int(st, 2, Int32(limit))
        var out: [RunStats] = []
        while sqlite3_step(st) == SQLITE_ROW {
            out.append(RunStats(planID: planID, at: Date(timeIntervalSince1970: sqlite3_column_double(st, 0)),
                                totalFiles: Int(sqlite3_column_int64(st, 1)), totalBytes: sqlite3_column_int64(st, 2),
                                dataAdded: sqlite3_column_int64(st, 3), duration: sqlite3_column_double(st, 4)))
        }
        return out
    }

    /// The latest observation per plan.
    public static func latestObservations() -> [String: SnapshotObservation] {
        guard let db = open() else { return [:] }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        let sql = "SELECT plan_id, repo_key, MAX(at), count, newest FROM observations GROUP BY plan_id"
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(st) }
        var out: [String: SnapshotObservation] = [:]
        while sqlite3_step(st) == SQLITE_ROW {
            guard let plan = text(st, 0) else { continue }
            out[plan] = SnapshotObservation(planID: plan, repoKey: text(st, 1) ?? "",
                                            at: Date(timeIntervalSince1970: sqlite3_column_double(st, 2)),
                                            count: Int(sqlite3_column_int(st, 3)),
                                            newest: sqlite3_column_type(st, 4) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(st, 4)))
        }
        return out
    }

    /// The stored log of one run, if it has one.
    public static func log(for id: UUID) -> String? {
        guard let db = open() else { return nil }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT log FROM runs WHERE id = ?1", -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        bind(st, 1, id.uuidString)
        return sqlite3_step(st) == SQLITE_ROW ? text(st, 0) : nil
    }

    /// Drops finished rows beyond the per-plan count or older than the age limit, except the latest
    /// success, latest failure and latest couldn't-start of each plan.
    static func prune(_ db: OpaquePointer?) {
        let sql = """
        DELETE FROM runs WHERE status != 'running'
        AND (started < ?1 OR id IN (
            SELECT id FROM (SELECT id, ROW_NUMBER() OVER (PARTITION BY COALESCE(plan_id, '') ORDER BY started DESC) AS rn FROM runs)
            WHERE rn > ?2))
        AND id NOT IN (
            SELECT id FROM (SELECT id, ROW_NUMBER() OVER (PARTITION BY plan_id, status ORDER BY started DESC) AS rn
                            FROM runs WHERE plan_id IS NOT NULL AND status IN ('success', 'failed', 'couldnt_start'))
            WHERE rn = 1)
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        sqlite3_bind_double(st, 1, Date().addingTimeInterval(-maxAgeDays * 86400).timeIntervalSince1970)
        sqlite3_bind_int(st, 2, Int32(maxRunsPerPlan))
        sqlite3_step(st)
        sqlite3_finalize(st)
    }
}

/// Calls `handler` whenever any process writes to the history.
public final class HistoryObserver {
    private var token: NSObjectProtocol?
    public init(queue: OperationQueue = .main, _ handler: @escaping () -> Void) {
        token = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(History.notification), object: nil, queue: queue) { _ in handler() }
    }
    deinit { if let t = token { DistributedNotificationCenter.default().removeObserver(t) } }
}
