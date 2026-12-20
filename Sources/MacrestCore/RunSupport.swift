import Foundation

/// Exclusive per-plan lock. Held for the life of a run; released by the kernel if the process dies.
public final class RunLock {
    private let fd: Int32
    private init(_ fd: Int32) { self.fd = fd }
    deinit { flock(fd, LOCK_UN); close(fd) }

    public static func tryAcquire(_ url: URL) -> RunLock? {
        let fd = open(url.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return nil }
        return RunLock(fd)
    }

    public static func isHeld(_ url: URL) -> Bool {
        let fd = open(url.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { return true }
        flock(fd, LOCK_UN)
        return false
    }
}

/// Live state of a running backup, rewritten atomically by the runner and read by the app.
public struct RunStatus: Codable, Equatable {
    public var opID: UUID
    public var planID: String
    public var pid: Int32
    public var start: Date
    public var progress: BackupProgress?
    public var stopping: Bool
    /// Set when the run outlasted its schedule period (the next scheduled run would have been skipped).
    public var overranAt: Date?
    /// What an active run is doing within its phase, e.g. "Preflight · running setup"; nil once restic runs.
    public var step: String?
    /// When this file was last written: at least once a second while the run is alive (the runner's heartbeat).
    public var updatedAt: Date?
    public init(opID: UUID, planID: String, pid: Int32, start: Date, progress: BackupProgress? = nil, stopping: Bool = false) {
        self.opID = opID; self.planID = planID; self.pid = pid; self.start = start
        self.progress = progress; self.stopping = stopping
    }
}

public enum RunFiles {
    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    public static func write(_ s: RunStatus) {
        var s = s
        s.updatedAt = Date()
        guard let raw = try? encoder.encode(s) else { return }
        let d = Data(Scrubber.current.scrubJSON(String(decoding: raw, as: UTF8.self)).utf8)
        let url = AppPaths.status(s.planID)
        let tmp = url.appendingPathExtension("tmp")
        guard (try? d.write(to: tmp)) != nil else { return }
        _ = Darwin.rename(tmp.path, url.path)
    }

    public static func remove(_ planID: String) {
        try? FileManager.default.removeItem(at: AppPaths.status(planID))
    }

    /// Runs whose process is still alive.
    public static func active() -> [RunStatus] {
        let files = (try? FileManager.default.contentsOfDirectory(at: AppPaths.runDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { u in
            guard let d = try? Data(contentsOf: u),
                  let s = try? decoder.decode(RunStatus.self, from: d),
                  pidAlive(s.pid) else { return nil }
            return s
        }
    }
}

/// kqueue-backed change notification for a file or directory (no polling). Re-arms itself when the
/// watched file is replaced by a rename.
public final class Watcher {
    private let url: URL
    private let handler: () -> Void
    private var source: DispatchSourceFileSystemObject?

    public init(url: URL, handler: @escaping () -> Void) {
        self.url = url
        self.handler = handler
        arm(retries: 5)
    }

    deinit { source?.cancel() }

    private func arm(retries: Int) {
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else {
            if retries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.arm(retries: retries - 1) }
            }
            return
        }
        let s = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .link], queue: .main)
        s.setEventHandler { [weak self, weak s] in
            guard let self = self, let s = s else { return }
            self.handler()
            if s.data.contains(.delete) || s.data.contains(.rename) {
                s.cancel()
                self.arm(retries: 5)
            }
        }
        s.setCancelHandler { close(fd) }
        source = s
        s.resume()
    }
}
