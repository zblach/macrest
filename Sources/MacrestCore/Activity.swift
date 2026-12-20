import Foundation

/// Turns restic's `--json -v` stream into what the progress card shows (DECISIONS 30): a phase, the current file, read
/// and upload rates, files/s, recent noteworthy lines, and a fraction that never goes backwards. restic's own totals
/// grow while it scans, so before the scan finishes there is no percentage, only "Scanning · N files, X found".
/// Fed from the stdout reader (one line at a time, serially); `feed` returns a snapshot to publish at most every 0.5 s.
public final class ActivityTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var p = BackupProgress()
    private var lastPublish = Date.distantPast
    private var lastSample: (at: Date, read: Int64, up: Int64, files: Int)?
    private var lastUploadAt: Date?
    private let clock: () -> Date
    public var publishInterval: TimeInterval = 0.5

    public init(parent: String? = nil, expectedTotalBytes: Int64? = nil, expectedNewBytes: Int64? = nil,
                expectedNewBasis: String? = nil, clock: @escaping () -> Date = Date.init) {
        self.clock = clock
        p.parent = parent
        p.expectedTotalBytes = expectedTotalBytes
        p.expectedNewBytes = expectedNewBytes
        p.expectedNewBasis = expectedNewBasis
        p.phase = "Loading the repository index"
        p.uploadedBytes = 0; p.changedFiles = 0; p.unchangedFiles = 0; p.errors = 0; p.recent = []
    }

    /// The latest state, for a final publish.
    public var snapshot: BackupProgress { lock.lock(); defer { lock.unlock() }; return p }

    public func feed(_ line: BackupLine) -> BackupProgress? {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        var force = false
        switch line {
        case .progress(let s):
            p.percent = s.percent
            p.filesDone = s.filesDone; p.totalFiles = s.totalFiles
            p.bytesDone = s.bytesDone; p.totalBytes = s.totalBytes
            p.secondsRemaining = s.secondsRemaining
            if s.scanFinished == true { p.scanFinished = true } else if p.scanFinished == nil { p.scanFinished = false }
            if let f = s.currentFile { p.currentFile = f }
            force = true
        case .file(let action, let item, let bytes):
            if action == "unchanged" {
                p.unchangedFiles = (p.unchangedFiles ?? 0) + 1
            } else {
                p.changedFiles = (p.changedFiles ?? 0) + 1
                if bytes > 0 { p.uploadedBytes = (p.uploadedBytes ?? 0) + bytes; lastUploadAt = now }
                remember("\(action == "new" ? "+" : "~") \(item)" + (bytes > 0 ? "  \(Self.size(bytes))" : ""))
            }
            p.currentFile = item
        case .error(let item, let message):
            p.errors = (p.errors ?? 0) + 1
            remember("! \(item.isEmpty ? "" : item + ": ")\(message)")
            force = true
        case .summary:
            p.phase = "Saving the snapshot"
            force = true
        case .other:
            return nil
        }
        updateRates(now)
        p.phase = phase(now)
        // The bar: restic's fraction once the scan is done, never lower than what was already shown.
        if p.scanFinished == true, p.totalBytes > 0 {
            p.shownFraction = max(p.shownFraction ?? 0, min(1, Double(p.bytesDone) / Double(p.totalBytes)))
        }
        guard force || now.timeIntervalSince(lastPublish) >= publishInterval else { return nil }
        lastPublish = now
        return p
    }

    private func remember(_ s: String) {
        var r = p.recent ?? []
        r.append(s)
        if r.count > 20 { r.removeFirst(r.count - 20) }
        p.recent = r
    }

    private func updateRates(_ now: Date) {
        let read = p.bytesDone, up = p.uploadedBytes ?? 0, files = (p.changedFiles ?? 0) + (p.unchangedFiles ?? 0)
        guard let last = lastSample else { lastSample = (now, read, up, files); return }
        let dt = now.timeIntervalSince(last.at)
        guard dt >= 1 else { return }
        func smooth(_ old: Double?, _ new: Double) -> Double { old.map { $0 * 0.6 + new * 0.4 } ?? new }
        p.readBytesPerSec = smooth(p.readBytesPerSec, Double(max(0, read - last.read)) / dt)
        p.uploadBytesPerSec = smooth(p.uploadBytesPerSec, Double(max(0, up - last.up)) / dt)
        p.filesPerSec = smooth(p.filesPerSec, Double(max(0, files - last.files)) / dt)
        lastSample = (now, read, up, files)
    }

    private func phase(_ now: Date) -> String {
        if p.phase == "Saving the snapshot" { return p.phase! }
        // Everything is read; restic may still be sending the last packs (it uploads in the background).
        if p.scanFinished == true && p.percent >= 1 { return "Finishing the upload and saving the snapshot" }
        if p.scanFinished != true && p.totalFiles == 0 && (p.unchangedFiles ?? 0) + (p.changedFiles ?? 0) == 0 {
            return "Loading the repository index"
        }
        if let t = lastUploadAt, now.timeIntervalSince(t) < 5 { return "Uploading new data" }
        if p.scanFinished != true { return "Scanning" }
        return "Checking unchanged files"
    }

    public static func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
}

/// How the card and the toast put a BackupProgress into words: the phase line, an activity line, and the bar
/// (nil while scanning, since restic's totals are still growing).
public enum ProgressText {
    static func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
    static func rate(_ bps: Double?) -> String? {
        guard let r = bps, r >= 1 else { return nil }
        return size(Int64(r)) + "/s"
    }

    /// "Scanning · 12,345 files, 40 GB found · usually ≈ 230 GB, ≈ 1.2 GB new"; "Checking 230 GB against the repository
    /// · 1.2 GB new so far"; "Uploading new data · 3.1 GB of ≈ 2 GB new — more than usual".
    public static func headline(_ p: BackupProgress) -> String {
        let phase = p.phase ?? "Backing up"
        let new = p.uploadedBytes ?? 0
        let nf = NumberFormatter.localizedString(from: NSNumber(value: p.totalFiles), number: .decimal)
        if p.scanFinished != true && p.totalFiles > 0 {
            var s = "Scanning · \(nf) files, \(size(p.totalBytes)) found"
            if let t = p.expectedTotalBytes { s += " · usually ≈ \(size(t))" }
            if let n = p.expectedNewBytes {
                s += (p.expectedTotalBytes == nil ? " · " : ", ") + "≈ \(size(n)) new" + (p.expectedNewBasis.map { " (\($0))" } ?? "")
            }
            return s
        }
        switch phase {
        case "Checking unchanged files", "Uploading new data":
            var s = phase == "Uploading new data" ? "Uploading new data" : "Checking \(size(p.totalBytes)) against the repository"
            if let e = p.expectedNewBytes, e > 0, new > e * 3 / 2 { s += " · \(size(new)) new, more than usual (≈ \(size(e)))" }
            else { s += " · \(size(new)) new so far" }
            return s
        default:
            return phase
        }
    }

    /// "read 120 MB/s · up 2 MB/s · 3,200 files/s · about 12 min left · 2 unreadable"
    public static func activity(_ p: BackupProgress) -> String {
        var parts: [String] = []
        if let r = rate(p.readBytesPerSec) { parts.append("read " + r) }
        if let u = rate(p.uploadBytesPerSec) { parts.append("new data " + u) }
        if let f = p.filesPerSec, f >= 1 { parts.append("\(Int(f)) files/s") }
        if p.scanFinished == true, let s = p.secondsRemaining, s > 0 { parts.append(remaining(s)) }
        if let e = p.errors, e > 0 { parts.append("\(e) unreadable") }
        return parts.joined(separator: " · ")
    }

    /// The bar: nil (indeterminate) while scanning, or when far more than usual is being uploaded.
    public static func fraction(_ p: BackupProgress) -> Double? {
        guard p.scanFinished == true else { return nil }
        return p.shownFraction ?? (p.totalBytes > 0 ? p.percent : nil)
    }

    public static func remaining(_ s: Double) -> String {
        let m = Int((s / 60).rounded(.up))
        if m < 2 { return "less than 2 min left" }
        if m < 90 { return "about \(m) min left" }
        return "about \(Int((Double(m) / 60).rounded())) h left"
    }
}

/// Picks the snapshot restic compares against (DECISIONS 30). restic's own choice matches host and paths exactly, and
/// macrest passes `--host <install identity>`, so after a rename, or with snapshots from an earlier script, it finds
/// none and re-reads everything. This picks the newest snapshot from any of this install's names with exactly the
/// plan's paths. Read-only: it only speeds up change detection.
public enum ParentSelection {
    public static func normalize(_ path: String) -> String {
        var p = (path as NSString).expandingTildeInPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    public static func choose(_ plan: Plan, snapshots: [Snapshot], hosts: [String]) -> Snapshot? {
        let want = Set(plan.paths.map(normalize))
        return snapshots
            .filter { hosts.contains($0.hostname) && Set($0.paths.map(normalize)) == want }
            .max { $0.time < $1.time }
    }

    public static func describe(_ s: Snapshot?) -> String {
        guard let s = s else { return "none — reading everything" }
        return "\(s.shortId) · \(s.hostname) · \(s.time.formatted(date: .abbreviated, time: .shortened))"
    }
}

/// What a finished run read and added, kept in the execution log for estimates.
public struct RunStats: Equatable {
    public let planID: String
    public let at: Date
    public let totalFiles: Int
    public let totalBytes: Int64
    public let dataAdded: Int64
    public let duration: Double
    public init(planID: String, at: Date, totalFiles: Int, totalBytes: Int64, dataAdded: Int64, duration: Double) {
        self.planID = planID; self.at = at; self.totalFiles = totalFiles; self.totalBytes = totalBytes
        self.dataAdded = dataAdded; self.duration = duration
    }

    /// Expected totals for the next run from recent ones: the last run's size, and the median of what was added.
    public static func expectation(_ recent: [RunStats]) -> (total: Int64, new: Int64)? {
        guard let last = recent.first else { return nil }
        let added = recent.prefix(5).map(\.dataAdded).sorted()
        return (last.totalBytes, added[added.count / 2])
    }
}
