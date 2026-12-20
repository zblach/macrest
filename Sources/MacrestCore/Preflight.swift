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

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        for (k, v) in extra { env[k] = v }
        // Own process group: on timeout or Stop the whole tree goes (a hung mount helper and its children), while a
        // daemon left behind by a command that finished normally is left alone.
        let sp: SpawnedProcess
        do {
            sp = try SpawnedProcess.launch("/bin/sh", ["-c", command], env: env, disclaimResponsibility: false,
                                           newProcessGroup: true, outputFile: log.path)
        } catch { return .failed(-1, error.localizedDescription) }
        job?.spawned = sp
        job?.stopGrace = 2
        if job?.cancelled == true { sp.stop(grace: 2) }
        defer { job?.stopGrace = 10 }

        enum End { case exited(Int32), timedOut }
        let end: End = await withCheckedContinuation { (cont: CheckedContinuation<End, Never>) in
            let done = Locked(false)
            @Sendable func finish(_ e: End) {
                if done.with({ d -> Bool in defer { d = true }; return d }) { return }
                cont.resume(returning: e)
            }
            Task { finish(.exited(await sp.wait())) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard !sp.hasExited else { return }
                sp.stop(grace: 2)
                finish(.timedOut)
            }
        }
        let output = tail(log)
        if job?.cancelled == true { return .cancelled }
        switch end {
        case .exited(0): return .ok
        case .exited(let code): return .failed(code, output)
        case .timedOut: return .timedOut(output)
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
        case parent = "finding the previous snapshot"
        case retention = "applying retention"
        case teardown = "running teardown"
        case headsUp = "looking for sparse files and other volumes"
        case churn = "estimating changes since the last run"
        public var label: String {
            switch self {
            case .parent: return "Finding the previous snapshot"
            case .retention: return "Applying retention (forget)"
            case .teardown: return "Teardown"
            case .churn: return "Estimating changes since the last run"
            default: return "Preflight · " + rawValue
            }
        }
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
                              includeSources: Bool = true, interactive: Bool = false, step: (Step) -> Void = { _ in }) async -> String? {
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
                        let p = plan.paths.first { Privacy.need($0) == .fullDiskAccess } ?? plan.paths[0]
                        return "\(Privacy.fullDiskAccessHint) to read \(p). Add it in System Settings › Privacy & Security › Full Disk Access."
                    }
                    if interactive {
                        // Opening each folder now shows macOS's one prompt, attributed to macrest-run, while someone watches.
                        for folder in req.folders {
                            let paths = plan.paths.filter { Privacy.need($0) == .folder(folder) }
                            let ok = sourceProblem(paths) == nil
                            Privacy.recordFolder(folder, ok: ok)
                            if !ok { return Privacy.folderHint([folder]) + ". Allow it in System Settings › Privacy & Security › Files & Folders." }
                        }
                    } else {
                        let granted = Privacy.grants(History.events(type: "privacy")).folders
                        let missing = req.folders.filter { !granted.contains($0) }
                        if !missing.isEmpty {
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
        for e in events {
            guard let d = (try? JSONSerialization.jsonObject(with: Data(e.payload.utf8))) as? [String: Any] else { continue }
            if let f = d["full_disk_access"] as? Bool { g.fullDiskAccess = f }
            if let folder = d["folder"] as? String, let ok = d["ok"] as? Bool {
                if ok { g.folders.insert(folder) } else { g.folders.remove(folder) }
            }
        }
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
/// and Keychain access it makes is macrest-run's own. Secrets are read once; setup and teardown are shared (25).
@MainActor
public enum RepositoryTest {
    public enum Result: Equatable {
        /// `total`: every snapshot in the repository, whoever made it; nil with `listError` when listing failed.
        case existing(total: Int?, hosts: Int, listError: String?)
        case empty
        case failed(String)
    }

    public static func run(_ repo: Repo, stored: StoredSecrets?, config: Config, step: (Preflight.Step) -> Void) async -> Result {
        guard let bin = Restic.locate(override: config.resticPath) else { return .failed("restic not found") }
        if repo.hasHooks { step(.setup) }
        let use: RepoUse
        do { use = try await RepoUse.acquire(repo, planID: nil) } catch { return .failed(error.localizedDescription) }
        var result = await check(repo, stored: stored, config: config, bin: bin, step: step)
        if let note = await use.release(planID: nil), case .existing = result { result = .failed("Connected, but " + note) }
        return result
    }

    private static func check(_ repo: Repo, stored: StoredSecrets?, config: Config, bin: URL, step: (Preflight.Step) -> Void) async -> Result {
        step(.destination)
        if let p = await Preconditions.destinationProblem(repo) { return .failed(p) }
        if let t = Endpoint.target(for: repo) {
            step(.endpoint)
            if let p = await Endpoint.problem(t) { return .failed(p) }
        }
        // macrest's own stored values only for a saved repository with the same location and flags (24).
        let saved = config.repositories.contains { $0.key == repo.key && $0.flags == repo.flags }
        let env: [String: String]
        do { env = try ResticEnv.make(repo: repo, base: ProcessInfo.processInfo.environment, stored: stored, readSlots: saved) } catch {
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

    /// One line for the app to parse (tab-separated; a message is always last).
    nonisolated public static func encode(_ r: Result) -> String {
        switch r {
        case .existing(let n, let h, let e): return "RESULT\texisting\t\(n.map(String.init) ?? "")\t\(h)\t\(e ?? "")"
        case .empty: return "RESULT\tempty"
        case .failed(let m): return "RESULT\tfailed\t" + m.replacingOccurrences(of: "\n", with: " ")
        }
    }

    nonisolated public static func decode(_ line: String) -> Result? {
        let f = line.components(separatedBy: "\t")
        guard f.count >= 2, f[0] == "RESULT" else { return nil }
        switch f[1] {
        case "existing" where f.count >= 5:
            return .existing(total: Int(f[2]), hosts: Int(f[3]) ?? 0, listError: f[4].isEmpty ? nil : f[4...].joined(separator: "\t"))
        case "empty": return .empty
        case "failed": return .failed(f.dropFirst(2).joined(separator: "\t"))
        default: return nil
        }
    }

    /// `macrest-run init-repo -`: creates the repository with its setup run first. nil on success.
    public static func initialize(_ repo: Repo, stored: StoredSecrets?, config: Config) async -> String? {
        guard let bin = Restic.locate(override: config.resticPath) else { return "restic not found" }
        let use: RepoUse
        do { use = try await RepoUse.acquire(repo, planID: nil) } catch { return error.localizedDescription }
        let saved = config.repositories.contains { $0.key == repo.key && $0.flags == repo.flags }
        var problem: String?
        do {
            let env = try ResticEnv.make(repo: repo, base: ProcessInfo.processInfo.environment, stored: stored, readSlots: saved)
            try await Restic(binary: bin, env: env).initRepo(repo: repo)
        } catch { problem = error.localizedDescription }
        _ = await use.release(planID: nil)
        return problem
    }
}

/// Things worth knowing before a backup that don't stop it (DECISIONS 30): sparse disk images restic will read in
/// full, and other volumes inside a source when "stay on the source's volume" is off. Found with a bounded walk that
/// honours the plan's excludes, so a huge home folder can't stall preflight.
public enum HeadsUp {
    public struct Item: Equatable {
        public enum Kind: String { case sparse, mount }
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

    /// One line per item for the app (`macrest-run preflight -`): HEADSUP <kind> <logical> <onDisk> <path>.
    public static func encode(_ i: Item) -> String { "HEADSUP\t\(i.kind.rawValue)\t\(i.logical)\t\(i.onDisk)\t\(i.path)" }
    public static func decode(_ line: String) -> Item? {
        let f = line.components(separatedBy: "\t")
        guard f.count >= 5, f[0] == "HEADSUP", let k = Item.Kind(rawValue: f[1]), let l = Int64(f[2]), let d = Int64(f[3]) else { return nil }
        return Item(kind: k, path: f[4...].joined(separator: "\t"), logical: l, onDisk: d)
    }
}
