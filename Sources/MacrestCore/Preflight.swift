import Foundation

/// A failed preflight check: the run couldn't start, and restic never ran (DECISIONS 23).
public struct PreflightError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Validate availability without mounting or modifying the destination.
@MainActor
public enum Preflight {
    public typealias Step = BackupPhase

    /// Source checks run under the runner’s own privacy grants.
    public static func checks(_ plan: Plan, restic: Restic, stored: StoredSecrets? = nil, job: ResticJob? = nil,
                              includeSources: Bool = true, interactive: Bool = false, access: (AccessIssue) -> Void = { _ in }, step: (Step) -> Void = { _ in }) async -> String? {
        step(.destination)
        if let p = await Preconditions.destinationProblem(plan.repo) { return p }
        if job?.cancelled == true { return nil }
        step(.repository)
        switch await restic.probe(repo: plan.repo, stored: stored, job: job) {
        case .ok: break
        case .notInitialized: return "No backup storage at \(plan.repo.uri) (it needs initializing)"
        case .failed(let m): return job?.cancelled == true ? nil : "Cannot open the destination: " + firstLine(m)
        }
        if includeSources {
            step(.sources)
            // A prompt belongs in Test, never in the middle of a scheduled transfer (DECISIONS 28): a scheduled run
            // touches a guarded folder only once a Test has opened it; Full Disk Access is checked up front.
            let req = Privacy.requirements(plan.paths)
            if !req.isEmpty {
                let fda = Privacy.hasFullDiskAccess()
                Privacy.recordFullDiskAccess(fda)
                if !fda {
                    if req.fullDiskAccess {
                        access(.fullDisk)
                        let p = plan.paths.first { Privacy.need($0) == .fullDiskAccess } ?? plan.paths[0]
                        return "\(Privacy.fullDiskAccessHint) to read \(p). Add it in System Settings › Privacy & Security › Full Disk Access."
                    }
                    if interactive {
                        // Opening each folder now shows macOS's one prompt, attributed to macrest-run, while someone watches.
                        for folder in req.folders {
                            let paths = plan.paths.filter { Privacy.need($0) == .folder(folder) }
                            let ok = sourceProblem(paths) == nil
                            Privacy.recordFolder(folder, ok: ok)
                            if !ok { access(.folders); return Privacy.folderHint([folder]) + ". Allow it in System Settings › Privacy & Security › Files & Folders." }
                        }
                    } else {
                        let granted = History.privacyGrants.folders
                        let missing = req.folders.filter { !granted.contains($0) }
                        if !missing.isEmpty {
                            access(.folders)
                            return Privacy.folderHint(missing) + ". Open the backup in macrest and press Test once to allow it."
                        }
                    }
                }
            }
            if let p = sourceProblem(plan.paths) { return p }
        }
        return nil
    }

    /// Lists each source folder (or opens each file). `isReadableFile` would not reveal a privacy (TCC) denial.
    nonisolated public static func sourceProblem(_ paths: [String]) -> String? {
        for raw in paths {
            let path = (raw as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return "Source \(raw) does not exist" }
            if isDir.boolValue {
                do { _ = try FileManager.default.contentsOfDirectory(atPath: path) } catch {
                    return "Cannot read \(raw). Does macrest-run have Full Disk Access?"
                }
            } else if FileHandle(forReadingAtPath: path) == nil {
                return "Cannot read \(raw). Does macrest-run have Full Disk Access?"
            }
        }
        return nil
    }

    nonisolated static func firstLine(_ s: String) -> String {
        s.split(separator: "\n").first.map(String.init) ?? s
    }
}

/// macOS privacy (TCC) as preflight sees it: prompts belong in Test and preflight, never in the middle of a run.
public enum Privacy {
    /// Whether this process (macrest-run) has Full Disk Access: the system's TCC database is readable only with it.
    /// Unknown (file missing) counts as yes, so an odd system never blocks backups.
    /// The system-wide database is checked first: the per-user one only exists once something has been granted.
    public static func hasFullDiskAccess(home: String = NSHomeDirectory()) -> Bool {
        for path in ["/Library/Application Support/com.apple.TCC/TCC.db", home + "/Library/Application Support/com.apple.TCC/TCC.db"] {
            let fd = open(path, O_RDONLY)
            if fd >= 0 { close(fd); return true }
            if errno == EPERM || errno == EACCES { return false }
        }
        return true
    }

    /// What a source needs from macOS privacy (DECISIONS 28, amended):
    /// - the home folder or anything above it (`/Users`, `/`) reads every guarded folder at once: Full Disk Access;
    /// - a source that is, or sits inside, one folder macOS asks about (Desktop, Documents, Downloads, iCloud Drive,
    ///   removable or network volumes): that folder's one-time prompt, shown during Test;
    /// - the rest of `~/Library` (Mail, Messages, Safari, app containers…) has no prompt: Full Disk Access;
    /// - anything else: nothing.
    public enum Need: Equatable, Hashable { case none, folder(String), fullDiskAccess }

    public static func need(_ raw: String, home: String = NSHomeDirectory()) -> Need {
        var path = (raw as NSString).expandingTildeInPath
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        let h = home.hasSuffix("/") ? String(home.dropLast()) : home
        func within(_ root: String) -> Bool { path == root || path.hasPrefix(root + "/") }
        if path == "/" || h == path || h.hasPrefix(path + "/") { return .fullDiskAccess }
        for (sub, name) in [("Desktop", "Desktop"), ("Documents", "Documents"), ("Downloads", "Downloads"),
                            ("Library/Mobile Documents", "iCloud Drive")] where within(h + "/" + sub) { return .folder(name) }
        if within(h + "/Library") { return .fullDiskAccess }
        if path == "/Volumes" { return .fullDiskAccess }
        if path.hasPrefix("/Volumes/") { return .folder("Removable and network volumes") }
        return .none
    }

    /// What a plan's sources need together: Full Disk Access if any source does, else the folders' prompts.
    public struct Requirements: Equatable {
        public var fullDiskAccess = false
        public var folders: [String] = []
        public init(fullDiskAccess: Bool = false, folders: [String] = []) { self.fullDiskAccess = fullDiskAccess; self.folders = folders }
        public var isEmpty: Bool { !fullDiskAccess && folders.isEmpty }
    }
    public static func requirements(_ paths: [String], home: String = NSHomeDirectory()) -> Requirements {
        var r = Requirements()
        for p in paths {
            switch need(p, home: home) {
            case .none: break
            case .fullDiskAccess: r.fullDiskAccess = true
            case .folder(let f): if !r.folders.contains(f) { r.folders.append(f) }
            }
        }
        if r.fullDiskAccess { r.folders = [] }  // Full Disk Access covers the folders too
        return r
    }

    /// What macrest-run is known to have: Full Disk Access as last checked, and folders a Test opened successfully.
    public struct Grants: Equatable {
        public var fullDiskAccess: Bool?
        public var folders: Set<String> = []
        mutating func apply(_ fields: [String: Any]) {
            if let value = fields["full_disk_access"] as? Bool { fullDiskAccess = value }
            if let folder = fields["folder"] as? String, let ok = fields["ok"] as? Bool {
                if ok { folders.insert(folder) } else { folders.remove(folder) }
            }
        }
        public init(fullDiskAccess: Bool? = nil, folders: Set<String> = []) { self.fullDiskAccess = fullDiskAccess; self.folders = folders }
    }

    public enum Decision: Equatable { case ok, needsFullDiskAccess, needsFolders([String]) }
    /// Whether a plan can read its sources without macOS asking. Unknown Full Disk Access counts as missing.
    public static func decide(_ r: Requirements, _ g: Grants) -> Decision {
        if g.fullDiskAccess == true || r.isEmpty { return .ok }
        if r.fullDiskAccess { return .needsFullDiskAccess }
        let missing = r.folders.filter { !g.folders.contains($0) }
        return missing.isEmpty ? .ok : .needsFolders(missing)
    }

    /// From the execution log: macrest-run records what it found each time it checks (`privacy` events).
    public static func grants(_ events: [History.Event]) -> Grants {
        var g = Grants()
        for event in events { g.apply(History.dict(event.payload)) }
        return g
    }
    public static func recordFullDiskAccess(_ ok: Bool) {
        History.append(events: [History.Event(at: Date(), planID: nil, repoKey: "", type: "privacy", payload: "{\"full_disk_access\":\(ok)}")])
    }
    public static func recordFolder(_ folder: String, ok: Bool) {
        let f = (try? JSONSerialization.data(withJSONObject: ["folder": folder, "ok": ok], options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        History.append(events: [History.Event(at: Date(), planID: nil, repoKey: "", type: "privacy", payload: f)])
    }

    /// A source is protected when macOS would ask, or needs Full Disk Access, to read it.
    public static func isProtected(_ raw: String, home: String = NSHomeDirectory()) -> Bool { need(raw, home: home) != .none }

    /// The up-front warning before the first Test or Back Up Now that needs a grant (nil when nothing is needed).
    public struct Ask: Equatable {
        public let title: String, body: String, fullDiskAccess: Bool
    }
    public static func ask(_ d: Decision, plan: String) -> Ask? {
        switch d {
        case .ok: return nil
        case .needsFullDiskAccess:
            return Ask(title: "macrest-run needs Full Disk Access to back up “\(plan)”",
                       body: "This backup reads your home folder, which includes folders macOS guards (Desktop, Documents, Mail, Messages…). Add macrest-run under System Settings › Privacy & Security › Full Disk Access, then press Test. It's a one-time step; scheduled backups never ask.",
                       fullDiskAccess: true)
        case .needsFolders(let f):
            let list = f.joined(separator: " and ")
            return Ask(title: "macOS will ask to let macrest-run access \(list)",
                       body: "Continue runs a test now, so macOS asks once while you're here. Allow it, and scheduled backups of “\(plan)” read \(list) without asking again. If you don't, they report that they couldn't start instead.",
                       fullDiskAccess: false)
        }
    }

    public static func folderHint(_ folders: [String]) -> String {
        "macrest-run needs access to " + folders.joined(separator: ", ")
    }
    /// System Settings › Privacy & Security › Files & Folders.
    public static let filesAndFoldersURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!
    public static let fullDiskAccessHint = "macrest-run needs Full Disk Access"
    /// System Settings › Privacy & Security › Full Disk Access.
    /// (On macOS 27 this form scrolls Privacy & Security to the Full Disk Access row; the newer
    /// `com.apple.settings.PrivacySecurity.extension` form only opens the top of the pane.)
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
}

/// Test Connection for a repository, run inside macrest-run (`macrest-run test-repo -`) so that every file, volume
/// and Keychain access it makes is macrest-run's own. Secrets are read once.
@MainActor
public enum RepositoryTest {
    public enum Result: Equatable, Codable {
        /// `total`: every snapshot in the repository, whoever made it; nil with `listError` when listing failed.
        case existing(total: Int?, hosts: Int, listError: String?)
        case empty
        case failed(String)
    }

    public static func run(_ repo: Repo, stored: StoredSecrets?, config: Config, step: (Preflight.Step) -> Void) async -> Result {
        guard let bin = Restic.locate(override: config.resticPath) else { return .failed("restic not found") }
        guard !repo.hasHooks else { return .failed(Repo.reviewMessage) }
        return await check(repo, stored: stored, config: config, bin: bin, step: step)
    }

    private static func check(_ repo: Repo, stored: StoredSecrets?, config: Config, bin: URL, step: (Preflight.Step) -> Void) async -> Result {
        step(.destination)
        if let p = await Preconditions.destinationProblem(repo) { return .failed(p) }
        // macrest's own stored values only for a saved repository with the same location and flags (24).
        let saved = config.saved(repo)
        let env: [String: String]
        do { env = try ResticEnv.make(repo: repo.filed(as: saved), base: ProcessInfo.processInfo.environment, stored: stored, readSlots: saved != nil) } catch {
            return .failed("Cannot read the repository’s secrets: " + error.localizedDescription)
        }
        let restic = Restic(binary: bin, env: env)
        step(.repository)
        switch await restic.probe(repo: repo) {
        case .notInitialized: return .empty
        case .failed(let m): return .failed(m)
        case .ok:
            // The whole repository, unfiltered: an adopted or external repository's snapshots are all real.
            do {
                let snaps = try await restic.snapshots(repo: repo)
                return .existing(total: snaps.count, hosts: Set(snaps.map(\.hostname)).count, listError: nil)
            } catch {
                return .existing(total: nil, hosts: 0, listError: Preflight.firstLine(error.localizedDescription))
            }
        }
    }

    nonisolated public static func encode(_ r: Result) -> String { RunnerEvent.repository(r).line }
    nonisolated public static func decode(_ line: String) -> Result? {
        if case .repository(let result) = RunnerEvent.decode(line) { return result }
        return nil
    }

    public static func initialize(_ repo: Repo, stored: StoredSecrets?, config: Config) async -> String? {
        guard let bin = Restic.locate(override: config.resticPath) else { return "restic not found" }
        guard !repo.hasHooks else { return Repo.reviewMessage }
        if let issue = await Preconditions.destinationProblem(repo) { return issue }
        let saved = config.saved(repo)
        var problem: String?
        do {
            let env = try ResticEnv.make(repo: repo.filed(as: saved), base: ProcessInfo.processInfo.environment, stored: stored, readSlots: saved != nil)
            try await Restic(binary: bin, env: env).initRepo(repo: repo)
        } catch { problem = error.localizedDescription }
        return problem
    }
}

/// Things worth knowing before a backup that don't stop it (DECISIONS 30): sparse disk images restic will read in
/// full, and other volumes inside a source when "stay on the source's volume" is off. Found with a bounded walk that
/// honours the plan's excludes, so a huge home folder can't stall preflight.
public enum HeadsUp {
    public struct Item: Equatable, Codable {
        public enum Kind: String, Codable { case sparse, mount }
        public let kind: Kind
        public let path: String
        public let logical: Int64
        public let onDisk: Int64
        public init(kind: Kind, path: String, logical: Int64, onDisk: Int64) {
            self.kind = kind; self.path = path; self.logical = logical; self.onDisk = onDisk
        }
    }

    /// Logical size ≥ 10 GB with under 10% allocated: restic reads every byte (zeros), so it costs time, not space.
    public static func isSparse(logical: Int64, onDisk: Int64) -> Bool {
        logical >= 10_000_000_000 && onDisk * 10 < logical
    }

    /// The plan's excludes that are plain paths (patterns are left to restic; this is only an estimate).
    static func excludedPaths(_ plan: Plan) -> [String] {
        var out = plan.excludes
        for f in plan.excludeFiles {
            let text = (try? String(contentsOfFile: (f as NSString).expandingTildeInPath, encoding: .utf8)) ?? ""
            out += text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        }
        return out.filter { $0.hasPrefix("/") || $0.hasPrefix("~") }.map { ParentSelection.normalize($0) }
    }

    public static func scan(_ plan: Plan, budget: TimeInterval = 10) -> (items: [Item], complete: Bool) {
        let deadline = Date().addingTimeInterval(budget)
        let excluded = excludedPaths(plan)
        func isExcluded(_ p: String) -> Bool { excluded.contains { p == $0 || p.hasPrefix($0 + "/") } }
        var items: [Item] = []
        var complete = true
        for raw in plan.paths {
            let root = ParentSelection.normalize(raw)
            var rootStat = stat()
            guard lstat(root, &rootStat) == 0 else { continue }
            if !plan.oneFileSystem {
                // Other volumes mounted inside this source (restic would cross into them).
                var mounts: UnsafeMutablePointer<statfs>?
                let n = getmntinfo(&mounts, MNT_NOWAIT)
                for i in 0..<Int(n) {
                    var m = mounts![i]
                    let point = withUnsafePointer(to: &m.f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
                    if point.hasPrefix(root + "/") && !isExcluded(point) {
                        items.append(Item(kind: .mount, path: point, logical: 0, onDisk: 0))
                    }
                }
            }
            guard let walker = FileManager.default.enumerator(atPath: root) else { continue }
            while let rel = walker.nextObject() as? String {
                if Date() > deadline { complete = false; break }
                let path = root + "/" + rel
                if isExcluded(path) { walker.skipDescendants(); continue }
                var st = stat()
                guard lstat(path, &st) == 0 else { continue }
                if (st.st_mode & S_IFMT) == S_IFDIR {
                    if plan.oneFileSystem && st.st_dev != rootStat.st_dev { walker.skipDescendants() }
                    continue
                }
                guard (st.st_mode & S_IFMT) == S_IFREG else { continue }
                let logical = Int64(st.st_size), onDisk = Int64(st.st_blocks) * 512
                if isSparse(logical: logical, onDisk: onDisk) {
                    items.append(Item(kind: .sparse, path: path, logical: logical, onDisk: onDisk))
                }
            }
            if !complete { break }
        }
        return (items, complete)
    }

    /// "2 sparse disk images (1.1 TB logical, 0.6 GB on disk) will be read in full"
    public static func summary(_ items: [Item]) -> [String] {
        var out: [String] = []
        let sparse = items.filter { $0.kind == .sparse }
        if !sparse.isEmpty {
            let l = sparse.reduce(0) { $0 + $1.logical }, d = sparse.reduce(0) { $0 + $1.onDisk }
            out.append("\(sparse.count) sparse disk image\(sparse.count == 1 ? "" : "s") (\(ActivityTracker.size(l)) logical, "
                       + (d < 1_000_000 ? "almost nothing" : ActivityTracker.size(d)) + " on disk) will be read in full")
        }
        let mounts = items.filter { $0.kind == .mount }
        if !mounts.isEmpty {
            out.append("\(mounts.count) other volume\(mounts.count == 1 ? "" : "s") inside the sources will be backed up too (\"Stay on the source’s volume\" is off)")
        }
        return out
    }

    public static func encode(_ i: Item) -> String { RunnerEvent.finding(i).line }
    public static func decode(_ line: String) -> Item? {
        if case .finding(let item) = RunnerEvent.decode(line) { return item }
        return nil
    }
}
