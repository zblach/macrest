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

    /// For time left (DECISIONS 30, amended): when bytes-processed samples started, and every rate seen.
    private var firstSampleAt: Date?
    private var rates: [Double] = []

    public init(parent: String? = nil, expectedTotalBytes: Int64? = nil, expectedNewBytes: Int64? = nil,
                expectedNewBasis: String? = nil, usualSeconds: Double? = nil, clock: @escaping () -> Date = Date.init) {
        self.clock = clock
        p.usualSeconds = usualSeconds
        p.parent = parent
        p.expectedTotalBytes = expectedTotalBytes
        p.expectedNewBytes = expectedNewBytes
        p.expectedNewBasis = expectedNewBasis
        p.phase = .index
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
            if action == .unchanged {
                p.unchangedFiles = (p.unchangedFiles ?? 0) + 1
            } else {
                p.changedFiles = (p.changedFiles ?? 0) + 1
                if bytes > 0 { p.uploadedBytes = (p.uploadedBytes ?? 0) + bytes; lastUploadAt = now }
                remember("\(action == .new ? "+" : "~") \(item)" + (bytes > 0 ? "  \(Self.size(bytes))" : ""))
            }
            p.currentFile = item
        case .error(let item, let message):
            p.errors = (p.errors ?? 0) + 1
            remember("\(item.isEmpty ? "" : item + ": ")\(message)", isError: true)
            force = true
        case .scanFinished:
            p.scanFinished = true
            force = true
        case .summary:
            p.phase = .saving
            force = true
        case .other:
            return nil
        }
        updateRates(now)
        p.phase = phase(now)
        estimate(now)
        // The bar: restic's fraction once the scan is done, never lower than what was already shown.
        if p.scanFinished == true, p.totalBytes > 0 {
            p.shownFraction = max(p.shownFraction ?? 0, min(1, Double(p.bytesDone) / Double(p.totalBytes)))
        }
        guard force || now.timeIntervalSince(lastPublish) >= publishInterval else { return nil }
        lastPublish = now
        return p
    }

    private func remember(_ s: String, isError: Bool = false) {
        var r = p.recent ?? []
        r.append(.init(text: s, isError: isError))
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
        if firstSampleAt == nil { firstSampleAt = last.at }
        if let r = p.readBytesPerSec { rates.append(r); if rates.count > 3600 { rates.removeFirst(rates.count - 3600) } }
        p.uploadBytesPerSec = smooth(p.uploadBytesPerSec, Double(max(0, up - last.up)) / dt)
        p.filesPerSec = smooth(p.filesPerSec, Double(max(0, files - last.files)) / dt)
        lastSample = (now, read, up, files)
    }

    /// Time left from macrest's own rate of bytes processed (an exponentially smoothed average), not restic's
    /// `seconds_remaining`, which explodes while restic finishes uploading and saving. Rules:
    /// - only while reading (scanning, checking, uploading); never while finishing, saving, cleaning up or tearing down;
    /// - "estimating" until there are 15 s of samples and 1% of the known total is done;
    /// - "slowed down" while the rate is under 10% of this run's median rate;
    /// - otherwise (known total − done) / rate.
    private func estimate(_ now: Date) {
        p.etaSeconds = nil
        guard ProgressText.estimablePhases.contains(p.phase ?? .index) else { p.etaState = nil; return }
        let done = Double(p.bytesDone), total = Double(p.totalBytes)
        guard let start = firstSampleAt, now.timeIntervalSince(start) >= 15, total > 0, done >= total * 0.01,
              let rate = p.readBytesPerSec else { p.etaState = "estimating"; return }
        let sorted = rates.sorted()
        let median = sorted.isEmpty ? rate : sorted[sorted.count / 2]
        guard rate > 0, rate >= median * 0.1 else { p.etaState = "slowed"; return }
        p.etaState = nil
        p.etaSeconds = max(0, total - done) / rate
    }

    private func phase(_ now: Date) -> BackupPhase {
        if p.phase == .saving { return p.phase! }
        // Everything is read; restic may still be sending the last packs (it uploads in the background).
        if p.scanFinished == true && p.percent >= 1 { return .finalizing }
        if p.scanFinished != true && p.totalFiles == 0 && (p.unchangedFiles ?? 0) + (p.changedFiles ?? 0) == 0 {
            return .index
        }
        if let t = lastUploadAt, now.timeIntervalSince(t) < 5 { return .uploading }
        if p.scanFinished != true { return .scanning }
        return .checking
    }

    public static func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
}

/// How the card and the toast put a BackupProgress into words: the phase line, an activity line, and the bar
/// (nil while scanning, since restic's totals are still growing).
public enum ProgressText {
    /// Two short lines for the floating panel. Estimates and rates stay in the full status card.
    public static func toast(_ p: BackupProgress) -> String {
        let files = NumberFormatter.localizedString(from: NSNumber(value: p.totalFiles), number: .decimal)
        if p.phase == .scanning && p.totalFiles > 0 {
            return CopyText.get("scan.files", "Scanning · %@ files", files) + "\n" + CopyText.get("scan.found", "%@ found", size(p.totalBytes))
        }
        let first: String
        switch p.phase {
        case .checking: first = CopyText.get("progress.read", "Checking · %@ read", size(p.bytesDone))
        case .uploading: first = CopyText.get("progress.new", "Uploading · %@ new", size(p.uploadedBytes ?? 0))
        default: return p.phase?.label ?? BackupStage.transfer.title
        }
        if let errors = p.errors, errors > 0 { return first + "\n" + CopyText.get("progress.unreadable", "%@ unreadable", errors.formatted()) }
        guard p.etaSeconds != nil || p.etaState == "slowed", let eta = timeLeft(p) else { return first }
        return first + "\n" + eta
    }

    static func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
    static func rate(_ bps: Double?) -> String? {
        guard let r = bps, r >= 1 else { return nil }
        return size(Int64(r)) + "/s"
    }

    /// "Scanning · 12,345 files, 40 GB found · usually ≈ 230 GB, ≈ 1.2 GB new"; "Checking 230 GB against the repository
    /// · 1.2 GB new so far"; "Uploading new data · 3.1 GB of ≈ 2 GB new — more than usual".
    public static func headline(_ p: BackupProgress) -> String {
        let phase = p.phase ?? .index
        let new = p.uploadedBytes ?? 0
        let nf = NumberFormatter.localizedString(from: NSNumber(value: p.totalFiles), number: .decimal)
        if p.phase == .scanning && p.totalFiles > 0 {
            var s = CopyText.get("scan.files", "Scanning · %@ files", nf) + ", " + CopyText.get("scan.found", "%@ found", size(p.totalBytes))
            if let t = p.expectedTotalBytes { s += " · usually ≈ \(size(t))" }
            if let n = p.expectedNewBytes {
                s += (p.expectedTotalBytes == nil ? " · " : ", ") + "≈ \(size(n)) new" + (p.expectedNewBasis.map { " (\($0))" } ?? "")
            }
            return s
        }
        switch phase {
        case .checking, .uploading:
            var s = phase == .uploading ? phase.label : CopyText.get("progress.compare", "Checking %@ against the repository", size(p.totalBytes))
            if let e = p.expectedNewBytes, e > 0, new > e * 3 / 2 { s += " · \(size(new)) new, more than usual (≈ \(size(e)))" }
            else { s += " · \(size(new)) new so far" }
            return s
        default:
            return phase.label
        }
    }

    /// "read 120 MB/s · up 2 MB/s · 3,200 files/s · about 12 min left · 2 unreadable"
    public static func activity(_ p: BackupProgress) -> String {
        var parts: [String] = []
        if let r = rate(p.readBytesPerSec) { parts.append("read " + r) }
        if let u = rate(p.uploadBytesPerSec) { parts.append("new data " + u) }
        if let f = p.filesPerSec, f >= 1 { parts.append("\(Int(f)) files/s") }
        if let t = timeLeft(p) { parts.append(t) }
        if let e = p.errors, e > 0 { parts.append("\(e) unreadable") }
        return parts.joined(separator: " · ")
    }

    /// The bar: nil (indeterminate, never an empty bar) while scanning, while finishing or saving, and before anything
    /// is done.
    public static func fraction(_ p: BackupProgress) -> Double? {
        guard p.scanFinished == true, estimablePhases.contains(p.phase ?? .index) else { return nil }
        let f = p.shownFraction ?? (p.totalBytes > 0 ? p.percent : 0)
        return f > 0 ? f : nil
    }

    /// The phases in which bytes are being read, so time left means something.
    public static let estimablePhases: Set<BackupPhase> = [.scanning, .checking, .uploading]

    /// "about 2 h 10 min left", "at least 40 min left" (totals still growing), "estimating…", "usually about 1 h",
    /// "slowed down", or nil outside the reading phases.
    public static func timeLeft(_ p: BackupProgress) -> String? {
        guard estimablePhases.contains(p.phase ?? .index) else { return nil }
        if p.etaState == "slowed" { return "slowed down" }
        guard let s = p.etaSeconds else {
            return p.usualSeconds.map { "usually about " + duration($0) } ?? "estimating…"
        }
        let d = duration(s)
        if d == "under a minute" || d == "more than a week" { return d + " left" }
        return (p.scanFinished == true ? "about " : "at least ") + d + " left"
    }

    /// Two units at most: "under a minute", "12 min", "2 h 10 min", "3 days 4 h", "more than a week". Never negative,
    /// never raw hours.
    public static func duration(_ seconds: Double) -> String {
        let s = seconds.isFinite ? max(0, seconds) : .infinity
        if s < 60 { return "under a minute" }
        if s > 7 * 86400 { return "more than a week" }
        let m = Int((s / 60).rounded())
        if m < 60 { return "\(m) min" }
        let h = m / 60, mm = m % 60
        if h < 48 { return mm == 0 ? "\(h) h" : "\(h) h \(mm) min" }
        let d = h / 24, hh = h % 24
        return hh == 0 ? "\(d) days" : "\(d) days \(hh) h"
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
