import Foundation

/// Checks that must pass before restic is started. A failure is a failed run with a clear reason.
public enum Preconditions {
    /// A repository under /Volumes/<name> must be on its own mounted volume. Two traps this avoids:
    /// - an unmounted volume can leave its mountpoint directory behind on the boot disk, so "the path exists" passes;
    /// - a dead network/VM-backed mount (NFS, anylinuxfs) blocks every stat forever, so the probe runs in a child
    ///   process with a deadline. A hung child is abandoned; the runner moves on and can still exit.
    public static func destinationProblem(_ repo: Repo, timeout: TimeInterval = 5) async -> String? {
        let path = (repo.uri as NSString).expandingTildeInPath
        guard path.hasPrefix("/Volumes/") else { return nil }
        let volume = "/Volumes/" + (path.dropFirst("/Volumes/".count).split(separator: "/").first.map(String.init) ?? "")
        switch await mountPoint(of: path, timeout: timeout) {
        case .timedOut:
            return "Destination \(volume) is not responding (no answer in \(Int(timeout))s). Is the volume or the VM serving it up?"
        case .missing:
            return "Destination \(path) does not exist. Is \(volume) mounted?"
        case .mountedAt(let m):
            return m == volume || m.hasPrefix(volume + "/") ? nil : "Destination \(volume) is not mounted."
        }
    }

    public enum Probe: Equatable { case mountedAt(String), missing, timedOut }

    /// `df -P <path>` in a child process; the last column of its data line is the mount point.
    static func mountPoint(of path: String, timeout: TimeInterval) async -> Probe {
        await withCheckedContinuation { (cont: CheckedContinuation<Probe, Never>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/df")
            p.arguments = ["-P", path]
            let out = Pipe()
            p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
            let done = Locked(false)
            @Sendable func finish(_ r: Probe) {
                if done.with({ d -> Bool in defer { d = true }; return d }) { return }
                cont.resume(returning: r)
            }
            p.terminationHandler = { proc in
                let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                guard proc.terminationStatus == 0, let m = parseDF(text) else { return finish(.missing) }
                finish(.mountedAt(m))
            }
            do { try p.run() } catch { return finish(.missing) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }  // may not die if stuck in the kernel; we don't wait
                finish(.timedOut)
            }
        }
    }

    /// Mount point from POSIX `df -P` output (it may contain spaces, so take everything after the capacity column).
    static func parseDF(_ text: String) -> String? {
        guard let line = text.split(separator: "\n").dropFirst().first,
              let r = line.range(of: #"\d+%\s+"#, options: .regularExpression) else { return nil }
        let m = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
        return m.isEmpty ? nil : m
    }
}
