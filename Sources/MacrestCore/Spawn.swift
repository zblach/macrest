import Foundation
import Darwin

/// A child process that is its own "responsible process" for macOS privacy (TCC). Started from the app with
/// `Process`, macrest-run would be attributed to the app: prompts would say "macrest would like to access…" and the
/// grant would attach to the app, not to macrest-run, which is what launchd starts for scheduled backups. Disclaiming
/// responsibility makes macrest-run answer for itself, so one Full Disk Access grant covers Test, restore and every
/// scheduled run (DECISIONS 28).
public final class SpawnedProcess: @unchecked Sendable {  // immutable fields + a lock
    public let pid: pid_t
    /// Read ends of the child's stdout and stderr.
    public let stdout: FileHandle
    public let stderr: FileHandle
    private let exitStream: AsyncStream<Int32>
    /// Started as the leader of its own process group: stop() then reaches its children too (restic's ssh/rclone).
    public let ownGroup: Bool
    private let exited = Locked(false)
    private let code = Locked<Int32?>(nil)
    private let exitSignal = DispatchSemaphore(value: 0)

    private init(pid: pid_t, stdout: FileHandle, stderr: FileHandle, exits: AsyncStream<Int32>, ownGroup: Bool) {
        self.pid = pid; self.stdout = stdout; self.stderr = stderr; self.exitStream = exits; self.ownGroup = ownGroup
    }

    private typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
    /// `responsibility_spawnattrs_setdisclaim` (libsystem, not in the public headers), looked up at run time.
    private static let disclaim: Disclaim? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") else { return nil }
        return unsafeBitCast(sym, to: Disclaim.self)
    }()
    public static var canDisclaim: Bool { disclaim != nil }

    /// Starts `path` with `args` and `env`; stdin is /dev/null unless `input` is given (written, then closed).
    /// `outputFile`: stdout and stderr go to this file instead of pipes (for commands that may leave a daemon
    /// holding them open). `newProcessGroup`: make the child a group leader, so stop() can signal the whole tree.
    public static func launch(_ path: String, _ args: [String], env: [String: String], input: Data? = nil,
                              disclaimResponsibility: Bool = true, newProcessGroup: Bool = false,
                              outputFile: String? = nil) throws -> SpawnedProcess {
        let out = Pipe(), err = Pipe(), inp = Pipe()
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if input != nil {
            posix_spawn_file_actions_adddup2(&actions, inp.fileHandleForReading.fileDescriptor, 0)
        } else {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        if let f = outputFile {
            posix_spawn_file_actions_addopen(&actions, 1, f, O_WRONLY | O_CREAT | O_APPEND, 0o600)
            posix_spawn_file_actions_adddup2(&actions, 1, 2)
        } else {
            posix_spawn_file_actions_adddup2(&actions, out.fileHandleForWriting.fileDescriptor, 1)
            posix_spawn_file_actions_adddup2(&actions, err.fileHandleForWriting.fileDescriptor, 2)
        }

        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        // Only 0, 1 and 2 reach the child: no inherited descriptors (pipes, locks) leak into it.
        // A clean signal state: the spawning (dispatch) thread may block or ignore signals, and the child would inherit
        // that, ignoring Stop's SIGINT until SIGKILL.
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none); sigfillset(&all)
        posix_spawnattr_setsigmask(&attrs, &none)
        posix_spawnattr_setsigdefault(&attrs, &all)
        var flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        if newProcessGroup { flags |= Int16(POSIX_SPAWN_SETPGROUP); posix_spawnattr_setpgroup(&attrs, 0) }
        posix_spawnattr_setflags(&attrs, flags)
        if disclaimResponsibility, let d = disclaim { _ = d(&attrs, 1) }

        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &actions, &attrs, argv, envp)
        try? out.fileHandleForWriting.close(); try? err.fileHandleForWriting.close(); try? inp.fileHandleForReading.close()
        guard rc == 0 else {
            try? inp.fileHandleForWriting.close()
            throw ResticError(message: "Could not start \((path as NSString).lastPathComponent): \(String(cString: strerror(rc)))")
        }
        if let data = input {
            let w = inp.fileHandleForWriting
            DispatchQueue.global().async { w.write(data); try? w.close() }
        } else {
            try? inp.fileHandleForWriting.close()
        }
        let (exits, cont) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let sp = SpawnedProcess(pid: pid, stdout: out.fileHandleForReading, stderr: err.fileHandleForReading, exits: exits,
                                ownGroup: newProcessGroup)
        DispatchQueue.global().async { [exited = sp.exited, saved = sp.code, signal = sp.exitSignal] in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
            saved.with { $0 = code }
            exited.with { $0 = true }
            signal.signal()
            cont.yield(code); cont.finish()
        }
        return sp
    }

    public var hasExited: Bool { exited.with { $0 } }

    /// Stop: SIGINT first (restic finishes cleanly and removes its lock), SIGTERM after `grace`, SIGKILL after twice
    /// that. Sent to the whole process group when the child leads one, so nothing it started survives; the group is
    /// signalled even after the leader exits, which catches children it left behind.
    public func stop(grace: TimeInterval = 10) {
        let target: pid_t = ownGroup ? -pid : pid
        kill(target, SIGINT)
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) { [weak self] in
            guard let self = self else { return }
            if !self.hasExited || self.ownGroup { kill(target, SIGTERM) }
            DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
                if !self.hasExited || self.ownGroup { kill(target, SIGKILL) }
            }
        }
    }

    public func terminate() { stop() }

    /// Blocks until the child exits or `timeout` passes; nil on timeout. For synchronous callers that must not depend on
    /// the cooperative pool (a Task could starve behind the blocked thread).
    public func waitSync(timeout: TimeInterval) -> Int32? {
        guard exitSignal.wait(timeout: .now() + timeout) == .success else { return nil }
        exitSignal.signal()  // later calls return at once
        return code.with { $0 }
    }

    public struct Captured: Sendable {
        public let status: Int32
        public let stdout: Data
        public let timedOut: Bool
    }

    /// The one way macrest runs a short helper to completion (`/bin/sh -c` secret commands, `ssh -G`, `df`,
    /// `restic version`, `launchctl`). Own process group, so the deadline takes the whole tree: killing only the leader
    /// would leave a grandchild holding stdout and the read would never end. stderr is drained and dropped. Output is
    /// capped at `limit` bytes. On timeout it returns without waiting for the pipes (a process stuck in the kernel on a
    /// dead mount can't be killed, and nothing should wait on it).
    public static func capture(_ path: String, _ args: [String],
                               env: [String: String] = ProcessInfo.processInfo.environment,
                               timeout: TimeInterval, limit: Int = 4 << 20) throws -> Captured {
        let sp = try launch(path, args, env: env, disclaimResponsibility: false, newProcessGroup: true)
        let out = Locked(Data())
        let drained = DispatchSemaphore(value: 0)
        for (handle, keep) in [(sp.stdout, true), (sp.stderr, false)] {
            Thread.detachNewThread {
                let fd = handle.fileDescriptor
                var buf = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 65536) }
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                    if keep { out.with { d in if d.count < limit { d.append(contentsOf: buf[0..<min(n, limit - d.count)]) } } }
                }
                withExtendedLifetime(sp) {}  // keeps the fd open until this read ends (no reuse under us)
                drained.signal()
            }
        }
        guard let status = sp.waitSync(timeout: timeout) else {
            sp.stop(grace: 1)
            return Captured(status: -1, stdout: out.with { $0 }, timedOut: true)
        }
        // After a normal exit the pipes close at once, unless a daemon it left behind still holds them: don't wait long.
        _ = drained.wait(timeout: .now() + 2); _ = drained.wait(timeout: .now() + 2)
        return Captured(status: status, stdout: out.with { $0 }, timedOut: false)
    }

    /// The exit status (128 + signal when killed). Call once.
    public func wait() async -> Int32 {
        var code: Int32 = -1
        for await c in exitStream { code = c }
        return code
    }
}

/// Reads a pipe line by line on its own thread. Not `FileHandle.bytes`: Foundation runs every AsyncBytes reader in a
/// process on one serial queue, so a reader blocked on a quiet stream (restic's stderr in JSON mode) starves the
/// other (its stdout); restic then blocks on a full pipe and progress freezes until it exits (DECISIONS 30).
public enum PipeLines {
    /// Calls `onLine` for each line (without the newline) until EOF. Returns when the stream ends.
    public static func read(_ handle: FileHandle, onLine: @escaping (String) -> Void) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                let fd = handle.fileDescriptor
                var pending = Data()
                var buf = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 65536) }
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                    pending.append(contentsOf: buf[0..<n])
                    while let nl = pending.firstIndex(of: 0x0A) {
                        let lineData = pending[pending.startIndex..<nl]
                        onLine(String(decoding: lineData, as: UTF8.self))
                        pending.removeSubrange(pending.startIndex...nl)
                    }
                }
                if !pending.isEmpty { onLine(String(decoding: pending, as: UTF8.self)) }
                cont.resume()
            }
        }
    }
}
