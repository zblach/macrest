import Foundation

public enum Shell {
    /// Runs `/bin/sh -c` and returns stdout without the trailing newline. Killed after `timeout`.
    public static func capture(_ command: String, timeout: TimeInterval = 60) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let timedOut = Locked(false)
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            if p.isRunning { timedOut.with { $0 = true }; p.terminate() }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if timedOut.with({ $0 }) { throw ResticError(message: "Secret command timed out after \(Int(timeout))s.") }
        guard p.terminationStatus == 0 else {
            throw ResticError(message: "Secret command failed (exit \(p.terminationStatus)): \(command.prefix(60))")
        }
        var s = String(decoding: data, as: UTF8.self)
        while s.hasSuffix("\n") || s.hasSuffix("\r") { s.removeLast() }
        return s
    }
}

public enum SecretResolver {
    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }


    public static func resolve(_ source: SecretSource, repoKey: String, slot: String, stored: String?, readSlots: Bool = true) throws -> String {
        switch source {
        case .none:
            return ""
        case .stored:
            if stored == nil && !readSlots { throw ResticError(message: "Type the value for “\(slot)”, or save the repository first.") }
            guard let v = stored ?? Keychain.loadValue(account: repoKey + "/" + slot) else {
                throw ResticError(message: "No stored value for “\(slot)”. Edit the backup and enter it.")
            }
            return v
        case .keychain(let service, let account):
            // Read in-process, so the Keychain prompt names macrest-run and "Always Allow" trusts only that signed
            // binary (never the `security` tool, which would then open the item to any process that runs it).
            guard let v = Keychain.readItem(service: service, account: account) else {
                throw ResticError(message: "Keychain item “\(service)” (account “\(account)”) not found, or access was denied.")
            }
            return v
        case .command(let c):
            return try Shell.capture(c)
        case .file(let path):
            let p = (path as NSString).expandingTildeInPath
            guard let t = try? String(contentsOfFile: p, encoding: .utf8) else {
                throw ResticError(message: "Cannot read secret file \(path)")
            }
            return t.trimmingCharacters(in: .newlines)
        }
    }
}

public enum ResticEnv {
    static let scrubbed = ["RESTIC_PASSWORD", "RESTIC_PASSWORD_FILE", "RESTIC_PASSWORD_COMMAND",
                           "RESTIC_REPOSITORY", "RESTIC_REPOSITORY_FILE"]

    /// Environment for restic, with every secret resolved here, once: a Keychain item or a password command is read
    /// a single time and handed to restic as `RESTIC_PASSWORD` in its environment (never argv, never a file), so one
    /// run that calls restic several times (preflight `cat config`, backup, forget) asks the Keychain or 1Password
    /// once. Only macrest-run does this; the app goes through it (ResticBroker). A password *file* stays a file
    /// path for restic to read. Nothing is cached beyond the one run.
    public static func make(repo: Repo, base: [String: String], stored: StoredSecrets? = nil, readSlots: Bool = true) throws -> [String: String] {
        var env = base
        for k in scrubbed { env.removeValue(forKey: k) }
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        env["RESTIC_REPOSITORY"] = repo.uri
        env["RESTIC_PROGRESS_FPS"] = "2"
        switch repo.password {
        case .none:
            break
        case .stored:
            env["RESTIC_PASSWORD"] = try SecretResolver.resolve(.stored, repoKey: repo.key, slot: "password", stored: stored?.password, readSlots: readSlots)
        case .keychain, .command:
            env["RESTIC_PASSWORD"] = try SecretResolver.resolve(repo.password, repoKey: repo.key, slot: "password", stored: nil)
        case .file(let p):
            env["RESTIC_PASSWORD_FILE"] = (p as NSString).expandingTildeInPath
        }
        for (k, src) in repo.env.sorted(by: { $0.key < $1.key }) {
            env[k] = try SecretResolver.resolve(src, repoKey: repo.key, slot: "env/" + k, stored: stored?.env[k], readSlots: readSlots)
        }
        return env
    }
}

/// Text form of a repo's environment, one `KEY=value` per line. A plain value is stored in macrest's
/// Keychain item; `$keychain(service,account)`, `$cmd(command)` and `$file(path)` reference external sources.
public enum EnvSpec {
    public static func parse(_ text: String) -> (sources: [String: SecretSource], stored: [String: String]) {
        var sources: [String: SecretSource] = [:], stored: [String: String] = [:]
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            func inner(_ prefix: String) -> String? {
                guard val.hasPrefix(prefix + "("), val.hasSuffix(")") else { return nil }
                return String(val.dropFirst(prefix.count + 1).dropLast())
            }
            if let i = inner("$keychain") {
                let parts = i.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2 { sources[key] = .keychain(service: parts[0], account: parts[1]); continue }
            }
            if let c = inner("$cmd") { sources[key] = .command(c); continue }
            if let f = inner("$file") { sources[key] = .file(f); continue }
            sources[key] = .stored
            stored[key] = val
        }
        return (sources, stored)
    }

    public static func format(sources: [String: SecretSource], stored: [String: String]) -> String {
        sources.sorted { $0.key < $1.key }.map { k, v in
            switch v {
            case .stored: return "\(k)=\(stored[k] ?? "")"
            case .keychain(let s, let a): return "\(k)=$keychain(\(s),\(a))"
            case .command(let c): return "\(k)=$cmd(\(c))"
            case .file(let f): return "\(k)=$file(\(f))"
            case .none: return "\(k)="
            }
        }.joined(separator: "\n")
    }
}

/// `macrest-run restic <args>`: the app's way to run restic without reading a secret itself. The app passes the
/// repository (and any values typed into the editor) in the environment; the runner resolves the secrets and execs
/// restic in its own place, so output, exit status and signals pass straight through.
/// The request can't be turned into a way to pull macrest's stored secrets out: the runner picks the restic binary
/// itself, refuses arguments that set options, the repository or the password, and reads its own Keychain slots only
/// for a repository saved in the config with the same location and flags.
public enum ResticBroker {
    static let repoKey = "MACREST_REPO_JSON", storedKey = "MACREST_STORED_JSON"
    static let refused = ["-o", "--option", "-r", "--repo", "--repository-file", "-p", "--password-file", "--password-command"]

    /// The environment the app gives the runner.
    public static func request(repo: Repo, stored: StoredSecrets?, base: [String: String]) throws -> [String: String] {
        var env = base
        for k in ResticEnv.scrubbed { env.removeValue(forKey: k) }
        env[repoKey] = String(decoding: try JSONEncoder().encode(repo), as: UTF8.self)
        if let s = stored { env[storedKey] = String(decoding: try JSONEncoder().encode(s), as: UTF8.self) }
        return env
    }

    /// The repository (and typed values) the app sent, for the runner's `test-repo` and `init-repo`.
    public static func requested(_ environment: [String: String]) -> (Repo, StoredSecrets?)? {
        guard let rj = environment[repoKey], let repo = try? JSONDecoder().decode(Repo.self, from: Data(rj.utf8)) else { return nil }
        return (repo, environment[storedKey].flatMap { try? JSONDecoder().decode(StoredSecrets.self, from: Data($0.utf8)) })
    }

    /// In the runner: the restic binary, argv and environment (secrets resolved, request keys removed).
    public static func prepare(args: [String], environment: [String: String], config: Config = ConfigStore.load()) throws
        -> (binary: String, argv: [String], env: [String: String]) {
        guard let rj = environment[repoKey], let repo = try? JSONDecoder().decode(Repo.self, from: Data(rj.utf8)) else {
            throw ResticError(message: "macrest-run restic: no repository given")
        }
        if let bad = args.first(where: { a in refused.contains { a == $0 || a.hasPrefix($0 + "=") || ($0 == "-o" && a.hasPrefix("-o")) } }) {
            throw ResticError(message: "macrest-run restic: \(bad) is not allowed here")
        }
        let stored = environment[storedKey].flatMap { try? JSONDecoder().decode(StoredSecrets.self, from: Data($0.utf8)) }
        guard let bin = Restic.locate(override: config.resticPath)?.path else { throw ResticError(message: "restic not found") }
        let saved = config.repositories.contains { $0.key == repo.key && $0.flags == repo.flags }
        var base = environment
        for k in [repoKey, storedKey] { base.removeValue(forKey: k) }
        let env = try ResticEnv.make(repo: repo, base: base, stored: stored, readSlots: saved)
        return (bin, [bin] + repo.flags + args, env)
    }

    /// Replaces this process with restic. Only returns by exiting on error.
    public static func exec(args: [String]) -> Never {
        do {
            let (bin, argv, env) = try prepare(args: args, environment: ProcessInfo.processInfo.environment)
            let cArgv = argv.map { strdup($0) } + [nil]
            let cEnv = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
            execve(bin, cArgv, cEnv)
            FileHandle.standardError.write(Data("macrest-run restic: cannot run \(bin): \(String(cString: strerror(errno)))\n".utf8))
            exit(127)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}

/// `macrest-run secret set|delete <account>`: macrest's own Keychain slots are written by the runner, so it is the
/// item's trusted app and reads them at backup time without a prompt. The value arrives on stdin, never in argv.
public enum SecretSlots {
    public static func main(_ args: [String]) -> Int32 {
        guard args.count == 2 else { return 64 }
        switch args[0] {
        case "set":
            let s = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            do { try Keychain.saveValue(s, account: args[1]); return 0 } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); return 1
            }
        case "delete":
            Keychain.deleteValue(account: args[1]); return 0
        default:
            return 64
        }
    }
}
