import Foundation
import Network

/// A failed setup or preflight check: the run couldn't start, and restic never ran (DECISIONS 23).
public struct PreflightError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// User shell commands around a run (setup before preflight, teardown after).
public enum Hook {
    public enum Outcome: Equatable { case ok, failed(Int32, String), timedOut(String), cancelled }

    /// `/bin/sh -c command`, with Homebrew on PATH (launchd agents get only /usr/bin:/bin:/usr/sbin:/sbin) and
    /// MACREST_PLAN / MACREST_REPOSITORY set. Output goes to a temp file, never a pipe: a command that leaves a daemon
    /// behind (anylinuxfs boots a microVM) would hold a pipe open forever. On the deadline: SIGTERM, then SIGKILL.
    /// Registered on `job`, so Stop terminates it.
    public static func run(_ command: String, timeout: TimeInterval, env extra: [String: String] = [:],
                           job: ResticJob? = nil) async -> Outcome {
        if job?.cancelled == true { return .cancelled }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("macrest-hook-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: log) }
        guard let fh = try? FileHandle(forWritingTo: log) else { return .failed(-1, "cannot create a log file for the command") }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        for (k, v) in extra { env[k] = v }
        p.environment = env
        p.standardOutput = fh; p.standardError = fh; p.standardInput = FileHandle.nullDevice
        job?.process = p

        enum End { case exited(Int32), timedOut, launchFailed(String) }
        let end: End = await withCheckedContinuation { (cont: CheckedContinuation<End, Never>) in
            let done = Locked(false)
            @Sendable func finish(_ e: End) {
                if done.with({ d -> Bool in defer { d = true }; return d }) { return }
                cont.resume(returning: e)
            }
            p.terminationHandler = { finish(.exited($0.terminationStatus)) }
            do { try p.run() } catch { return finish(.launchFailed(error.localizedDescription)) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard p.isRunning else { return }
                p.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                    if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                }
                finish(.timedOut)
            }
        }
        try? fh.close()
        let output = tail(log)
        if job?.cancelled == true { return .cancelled }
        switch end {
        case .exited(0): return .ok
        case .exited(let code): return .failed(code, output)
        case .timedOut: return .timedOut(output)
        case .launchFailed(let why): return .failed(-1, why)
        }
    }

    /// The last non-empty lines of the command's output, short enough for a status line.
    static func tail(_ url: URL, limit: Int = 300) -> String {
        let text = String(decoding: (try? Data(contentsOf: url)) ?? Data(), as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let t = lines.suffix(3).joined(separator: " · ")
        return t.count > limit ? "…" + String(t.suffix(limit)) : t
    }

    static func env(for repo: Repo, planID: String?) -> [String: String] {
        var e = ["MACREST_REPOSITORY": repo.uri, "MACREST_REPOSITORY_NAME": repo.displayName]
        if let p = planID { e["MACREST_PLAN"] = p }
        return e
    }
}

/// Where a repository URI connects to, for a reachability check before restic starts.
public enum Endpoint {
    public struct Target: Equatable, Sendable { public let host: String; public let port: Int }

    /// nil for local paths and for backends with no fixed host to reach (b2, gs, azure, rclone, swift):
    /// `restic cat config` covers those.
    public static func of(_ uri: String) -> Target? {
        func url(_ s: String, defaultPort: (String) -> Int) -> Target? {
            guard let u = URL(string: s), let h = u.host, !h.isEmpty else { return nil }
            return Target(host: h, port: u.port ?? defaultPort(u.scheme ?? ""))
        }
        if uri.hasPrefix("sftp://") { return url(uri) { _ in 22 } }
        if uri.hasPrefix("sftp:") {  // sftp:[user@]host:/path
            let rest = uri.dropFirst("sftp:".count)
            guard let hostPart = rest.split(separator: ":", maxSplits: 1).first else { return nil }
            let host = hostPart.split(separator: "@").last.map(String.init) ?? ""
            return host.isEmpty ? nil : Target(host: host, port: 22)
        }
        if uri.hasPrefix("rest:") { return url(String(uri.dropFirst("rest:".count))) { $0 == "https" ? 443 : 80 } }
        if uri.hasPrefix("s3:") {  // s3:https://host[:port]/bucket, or s3:host/bucket (https)
            var rest = String(uri.dropFirst("s3:".count))
            if !rest.contains("://") { rest = "https://" + rest }
            return url(rest) { $0 == "http" ? 80 : 443 }
        }
        return nil
    }

    static func describe(_ e: NWError) -> String {
        switch e {
        case .posix(let code): return String(cString: strerror(code.rawValue)).lowercased()
        case .dns: return "host not found"
        case .tls: return "TLS error"
        default: return e.debugDescription
        }
    }

    /// What to probe for a repository, or nil to leave it to `restic cat config`. For sftp the host may be an
    /// ~/.ssh/config alias, so it is resolved with `ssh -G` (evaluates config, no network); a proxied host
    /// (ProxyJump / ProxyCommand) or custom `sftp.` flags can't be probed directly, so they are skipped.
    public static func target(for repo: Repo, sshConfig: String? = nil) -> Target? {
        guard let t = of(repo.uri) else { return nil }
        guard repo.uri.hasPrefix("sftp:") else { return t }
        if repo.flags.contains(where: { $0.contains("sftp.") }) { return nil }
        let explicitPort = repo.uri.hasPrefix("sftp://") && URL(string: repo.uri)?.port != nil
        var cmd = "/usr/bin/ssh -G"
        if let f = sshConfig { cmd += " -F " + SecretResolver.shellQuote(f) }
        cmd += " " + SecretResolver.shellQuote(t.host)
        guard let out = try? Shell.capture(cmd, timeout: 5), let r = parseSSHConfig(out) else { return t }
        if r.proxied { return nil }
        return Target(host: r.host, port: explicitPort ? t.port : r.port)
    }

    /// The effective host, port and whether it is proxied, from `ssh -G` output.
    public static func parseSSHConfig(_ text: String) -> (host: String, port: Int, proxied: Bool)? {
        var host: String?, port = 22, proxied = false
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0].lowercased() {
            case "hostname": host = parts[1]
            case "port": port = Int(parts[1]) ?? 22
            case "proxyjump", "proxycommand": if parts[1] != "none" { proxied = true }
            default: break
            }
        }
        return host.map { ($0, port, proxied) }
    }

    /// TCP connect with a deadline. nil when it connected.
    public static func problem(_ t: Target, timeout: TimeInterval = 10) async -> String? {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: t.port)) else { return "Invalid port \(t.port)" }
        let conn = NWConnection(host: NWEndpoint.Host(t.host), port: port, using: .tcp)
        let q = DispatchQueue(label: "macrest.endpoint")
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let done = Locked(false)
            @Sendable func finish(_ r: String?) {
                if done.with({ d -> Bool in defer { d = true }; return d }) { return }
                conn.cancel()
                cont.resume(returning: r)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(nil)
                case .failed(let e), .waiting(let e): finish("\(t.host):\(t.port) is not reachable (\(describe(e)))")
                default: break
                }
            }
            conn.start(queue: q)
            q.asyncAfter(deadline: .now() + timeout) {
                finish("\(t.host):\(t.port) did not answer within \(Int(timeout))s")
            }
        }
    }
}

/// The preflight half of the preamble (DECISIONS 23): setup, then checks that confirm it worked. A problem here
/// means the run couldn't start. Invalid configuration is checked before this and stays a hard failure.
@MainActor
public enum Preflight {
    public enum Step: String, CaseIterable {
        case setup = "running setup"
        case destination = "checking destination"
        case endpoint = "reaching server"
        case repository = "opening repository"
        case sources = "reading sources"
        public var label: String { "Preflight · " + rawValue }
    }

    /// Runs the plan's setup command, if any. Throws PreflightError, or CancellationError on Stop.
    public static func setup(_ repo: Repo, planID: String? = nil, job: ResticJob? = nil) async throws {
        let cmd = repo.setupCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        switch await Hook.run(cmd, timeout: repo.setupTimeout, env: Hook.env(for: repo, planID: planID), job: job) {
        case .ok: return
        case .cancelled: throw CancellationError()
        case .failed(let code, let out):
            throw PreflightError("Setup failed (exit \(code))" + (out.isEmpty ? "" : ": \(out)"))
        case .timedOut(let out):
            throw PreflightError("Setup did not finish within \(Int(repo.setupTimeout))s" + (out.isEmpty ? "" : ": \(out)"))
        }
    }

    /// Runs the plan's teardown command, if any, whatever the outcome. Returns a note when it failed.
    public static func teardown(_ repo: Repo, planID: String? = nil) async -> String? {
        let cmd = repo.teardownCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return nil }
        switch await Hook.run(cmd, timeout: max(30, repo.setupTimeout), env: Hook.env(for: repo, planID: planID)) {
        case .ok, .cancelled: return nil
        case .failed(let code, let out): return "teardown failed (exit \(code))" + (out.isEmpty ? "" : ": \(out)")
        case .timedOut: return "teardown timed out"
        }
    }

    /// The checks after setup, in order; the first problem stops them. `step` reports progress. Sources are checked
    /// only in the runner (`includeSources`): Full Disk Access belongs to macrest-run, so the app's answer would differ.
    public static func checks(_ plan: Plan, restic: Restic, stored: StoredSecrets? = nil, job: ResticJob? = nil,
                              includeSources: Bool = true, step: (Step) -> Void = { _ in }) async -> String? {
        step(.destination)
        if let p = await Preconditions.destinationProblem(plan.repo) { return p }
        if let t = Endpoint.target(for: plan.repo) {
            step(.endpoint)
            if let p = await Endpoint.problem(t) { return p }
        }
        if job?.cancelled == true { return nil }
        step(.repository)
        switch await restic.probe(repo: plan.repo, stored: stored, job: job) {
        case .ok: break
        case .notInitialized: return "No repository at \(plan.repo.uri) (it needs initializing)"
        case .failed(let m): return job?.cancelled == true ? nil : "Cannot open the repository: " + firstLine(m)
        }
        if includeSources && !plan.restoreOnly {
            step(.sources)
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

/// Setup and teardown shared by every run that uses one repository (DECISIONS 25). Kernel file locks, not a counter,
/// so a crashed run can never leave the count wrong:
/// - `run/repo-<key>.users`: each user holds a shared lock on it for as long as it uses the repository;
/// - `run/repo-<key>.hook`: an exclusive lock around each decision (and around setup or teardown itself).
/// The first user (no other shared lock) runs setup; the last one to leave runs teardown.
@MainActor
public final class RepoUse {
    public let repo: Repo
    private var usersFD: Int32
    private init(repo: Repo, usersFD: Int32) { self.repo = repo; self.usersFD = usersFD }

    static func path(_ repo: Repo, _ ext: String) -> String { AppPaths.runDir.appendingPathComponent("repo-\(repo.key).\(ext)").path }

    /// Waits (without blocking the main actor) for an exclusive lock on `fd`.
    private static func lockEx(_ fd: Int32, within seconds: TimeInterval, job: ResticJob?) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if job?.cancelled == true { throw CancellationError() }
            if Date() > deadline { throw PreflightError("Another run is still setting up or tearing down this repository") }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Joins the repository's users, running setup first if nobody else is using it. Throws PreflightError (setup
    /// failed: teardown has already run to clean up) or CancellationError (Stop during setup).
    public static func acquire(_ repo: Repo, planID: String?, job: ResticJob? = nil) async throws -> RepoUse {
        let hook = open(path(repo, "hook"), O_CREAT | O_RDWR, 0o600)
        guard hook >= 0 else { throw PreflightError("Cannot open the repository's lock file") }
        defer { flock(hook, LOCK_UN); close(hook) }
        try await lockEx(hook, within: repo.setupTimeout + 60, job: job)
        let users = open(path(repo, "users"), O_CREAT | O_RDWR, 0o600)
        guard users >= 0 else { throw PreflightError("Cannot open the repository's lock file") }
        let alone = flock(users, LOCK_EX | LOCK_NB) == 0
        if alone {
            flock(users, LOCK_UN)
            do { try await Preflight.setup(repo, planID: planID, job: job) } catch {
                _ = await Preflight.teardown(repo, planID: planID)
                close(users)
                throw error
            }
        }
        flock(users, LOCK_SH)  // never waits: exclusive attempts only happen under the hook lock we hold
        return RepoUse(repo: repo, usersFD: users)
    }

    /// Leaves; the last user runs teardown. Returns a note when teardown failed.
    public func release(planID: String?) async -> String? {
        guard usersFD >= 0 else { return nil }
        let hook = open(Self.path(repo, "hook"), O_CREAT | O_RDWR, 0o600)
        defer { if hook >= 0 { flock(hook, LOCK_UN); close(hook) } }
        if hook >= 0 { try? await Self.lockEx(hook, within: repo.setupTimeout + 60, job: nil) }
        flock(usersFD, LOCK_UN); close(usersFD); usersFD = -1
        let probe = open(Self.path(repo, "users"), O_CREAT | O_RDWR, 0o600)
        guard probe >= 0 else { return nil }
        defer { close(probe) }
        guard flock(probe, LOCK_EX | LOCK_NB) == 0 else { return nil }  // someone is still using it
        flock(probe, LOCK_UN)
        return await Preflight.teardown(repo, planID: planID)
    }

    deinit { if usersFD >= 0 { close(usersFD) } }  // the kernel drops the shared lock with the descriptor
}
