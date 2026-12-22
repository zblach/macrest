import Foundation

public struct ResticError: LocalizedError {
    public var exitCode: Int32?
    public let message: String
    /// Full restic stderr when there is more than the short message (kept for the per-run log).
    public let detail: String
    public init(message: String, detail: String = "") { self.message = message; self.detail = detail }
    public var errorDescription: String? { message }
}

public struct ResticResult { public let status: Int32; public let stderr: String }

public final class ResticJob: Sendable {
    private struct State {
        var cancelled = false
        var process: SpawnedProcess?
        var wake: (@Sendable () -> Void)?
    }
    private let state = Locked(State())
    public var cancelled: Bool { state.with { $0.cancelled } }
    public init() {}

    // Stop may arrive before the waiter registers or while the child is starting.
    func onCancel(_ wake: (@Sendable () -> Void)?) {
        if state.with({ $0.wake = wake; return $0.cancelled }) { wake?() }
    }

    func track(_ process: SpawnedProcess?) {
        if state.with({ $0.process = process; return $0.cancelled }) { process?.stop() }
    }

    func stopProcess() { state.with { $0.process }?.stop() }

    public func cancel() {
        let previous = state.with { current in
            defer { current.cancelled = true }
            return current
        }
        guard !previous.cancelled else { return }
        previous.wake?()
        previous.process?.stop()
    }
}

/// All access goes through `with`, under the lock, so it is safe to share across threads.
public final class Locked<T>: @unchecked Sendable {
    private var v: T
    private let l = NSLock()
    public init(_ v: T) { self.v = v }
    @discardableResult public func with<R>(_ f: (inout T) -> R) -> R { l.lock(); defer { l.unlock() }; return f(&v) }
}

public enum ResticDate {
    static let frac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    static let plain = ISO8601DateFormatter()

    /// restic emits nanosecond fractions; ISO8601DateFormatter only copes with ms, so trim.
    public static func parse(_ s: String) -> Date? {
        var str = s
        if let dot = str.firstIndex(of: ".") {
            let after = str.index(after: dot)
            var end = after
            while end < str.endIndex, str[end].isNumber { end = str.index(after: end) }
            let digits = str[after..<end]
            if digits.count > 3 { str.replaceSubrange(after..<end, with: String(digits.prefix(3))) }
        }
        return frac.date(from: str) ?? plain.date(from: str)
    }
}

public struct Snapshot: Decodable, Identifiable, Hashable {
    /// Multiple snapshots may reference exactly the same immutable file tree.
    public let tree: String?
    public var contentsID: String { tree ?? id }
    public let id: String
    public let shortId: String
    public let time: Date
    public let paths: [String]
    public let hostname: String
    public let username: String?
    public let tags: [String]?
}

public struct Node: Codable, Identifiable, Hashable {
    public let name: String
    public let type: String
    public let path: String
    public let size: Int64?
    public let mtime: Date?
    public var id: String { path }
    public var isDir: Bool { type == "dir" }

    enum CodingKeys: String, CodingKey { case name, type, path, size, mtime }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        type = try c.decode(String.self, forKey: .type)
        path = try c.decode(String.self, forKey: .path)
        size = try? c.decode(Int64.self, forKey: .size)
        if let date = try? c.decode(Double.self, forKey: .mtime) {
            mtime = Date(timeIntervalSinceReferenceDate: date)
        } else {
            mtime = (try? c.decode(String.self, forKey: .mtime)).flatMap(ResticDate.parse)
        }
    }
}

public struct BackupProgress: Equatable, Codable {
    public var percent: Double = 0
    public var filesDone = 0, totalFiles = 0
    public var bytesDone: Int64 = 0, totalBytes: Int64 = 0
    public var secondsRemaining: Double?
    // What restic is doing, from its JSON stream (written by macrest-run, rendered by the app and the toast).
    /// restic has finished walking the sources: totals are final (it reports `seconds_remaining` only from then on).
    public var scanFinished: Bool?
    public var phase: BackupPhase?
    public var stage: BackupStage { phase?.stage ?? .prepare }
    public var currentFile: String?
    /// Bytes actually added to the repository so far (sum of `data_size_in_repo` of new and modified files).
    public var uploadedBytes: Int64?
    public var changedFiles: Int?
    public var unchangedFiles: Int?
    public var errors: Int?
    public var readBytesPerSec: Double?
    public var uploadBytesPerSec: Double?
    public var filesPerSec: Double?
    /// The last ~20 noteworthy lines: new and modified files, errors.
    public struct Detail: Codable, Equatable {
        public let text: String
        public let isError: Bool
    }
    public var recent: [Detail]?
    /// The snapshot change detection compares against ("a7862ef2 · Mac · 19 Dec"), or "none".
    public var parent: String?
    /// From this plan's earlier runs (the execution log): how much it usually reads, and adds.
    public var expectedTotalBytes: Int64?
    public var expectedNewBytes: Int64?
    /// Where `expectedNewBytes` comes from: "changes since the last run" (FSEvents) or "typical" (history).
    public var expectedNewBasis: String?
    /// Highest fraction shown so far: the bar never goes backwards.
    public var shownFraction: Double?
    /// Time left, by macrest's own rules (ProgressText.timeLeft): seconds, or why there is none yet.
    public var etaSeconds: Double?
    public var etaState: String?
    /// How long this plan's backups usually take (median of the last runs, with at least 3), before the rate is known.
    public var usualSeconds: Double?
    public init() {}
}

public struct BackupSummary: Equatable {
    public var snapshotId = ""
    public var filesNew = 0, filesChanged = 0
    public var dataAdded: Int64 = 0
    public var totalBytesProcessed: Int64 = 0
    public var filesUnmodified = 0, totalFiles = 0
    public var totalDuration: Double = 0
    public var incomplete = false
    /// Stderr from the restic run (warnings such as unreadable files), for the run log.
    public var stderr = ""
    public init() {}
    public var text: String {
        let f = ByteCountFormatter.string(fromByteCount: dataAdded, countStyle: .file)
        let nf = { (n: Int) in NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal) }
        return "\(f) added · \(nf(filesNew)) new, \(nf(filesChanged)) changed"
    }
}

public enum BackupLine {
    case progress(BackupProgress), summary(BackupSummary)
    /// One file (restic -v --json): `action` new/modified/unchanged, `bytesInRepo` what it added to the repository.
    public enum Action: String { case new, modified, unchanged }
    case scanFinished
    case file(action: Action, item: String, bytesInRepo: Int64)
    case error(item: String, message: String)
    case other
}

public enum ResticParsing {
    struct Raw: Decodable {
        var messageType: String
        var percentDone: Double?
        var totalFiles: Int?, filesDone: Int?
        var totalBytes: Int64?, bytesDone: Int64?
        var secondsRemaining: Double?
        var snapshotId: String?
        var filesNew: Int?, filesChanged: Int?
        var dataAdded: Int64?, totalBytesProcessed: Int64?
        var filesUnmodified: Int?, totalDuration: Double?
        var currentFiles: [String]?
        var action: String?, item: String?, dataSizeInRepo: Int64?
        struct Err: Decodable { var message: String? }
        var error: Err?
    }
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase; return d }()

    public static func parseBackupLine(_ line: String) -> BackupLine {
        guard let r = try? decoder.decode(Raw.self, from: Data(line.utf8)) else { return .other }
        switch r.messageType {
        case "status":
            var p = BackupProgress()
            p.percent = r.percentDone ?? 0
            p.filesDone = r.filesDone ?? 0; p.totalFiles = r.totalFiles ?? 0
            p.bytesDone = r.bytesDone ?? 0; p.totalBytes = r.totalBytes ?? 0
            p.secondsRemaining = r.secondsRemaining
            p.scanFinished = (r.percentDone ?? 0) >= 1
            p.currentFile = r.currentFiles?.first
            return .progress(p)
        case "verbose_status":
            if r.action == "scan_finished" { return .scanFinished }
            guard let action = BackupLine.Action(rawValue: r.action ?? "") else { return .other }
            return .file(action: action, item: r.item ?? "", bytesInRepo: r.dataSizeInRepo ?? 0)
        case "error":
            return .error(item: r.item ?? "", message: r.error?.message ?? "error")
        case "summary":
            var s = BackupSummary()
            s.snapshotId = r.snapshotId ?? ""
            s.filesNew = r.filesNew ?? 0; s.filesChanged = r.filesChanged ?? 0
            s.dataAdded = r.dataAdded ?? 0; s.totalBytesProcessed = r.totalBytesProcessed ?? 0
            s.filesUnmodified = r.filesUnmodified ?? 0; s.totalDuration = r.totalDuration ?? 0
            s.totalFiles = (r.filesNew ?? 0) + (r.filesChanged ?? 0) + (r.filesUnmodified ?? 0)
            return .summary(s)
        default: return .other
        }
    }
}

/// The machine hostname, which restic records as a snapshot's host when `--host` is not given (Go's os.Hostname).
/// macrest always passes `--host HostIdentity.name`; this is only used to seed `knownHosts` on first run.
public func localHostname() -> String {
    var buf = [CChar](repeating: 0, count: 256)
    gethostname(&buf, buf.count)
    return String(cString: buf)
}

public enum ProbeResult: Equatable { case ok, notInitialized, failed(String) }

public struct Restic {
    public let binary: URL
    /// Environment with the repository's secrets already resolved (one run reads them once); nil resolves per call.
    public let env: [String: String]?
    /// macrest-run, when set: restic is started through `macrest-run restic …`, which resolves the secrets itself, so
    /// the app never reads a secret and only the runner needs Keychain access (DECISIONS 24).
    public let broker: URL?
    public init(binary: URL, env: [String: String]? = nil, broker: URL? = nil) {
        self.binary = binary; self.env = env; self.broker = broker
    }

    /// This restic with `repo`'s secrets resolved now, for every call of one run.
    public func resolving(_ repo: Repo, stored: StoredSecrets? = nil) async throws -> Restic {
        let base = ProcessInfo.processInfo.environment
        let env = try await Task.detached { try ResticEnv.make(repo: repo, base: base, stored: stored) }.value
        return Restic(binary: binary, env: env)
    }

    /// `restic version` of a binary ("0.20.0"), asked once per binary per process.
    nonisolated(unsafe) private static var versions: [String: String] = [:]
    private static let versionsLock = NSLock()
    public static func version(of binary: URL) -> String? {
        versionsLock.lock(); defer { versionsLock.unlock() }
        if let v = versions[binary.path] { return v }
        guard let c = try? SpawnedProcess.capture(binary.path, ["version"], timeout: 10), !c.timedOut else { return nil }
        let data = c.stdout
        // "restic 0.20.0 compiled with go1.25 on darwin/arm64"
        let words = String(decoding: data, as: UTF8.self).split(separator: " ")
        guard words.count >= 2, words[0] == "restic" else { return nil }
        versions[binary.path] = String(words[1])
        return String(words[1])
    }
    /// "0.20.0 (/opt/homebrew/bin/restic)" for the restic a config would use, or nil if there is none.
    public static func describe(override: String?) -> String? {
        guard let b = locate(override: override) else { return nil }
        return "\(version(of: b) ?? "unknown version") (\(b.path))"
    }

    public static func locate(override: String? = nil) -> URL? {
        var c: [String] = []
        if let o = override, !o.isEmpty { c.append(o) }
        if let e = ProcessInfo.processInfo.environment["MACREST_RESTIC"] { c.append(e) }
        if let b = Bundle.main.url(forResource: "restic", withExtension: nil) { c.append(b.path) }
        c += ["/opt/homebrew/bin/restic", "/usr/local/bin/restic", "/usr/bin/restic"]
        c += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/restic" }
        return c.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    public func run(_ args: [String], repo: Repo, stored: StoredSecrets? = nil, job: ResticJob? = nil,
                    onStderr: @escaping (String) -> Void = { _ in }, onStdout: @escaping (String) -> Void = { _ in }) async throws -> ResticResult {
        guard !repo.hasHooks else { throw PreflightError(Repo.reviewMessage) }
        if job?.cancelled == true { throw CancellationError() }
        let base = ProcessInfo.processInfo.environment
        if let broker = broker {
            // From the app: macrest-run resolves the secrets and becomes restic, started as its own responsible
            // process so any privacy prompt (a restore into ~/Downloads, say) names macrest-run, not the app.
            let env = try ResticBroker.request(repo: repo, stored: stored, base: base)
            let sp = try SpawnedProcess.launch(broker.path, ["restic"] + args, env: env, newProcessGroup: true)  // runner adds flags
            job?.track(sp)
            defer { job?.track(nil) }
            return await Self.collect(stdout: sp.stdout, stderr: sp.stderr, onStderr: onStderr, onStdout: onStdout) { await sp.wait() }
        }
        let env: [String: String]
        if let e = self.env { env = e } else {
            // Resolving may run a user command (e.g. `op read`), so keep it off the cooperative pool's critical path.
            env = try await Task.detached { try ResticEnv.make(repo: repo, base: base, stored: stored) }.value
        }
        if MountedVolumes.root(repo.uri) != nil, try repo.mountedURI() != env["RESTIC_REPOSITORY"] {
            throw PreflightError("Destination changed during backup")
        }
        // Its own process group, so Stop reaches restic's children too (ssh for sftp, rclone); not disclaimed, so any
        // privacy prompt still belongs to macrest-run, which started it.
        let sp = try SpawnedProcess.launch(binary.path, repo.flags + args, env: env, disclaimResponsibility: false, newProcessGroup: true)
        job?.track(sp)
        defer { job?.track(nil) }
        return await Self.collect(stdout: sp.stdout, stderr: sp.stderr, onStderr: onStderr, onStdout: onStdout) { await sp.wait() }
    }

    /// Streams stdout line by line, keeps the tail of stderr, then waits for the exit status.
    private static func collect(stdout: FileHandle, stderr: FileHandle, onStderr: @escaping (String) -> Void, onStdout: @escaping (String) -> Void,
                                status: () async -> Int32) async -> ResticResult {
        let errText = Locked("")
        async let errDone: Void = PipeLines.read(stderr) { line in
            onStderr(line)
            errText.with { s in
                s += line + "\n"
                if s.count > 64_000 { s = String(s.suffix(32_000)) }
            }
        }
        await PipeLines.read(stdout, onLine: onStdout)
        await errDone
        let err = errText.with { $0 }
        return ResticResult(status: await status(), stderr: err)
    }

    static func fail(_ r: ResticResult, _ what: String) -> ResticError {
        let tail = String(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(800))
        var error = ResticError(message: tail.isEmpty ? "restic \(what) exited with status \(r.status)" : tail, detail: r.stderr)
        error.exitCode = r.status
        return error
    }

    @discardableResult
    func collect(_ args: [String], repo: Repo, stored: StoredSecrets? = nil, job: ResticJob? = nil) async throws -> String {
        let buf = Locked<[String]>([])
        let r = try await run(args, repo: repo, stored: stored, job: job, onStdout: { line in buf.with { $0.append(line) } })
        if job?.cancelled == true { throw CancellationError() }
        guard r.status == 0 else { throw Self.fail(r, args.first ?? "") }
        return buf.with { $0.joined(separator: "\n") }
    }

    public func probe(repo: Repo, stored: StoredSecrets? = nil, job: ResticJob? = nil) async -> ProbeResult {
        do {
            let probe = job ?? ResticJob()
            let deadline = Task {
                try await Task.sleep(for: .seconds(30))
                probe.stopProcess()
            }
            defer { deadline.cancel() }
            let r = try await run(["cat", "config"], repo: repo, stored: stored, job: probe)
            if r.status == 0 { return .ok }
            // restic ≥ 0.17: 10 = no repository at that location, 12 = wrong password.
            if r.status == 10 { return .notInitialized }
            if r.status == 12 { return .failed("Wrong password for this repository.") }
            if r.status == 11 { return .failed("Destination is locked.") }
            return .failed(Self.fail(r, "cat").message)
        } catch { return .failed(error.localizedDescription) }
    }

    /// Removes stale locks only (left by a restic that was killed); live locks are untouched.
    public func unlockStale(repo: Repo, job: ResticJob? = nil) async throws { try await collect(["unlock"], repo: repo, job: job) }

    public func initRepo(repo: Repo, stored: StoredSecrets? = nil) async throws { try await collect(["init"], repo: repo, stored: stored) }
    public func check(repo: Repo, stored: StoredSecrets? = nil, job: ResticJob? = nil) async throws { try await collect(["check", "--retry-lock", "10m"], repo: repo, stored: stored, job: job) }

    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        d.dateDecodingStrategy = .custom { dec in
            let s = try dec.singleValueContainer().decode(String.self)
            guard let date = ResticDate.parse(s) else {
                throw DecodingError.dataCorrupted(.init(codingPath: dec.codingPath, debugDescription: "bad date \(s)"))
            }
            return date
        }
        return d
    }

    public func snapshots(repo: Repo, stored: StoredSecrets? = nil, job: ResticJob? = nil) async throws -> [Snapshot] {
        let out = try await collect(["snapshots", "--json"], repo: repo, stored: stored, job: job)
        return try Self.decoder.decode([Snapshot].self, from: Data(out.utf8)).sorted { $0.time > $1.time }
    }

    /// Immediate children of `path` inside a snapshot (needs restic >= 0.16).
    public func ls(snapshot: String, path: String, repo: Repo, stored: StoredSecrets? = nil, job: ResticJob? = nil) async throws -> [Node] {
        let folders = try await listFolders(snapshot: snapshot, paths: [path], recursive: false, repo: repo, stored: stored, job: job)
        return folders[path] ?? []
    }

    /// restic accepts multiple directory filters in one invocation. Decode each line as it arrives
    /// so read-ahead never buffers a second, unbounded copy of the tree as JSON.
    func listFolders(snapshot: String, paths: [String], recursive: Bool, repo: Repo,
                     stored: StoredSecrets? = nil, job: ResticJob?, ahead: Bool = false, limit: Int = 100_000) async throws -> [String: [Node]] {
        guard !paths.isEmpty else { return [:] }
        let decoder = JSONDecoder()
        let roots = Set(paths)
        var result = Dictionary(uniqueKeysWithValues: roots.map { ($0, [Node]()) })
        var count = 0
        var failed = false
        let args = ["ls", "--json"] + (recursive ? ["--recursive"] : []) + [snapshot] + paths
        // PipeLines calls this serially on its reader thread and joins it before run returns.
        let status = try await run(args, repo: repo, stored: stored, job: job, onStdout: { line in
            guard !failed, job?.cancelled != true else { return }
            guard let node = try? decoder.decode(Node.self, from: Data(line.utf8)) else {
                if count == 0, let header = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                   (header["message_type"] ?? header["struct_type"]) as? String == "snapshot" { return }
                failed = true
                return
            }
            count += 1
            if ahead && count > limit { job?.cancel(); return }
            let parent = (node.path as NSString).deletingLastPathComponent
            if roots.contains(node.path) && !node.isDir {
                result[node.path] = [node] // a single file can itself be a backup source
            } else if node.path != "/" && (recursive || roots.contains(parent)) && !roots.contains(node.path) {
                result[parent, default: []].append(node)
                if recursive && node.isDir && result[node.path] == nil { result[node.path] = [] }
            }
        })
        if ahead && count > limit {
            throw ResticError(message: "This tree exceeds the 100,000 item limit. Choose a smaller folder.")
        }
        if job?.cancelled == true { throw CancellationError() }
        guard status.status == 0 else { throw Self.fail(status, "ls") }
        guard !failed else { throw ResticError(message: "Couldn’t read the complete snapshot listing.") }
        for key in result.keys {
            try Task.checkCancellation()
            result[key]?.sort { $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        return result
    }

    public func restore(snapshot: String, includes: [String], target: String, repo: Repo, stored: StoredSecrets? = nil,
                        job: ResticJob? = nil) async throws {
        var a = ["restore", snapshot, "--target", target]
        for i in includes { a += ["--include", i] }
        try await collect(a, repo: repo, stored: stored, job: job)
    }

    /// Scoped to this install's hosts and the plan's own tags (its id, or its name on snapshots from before ids), and
    /// one group: a rename, a hostname change or a paths edit never splits off a group that stops ageing out.
    public static func forgetArgs(plan: Plan, hosts: [String]) -> [String] {
        var a = ["forget", "--dry-run", "--json", "--retry-lock", "10m", "--group-by", ""]
        for t in [plan.idTag] + plan.legacyTags { a += ["--tag", t] }
        for h in hosts { a += ["--host", h] }
        return a + plan.retention.args
    }

    /// What the plan's keep rules would remove now, and how many snapshots they were applied to. Removes nothing.
    public func forgetPreview(plan: Plan, hosts: [String], repo: Repo, stored: StoredSecrets? = nil, job: ResticJob? = nil) async throws
        -> (remove: [RetentionPreview.Item], total: Int) {
        try Self.parseForget(try await collect(Self.forgetArgs(plan: plan, hosts: hosts), repo: repo, stored: stored, job: job))
    }

    static func parseForget(_ text: String) throws -> (remove: [RetentionPreview.Item], total: Int) {
        struct Group: Decodable { let keep: [Snapshot]?; let remove: [Snapshot]? }
        let groups: [Group]
        do { groups = try Self.decoder.decode([Group]?.self, from: Data(text.utf8)) ?? [] } catch {  // "null": no snapshots yet
            throw ResticError(message: "Could not read what retention would remove, so nothing was removed")
        }
        let remove = groups.flatMap { $0.remove ?? [] }
        return (remove.map { .init(id: $0.id, time: $0.time, host: $0.hostname, tags: $0.tags ?? []) }.sorted { $0.time < $1.time },
                remove.count + groups.reduce(0) { $0 + ($1.keep?.count ?? 0) })
    }

    /// Removes exactly these snapshots and prunes.
    public func forget(snapshots: [String], repo: Repo, stored: StoredSecrets? = nil, job: ResticJob? = nil) async throws {
        try await collect(["forget", "--retry-lock", "10m", "--prune", "--"] + snapshots, repo: repo, stored: stored, job: job)
    }

    /// `parent`: the snapshot to compare against (chosen by macrest-run, see ParentSelection); `tracker` turns restic's
    /// stream into phases, rates and recent lines, published at most twice a second through `onProgress`.
    /// `others`: the config's plans, so the readable label never matches another plan's pre-id tag.
    public func backup(plan: Plan, others: [Plan] = [], host: String, repo: Repo, stored: StoredSecrets? = nil, job: ResticJob,
                       parent: String? = nil, tracker: ActivityTracker = ActivityTracker(), dryRun: Bool = false,
                       onProgress: @escaping (BackupProgress) -> Void) async throws -> BackupSummary {
        var a = ["backup", "--json", "-v", "--retry-lock", "10m", "--host", host, "--tag", plan.idTag]
        if dryRun { a.append("--dry-run") }
        if let l = plan.labelTag(others: others) { a += ["--tag", l] }
        a += ["--tag", "created-by:macrest"]
        if let p = parent { a += ["--parent", p] }
        for t in plan.extraTags { a += ["--tag", t] }
        for e in plan.excludes { a += ["--exclude", e] }
        for f in plan.excludeFiles { a += ["--exclude-file", (f as NSString).expandingTildeInPath] }
        if let selected = plan.selectedExclusions {
            for pattern in selected { a += ["--exclude", pattern.replacingOccurrences(of: "$HOME/", with: NSHomeDirectory() + "/")] }
        } else if plan.excludePreset != nil {
            guard let preset = ExcludePreset.file(for: plan) else { throw ResticError(message: "Could not prepare the selected exclusions.") }
            a += ["--exclude-file", preset]
        }
        if let problem = Plan.flagProblem(plan.backupFlags) { throw ResticError(message: problem) }
        a += plan.backupFlags
        if plan.excludeCaches { a.append("--exclude-caches") }
        if plan.oneFileSystem { a.append("--one-file-system") }
        a += ["--"] + plan.paths  // `--`: a path starting with "-" is a path, not a restic option
        let summary = Locked<BackupSummary?>(nil)
        let r = try await run(a, repo: repo, stored: stored, job: job, onStderr: { line in
            let event = ResticParsing.parseBackupLine(line)
            if case .error = event, let progress = tracker.feed(event) { onProgress(progress) }
        }) { line in
            let parsed = ResticParsing.parseBackupLine(line)
            if case .summary(let s) = parsed { summary.with { $0 = s } }
            if let p = tracker.feed(parsed) { onProgress(p) }
        }
        if job.cancelled { throw CancellationError() }
        // exit 3: snapshot written, but some source files could not be read.
        guard r.status == 0 || (r.status == 3 && summary.with { $0 != nil }) else { throw Self.fail(r, "backup") }
        guard var s = summary.with({ $0 }), dryRun || !s.snapshotId.isEmpty else {
            throw ResticError(message: "Could not verify the new snapshot. Retention skipped.", detail: r.stderr)
        }
        s.incomplete = r.status == 3
        s.stderr = r.stderr
        return s
    }
}
