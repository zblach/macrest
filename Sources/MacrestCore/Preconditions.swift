import Foundation

/// Checks that must pass before restic is started. A failure is a failed run with a clear reason.
public enum Preconditions {
    /// A repository under /Volumes/<name> must be on its own mounted volume. Two traps this avoids:
    /// - an unmounted volume can leave its mountpoint directory behind on the boot disk, so "the path exists" passes;
    /// - a dead network/VM-backed mount (NFS, anylinuxfs) blocks every stat forever, so the probe runs in a child
    ///   process with a deadline. A hung child is abandoned; the runner moves on and can still exit.
    public static func destinationProblem(_ repo: Repo, timeout: TimeInterval = 5) async -> String? {
        guard let uri = try? repo.mountedURI() else { return "Destination \(repo.displayName) is not mounted." }
        let path = (uri as NSString).expandingTildeInPath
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
        // Off the cooperative pool: capture blocks this thread until df answers or the deadline passes.
        await withCheckedContinuation { (cont: CheckedContinuation<Probe, Never>) in
            DispatchQueue.global().async {
                guard let c = try? SpawnedProcess.capture("/bin/df", ["-P", "--", path], timeout: timeout) else {
                    return cont.resume(returning: .missing)
                }
                if c.timedOut { return cont.resume(returning: .timedOut) }
                guard c.status == 0, let m = parseDF(String(decoding: c.stdout, as: UTF8.self)) else {
                    return cont.resume(returning: .missing)
                }
                cont.resume(returning: .mountedAt(m))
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
