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

    /// Same lookup a `backup.sh` would do; `security` is the Keychain item's trusted reader.
    public static func keychainCommand(service: String, account: String) -> String {
        "/usr/bin/security find-generic-password -s \(shellQuote(service)) -a \(shellQuote(account)) -w"
    }

    public static func resolve(_ source: SecretSource, repoKey: String, slot: String, stored: String?) throws -> String {
        switch source {
        case .none:
            return ""
        case .stored:
            guard let v = stored ?? Keychain.loadValue(account: repoKey + "/" + slot) else {
                throw ResticError(message: "No stored value for “\(slot)”. Edit the backup and enter it.")
            }
            return v
        case .keychain(let service, let account):
            return try Shell.capture(keychainCommand(service: service, account: account))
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

    /// Environment for one restic invocation. The password reaches restic through its own
    /// `RESTIC_PASSWORD_COMMAND` / `RESTIC_PASSWORD_FILE` for referenced sources, so only
    /// macrest-stored passwords ever appear as a plain env value.
    public static func make(repo: Repo, base: [String: String], stored: StoredSecrets? = nil) throws -> [String: String] {
        var env = base
        for k in scrubbed { env.removeValue(forKey: k) }
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        env["RESTIC_REPOSITORY"] = repo.uri
        env["RESTIC_PROGRESS_FPS"] = "2"
        switch repo.password {
        case .none:
            break
        case .stored:
            env["RESTIC_PASSWORD"] = try SecretResolver.resolve(.stored, repoKey: repo.key, slot: "password", stored: stored?.password)
        case .keychain(let service, let account):
            env["RESTIC_PASSWORD_COMMAND"] = SecretResolver.keychainCommand(service: service, account: account)
        case .command(let c):
            env["RESTIC_PASSWORD_COMMAND"] = c
        case .file(let p):
            env["RESTIC_PASSWORD_FILE"] = (p as NSString).expandingTildeInPath
        }
        for (k, src) in repo.env.sorted(by: { $0.key < $1.key }) {
            env[k] = try SecretResolver.resolve(src, repoKey: repo.key, slot: "env/" + k, stored: stored?.env[k])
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
