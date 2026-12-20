import Foundation

public struct ResticError: LocalizedError {
    public let message: String
    /// Full restic stderr when there is more than the short message (kept for the per-run log).
    public let detail: String
    public init(message: String, detail: String = "") { self.message = message; self.detail = detail }
    public var errorDescription: String? { message }
}

public struct ResticResult { public let status: Int32; public let stderr: String }

public final class ResticJob {
    /// The child to terminate on Stop: restic, or a setup command while preflight runs.
    var process: Process?
    public private(set) var cancelled = false
    public init() {}
    public func cancel() { cancelled = true; process?.terminate() }
}

/// All access goes through `with`, under the lock, so it is safe to share across threads.
final class Locked<T>: @unchecked Sendable {
    private var v: T
    private let l = NSLock()
    init(_ v: T) { self.v = v }
    @discardableResult func with<R>(_ f: (inout T) -> R) -> R { l.lock(); defer { l.unlock() }; return f(&v) }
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
    public let id: String
    public let shortId: String
    public let time: Date
    public let paths: [String]
    public let hostname: String
    public let username: String?
    public let tags: [String]?
}

public struct Node: Decodable, Identifiable, Hashable {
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
        mtime = (try? c.decode(String.self, forKey: .mtime)).flatMap(ResticDate.parse)
    }
}

public struct BackupProgress: Equatable, Codable {
    public var percent: Double = 0
    public var filesDone = 0, totalFiles = 0
    public var bytesDone: Int64 = 0, totalBytes: Int64 = 0
    public var secondsRemaining: Double?
    public init() {}
}

public struct BackupSummary: Equatable {
    public var snapshotId = ""
    public var filesNew = 0, filesChanged = 0
    public var dataAdded: Int64 = 0
    public var totalBytesProcessed: Int64 = 0
    public var incomplete = false
    /// Stderr from the restic run (warnings such as unreadable files), for the run log.
    public var stderr = ""
    public init() {}
    public var text: String {
        let f = ByteCountFormatter.string(fromByteCount: dataAdded, countStyle: .file)
        return "\(f) added · \(filesNew) new, \(filesChanged) changed" + (incomplete ? " · some files unreadable" : "")
    }
}

public enum BackupLine { case progress(BackupProgress), summary(BackupSummary), other }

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
            return .progress(p)
        case "summary":
            var s = BackupSummary()
            s.snapshotId = r.snapshotId ?? ""
            s.filesNew = r.filesNew ?? 0; s.filesChanged = r.filesChanged ?? 0
            s.dataAdded = r.dataAdded ?? 0; s.totalBytesProcessed = r.totalBytesProcessed ?? 0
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
                    onStdout: @escaping (String) -> Void = { _ in }) async throws -> ResticResult {
        if job?.cancelled == true { throw CancellationError() }
        let p = Process()
        let base = ProcessInfo.processInfo.environment
        if let broker = broker {
            p.executableURL = broker
            p.arguments = ["restic"] + args  // the runner adds the repository's flags itself
            p.environment = try ResticBroker.request(repo: repo, stored: stored, base: base)
        } else {
            p.executableURL = binary
            p.arguments = repo.flags + args
            if let env = env { p.environment = env } else {
                // Resolving may run a user command (e.g. `op read`), so keep it off the cooperative pool's critical path.
                p.environment = try await Task.detached { try ResticEnv.make(repo: repo, base: base, stored: stored) }.value
            }
        }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        p.standardInput = FileHandle.nullDevice
        job?.process = p
        // Not waitUntilExit: it spins the current thread's run loop, and after the awaits below this task may resume on
        // another cooperative thread than the one that launched restic, so the exit is never seen (a hang). The stream
        // buffers the status, so an exit before we wait is not lost.
        let (exits, exited) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        p.terminationHandler = { exited.yield($0.terminationStatus); exited.finish() }
        try p.run()

        let errTask = Task.detached { () -> String in
            var s = ""
            do {
                for try await line in err.fileHandleForReading.bytes.lines {
                    s += line + "\n"
                    if s.count > 64_000 { s = String(s.suffix(32_000)) }
                }
            } catch {}
            return s
        }
        do { for try await line in out.fileHandleForReading.bytes.lines { onStdout(line) } } catch {}
        let stderr = await errTask.value
        var status: Int32 = -1
        for await s in exits { status = s }
        return ResticResult(status: status, stderr: stderr)
    }

    static func fail(_ r: ResticResult, _ what: String) -> ResticError {
        let tail = String(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(800))
        return ResticError(message: tail.isEmpty ? "restic \(what) exited with status \(r.status)" : tail, detail: r.stderr)
    }

    @discardableResult
    func collect(_ args: [String], repo: Repo, stored: StoredSecrets? = nil, job: ResticJob? = nil) async throws -> String {
        let buf = Locked<[String]>([])
        let r = try await run(args, repo: repo, stored: stored, job: job) { line in buf.with { $0.append(line) } }
        if job?.cancelled == true { throw CancellationError() }
        guard r.status == 0 else { throw Self.fail(r, args.first ?? "") }
        return buf.with { $0.joined(separator: "\n") }
    }

    public func probe(repo: Repo, stored: StoredSecrets? = nil, job: ResticJob? = nil) async -> ProbeResult {
        do {
            let r = try await run(["cat", "config"], repo: repo, stored: stored, job: job)
            if r.status == 0 { return .ok }
            // restic ≥ 0.17: 10 = no repository at that location, 12 = wrong password.
            if r.status == 10 { return .notInitialized }
            if r.status == 12 { return .failed("Wrong password for this repository.") }
            let e = r.stderr
            if e.contains("Is there a repository") || e.contains("unable to open config file") { return .notInitialized }
            return .failed(Self.fail(r, "cat").message)
        } catch { return .failed(error.localizedDescription) }
    }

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

    public func snapshots(repo: Repo, stored: StoredSecrets? = nil) async throws -> [Snapshot] {
        let out = try await collect(["snapshots", "--json"], repo: repo, stored: stored)
        return try Self.decoder.decode([Snapshot].self, from: Data(out.utf8)).sorted { $0.time > $1.time }
    }

    /// Immediate children of `path` inside a snapshot (needs restic >= 0.16).
    public func ls(snapshot: String, path: String, repo: Repo, stored: StoredSecrets? = nil) async throws -> [Node] {
        let out = try await collect(["ls", "--json", snapshot, path], repo: repo, stored: stored)
        let dec = JSONDecoder()
        let norm = { (s: String) in s.count > 1 && s.hasSuffix("/") ? String(s.dropLast()) : s }
        return out.split(separator: "\n")
            .compactMap { try? dec.decode(Node.self, from: Data($0.utf8)) }
            .filter { norm($0.path) != norm(path) }
            .sorted { $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func restore(snapshot: String, includes: [String], target: String, repo: Repo, stored: StoredSecrets? = nil,
                        job: ResticJob? = nil) async throws {
        var a = ["restore", snapshot, "--target", target]
        for i in includes { a += ["--include", i] }
        try await collect(a, repo: repo, stored: stored, job: job)
    }

    /// Scoped to this install's hosts and the plan tag, and grouped by tags only: a hostname change (pre-pin
    /// snapshots under an old name) or a paths edit then stays one retention group instead of splitting off groups
    /// that never age out.
    public func forget(plan: Plan, hosts: [String], repo: Repo, stored: StoredSecrets? = nil, job: ResticJob? = nil) async throws {
        try await collect(Self.forgetArgs(plan: plan, hosts: hosts), repo: repo, stored: stored, job: job)
    }

    public static func forgetArgs(plan: Plan, hosts: [String]) -> [String] {
        var a = ["forget", "--retry-lock", "10m", "--tag", plan.tag, "--group-by", "tags"]
        for h in hosts { a += ["--host", h] }
        return a + ["--prune"] + plan.retention.args
    }

    public func backup(plan: Plan, host: String, repo: Repo, stored: StoredSecrets? = nil, job: ResticJob,
                       onProgress: @escaping (BackupProgress) -> Void) async throws -> BackupSummary {
        var a = ["backup", "--json", "--retry-lock", "10m", "--host", host, "--tag", plan.tag, "--tag", "created-by:macrest"]
        for t in plan.extraTags { a += ["--tag", t] }
        for e in plan.excludes { a += ["--exclude", e] }
        for f in plan.excludeFiles { a += ["--exclude-file", (f as NSString).expandingTildeInPath] }
        if plan.excludeCaches { a.append("--exclude-caches") }
        if plan.oneFileSystem { a.append("--one-file-system") }
        a += plan.paths
        let summary = Locked<BackupSummary?>(nil)
        let r = try await run(a, repo: repo, stored: stored, job: job) { line in
            switch ResticParsing.parseBackupLine(line) {
            case .progress(let p): onProgress(p)
            case .summary(let s): summary.with { $0 = s }
            case .other: break
            }
        }
        if job.cancelled { throw CancellationError() }
        // exit 3: snapshot written, but some source files could not be read.
        guard r.status == 0 || (r.status == 3 && summary.with { $0 != nil }) else { throw Self.fail(r, "backup") }
        var s = summary.with { $0 } ?? BackupSummary()
        s.incomplete = r.status == 3
        s.stderr = r.stderr
        return s
    }
}
