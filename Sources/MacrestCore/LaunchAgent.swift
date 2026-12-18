import Foundation

/// One user LaunchAgent per plan. launchd owns the clock and runs `macrest-run run <plan>` directly,
/// so backups happen whether or not the macrest app is open. A calendar job missed during sleep
/// runs once on wake. Disabled plans keep an agent without a schedule so "Back Up Now" can kickstart it.
public enum LaunchAgent {
    public static let prefix = Identity.bundleID + ".plan."
    public static let bundleID = Identity.bundleID

    public static func label(for plan: Plan) -> String { prefix + plan.id }

    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }

    public static func plist(for plan: Plan, runnerPath: String) -> [String: Any] {
        var d: [String: Any] = [
            "Label": label(for: plan),
            "ProgramArguments": [runnerPath, "run", plan.id],
            "RunAtLoad": false,
            "ProcessType": "Background",
            "AssociatedBundleIdentifiers": [bundleID],
            "StandardErrorPath": AppPaths.logs.appendingPathComponent("\(plan.id).log").path,
        ]
        if plan.enabled {
            if let s = plan.schedule.startInterval {
                d["StartInterval"] = s
            } else {
                d["StartCalendarInterval"] = plan.schedule.calendarIntervals
            }
        }
        return d
    }

    /// Valid plan IDs are safe in launchd labels, file names and restic tags.
    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    @discardableResult
    static func launchctl(_ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static var domain: String { "gui/\(getuid())" }
    static func isLoaded(_ label: String) -> Bool { launchctl(["print", "\(domain)/\(label)"]).status == 0 }
    static func bootout(_ label: String) { launchctl(["bootout", "\(domain)/\(label)"]) }

    /// Start a plan's job now (no-op if it is already running). Returns an error string on failure.
    public static func kickstart(_ plan: Plan) -> String? {
        let r = launchctl(["kickstart", "\(domain)/\(label(for: plan))"])
        return r.status == 0 ? nil : (r.output.isEmpty ? "launchctl exited with \(r.status)" : r.output)
    }

    /// Why agents must not point at this copy of the app, or nil if it's installed. Agents store the runner's
    /// absolute path, so a translocated copy (a random read-only mount that vanishes) or a build directory would
    /// leave schedules pointing at nothing, and two copies would fight over them.
    public static func installProblem(bundlePath: String,
                                      home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String? {
        if bundlePath.contains("/AppTranslocation/") {
            return "macOS is running a temporary copy of macrest (App Translocation), so schedules were not updated. Move macrest.app to Applications and open it from there."
        }
        let h = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard bundlePath.hasPrefix("/Applications/") || bundlePath.hasPrefix(h + "/Applications/") else {
            return "macrest is running from \(bundlePath), outside Applications, so schedules were not updated. Move it to Applications and open it from there."
        }
        return nil
    }

    public struct SyncResult: Sendable {
        public var errors: [String] = []
        /// Plans whose agent change waits because their backup is running: `bootout` would kill it.
        /// Sync again once they finish; their plist is left untouched until then so the change is still detected.
        public var deferred: [String] = []
    }

    static func isRunning(_ planID: String) -> Bool { RunLock.isHeld(AppPaths.lock(planID)) }

    /// Make the installed agents match `plans`. Blocking; call off the main thread.
    @discardableResult
    public static func sync(plans: [Plan], runnerPath: String) -> SyncResult {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var errors: [String] = []
        var deferred: [String] = []

        let wanted = Dictionary(
            plans.filter { $0.enabled ? $0.schedule.isValid && isValidID($0.id) : isValidID($0.id) }
                .map { (label(for: $0), $0) },
            uniquingKeysWith: { a, _ in a })

        for f in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        where f.hasPrefix(prefix) && f.hasSuffix(".plist") {
            let l = String(f.dropLast(".plist".count))
            if wanted[l] == nil {
                let id = String(l.dropFirst(prefix.count))
                if isRunning(id) { deferred.append(id); continue }
                bootout(l)
                try? fm.removeItem(at: directory.appendingPathComponent(f))
            }
        }

        for (l, plan) in wanted {
            let url = directory.appendingPathComponent(l + ".plist")
            do {
                let data = try PropertyListSerialization.data(
                    fromPropertyList: plist(for: plan, runnerPath: runnerPath), format: .xml, options: 0)
                let loaded = isLoaded(l)
                if let old = try? Data(contentsOf: url), old == data, loaded { continue }
                if loaded && isRunning(plan.id) { deferred.append(plan.id); continue }
                bootout(l)
                try data.write(to: url, options: .atomic)
                var r = launchctl(["bootstrap", domain, url.path])
                if r.status != 0 {  // bootout/bootstrap can race
                    Thread.sleep(forTimeInterval: 0.4)
                    r = launchctl(["bootstrap", domain, url.path])
                }
                if r.status != 0 { errors.append("\(plan.id): \(r.output)") }
            } catch {
                errors.append("\(plan.id): \(error.localizedDescription)")
            }
        }
        return SyncResult(errors: errors, deferred: deferred)
    }

    public static func removeAll() { sync(plans: [], runnerPath: "") }
}
