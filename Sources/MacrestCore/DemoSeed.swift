import Foundation

/// Sample data for exercising the UI without real backups: a config with a few plans and a history full of
/// healthy, failed, retried, flaky, skipped, partial, long-running and interrupted runs.
///
///     macrest-run seed-demo /tmp/macrest-demo
///     MACREST_HOME=/tmp/macrest-demo /Applications/macrest.app/Contents/MacOS/macrest
///
/// Every name here (plans, hosts, repos, Keychain items) is deliberately fake and must never mirror a real one.
/// With MACREST_HOME set the app never touches launchd, so demo plans cannot disturb real schedules.
/// Retries are simulated here as consecutive runs whose message starts "Attempt n of m"; the real retry
/// mechanism is not built yet, so this is a UI fixture, not a spec.
public enum DemoSeed {
    // Run before AppState reads config. Never seed an inherited MACREST_HOME.
    public static func prepareSession() throws {
        let fm = FileManager.default
        var template = Array("/tmp/macrest.XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw CocoaError(.fileWriteUnknown) }
        let root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        guard setenv("MACREST_HOME", root.path, 1) == 0, AppPaths.support.path == root.path else {
            throw CocoaError(.fileWriteUnknown)
        }
        for folder in ["Samples/notes/Recipes", "Samples/media", "Samples/projects", "Samples/pictures", "repos"] {
            try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try UUID().uuidString.write(to: root.appendingPathComponent("password"), atomically: true, encoding: .utf8)
        try "Flour, water, yeast and salt.\n".write(to: root.appendingPathComponent("Samples/notes/Recipes/Bread.txt"), atomically: true, encoding: .utf8)
        DemoSeed.write(to: root.path, liveRun: false, localOnly: true)
    }

    public static func snapshot(_ plan: Plan, commands: Commands) async throws {
        let restic = try commands.restic(nil)
        try await restic.initRepo(repo: plan.repo)
        _ = try await restic.backup(plan: plan, host: HostIdentity.current().name, repo: plan.repo, job: ResticJob()) { _ in }
        // Leave a new file for Preview Backup to discover.
        try "Pick up flour\n".write(to: AppPaths.support.appendingPathComponent("Samples/notes/Groceries.txt"), atomically: true, encoding: .utf8)
    }

    /// - Parameter liveRun: also fake an in-progress backup by spawning a detached `sleep` as the "runner"
    ///   (so the app sees a live pid). Off for selfcheck, which must not leak processes.
    public static func write(to dir: String, liveRun: Bool = true, localOnly: Bool = false) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        setenv("MACREST_HOME", dir, 1)
        for ext in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: dir + "/history.sqlite" + ext) }

        let source = localOnly ? dir + "/Samples" : "/tmp/demo-src"
        let kc = { (s: String) in SecretSource.keychain(service: s, account: "restic") }
        let b2 = Repo(id: "demo-b2", name: "Demo B2 bucket", uri: "b2:demo-bucket:sample", password: kc("demo-cloud-pass"),
                      env: ["B2_ACCOUNT_ID": kc("demo-cloud-keyid"), "B2_ACCOUNT_KEY": kc("demo-cloud-key"),
                            "RESTIC_COMPRESSION": .command("echo max"), "RESTIC_PACK_SIZE": .file("~/demo-pack-size")])
        let ssd = Repo(id: "demo-usb", name: "Demo USB drive", uri: "/Volumes/DEMO-USB/restic", password: kc("demo-usb-pass"))
        // Looks 1Password-backed, but points at a stub `op` inside the demo dir that prints a dummy value,
        // so the demo can never invoke the real `op` CLI or prompt 1Password.
        let bin = dir + "/bin"
        try? FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let stub = bin + "/op"
        try? "#!/bin/sh\n# macrest demo stub: stands in for the 1Password CLI\necho demo-not-a-real-secret\n".write(toFile: stub, atomically: true, encoding: .utf8)
        chmod(stub, 0o755)
        let nas = Repo(id: "demo-nas", name: "Demo NAS", uri: "sftp:demo-nas:/tank/demo-restic", password: .command("\(stub) read op://Demo/demo-restic/password"))
        // Real local restic repositories, created by scripts/demo-repos.sh with a password file, so the Snapshots tab
        // and the browser have genuine data. (The cloud/usb/nas plans stay unreachable on purpose: they are the failure demos.)
        let pw = SecretSource.file(dir + "/password")
        let docs = Repo(id: "demo-notes", name: "Demo notes (local)", uri: dir + "/repos/notes", password: pw)
        let archive = Repo(id: "demo-archive", name: "Demo archive (local)", uri: dir + "/repos/archive", password: pw)

        let sched = Plan(id: "demo-scheduled", repo: Repo(id: "demo-scheduled", name: "Demo projects (local)", uri: dir + "/repos/scheduled", password: pw), paths: ["\(source)/projects"],
                         schedule: Schedule(kind: .daily, hour: 3, minute: 30, weekdays: [1, 3, 5]))
        let running = Plan(id: "demo-running", repo: Repo(id: "demo-running", name: "Demo media (local)", uri: dir + "/repos/running", password: pw), paths: ["\(source)/media"],
                           schedule: Schedule(kind: .daily, hour: 1, minute: 0))
        let poolRepo = Repo(id: "demo-pool", name: "Demo pool", uri: "/Volumes/DEMO-POOL/restic", password: pw)
        let pool = Plan(id: "demo-pool", repo: poolRepo, paths: ["\(source)/projects"], schedule: Schedule(kind: .daily, hour: 4, minute: 0))

        var plans = [
            Plan(id: "demo-cloud", repo: b2, paths: [source], excludeFiles: ["~/demo-excludes"],
                 schedule: Schedule(kind: .daily, hour: 10, minute: 17), extraTags: ["demo"]),
            Plan(id: "demo-usb", repo: ssd, paths: [source], excludeFiles: ["~/demo-excludes"],
                 schedule: Schedule(kind: .interval, intervalHours: 6), retention: Retention(keepLast: 30, keepDaily: nil, keepWeekly: nil, keepMonthly: nil)),
            Plan(id: "demo-nas", repo: nas, paths: ["\(source)/pictures"], schedule: Schedule(kind: .hourly, minute: 3)),
            Plan(id: "demo-notes", repo: docs, paths: ["\(source)/notes"], schedule: Schedule(kind: .daily, hour: 2, minute: 0)),
            sched,
            running,
            pool,
        ]
        if localOnly {
            // Preserve the history scenarios without reaching external services, drives or Keychain.
            for i in plans.indices {
                plans[i].excludeFiles = []
                if !plans[i].repo.uri.hasPrefix(dir + "/") {
                    plans[i].repo.uri = dir + "/repos/" + plans[i].id
                    plans[i].repo.password = pw
                    plans[i].repo.env = [:]
                }
            }
        }
        var cfg = Config()
        cfg.plans = plans
        cfg.upsert(archive)  // a repository no backup writes to: kept for browsing and restoring
        // A repository no plan uses yet, at an empty folder: Test Connection says "No repository here" (orange).
        try? FileManager.default.createDirectory(atPath: dir + "/repos/fresh", withIntermediateDirectories: true)
        cfg.upsert(Repo(id: "demo-fresh", name: "Demo fresh folder", uri: dir + "/repos/fresh", password: pw))
        ConfigStore.save(cfg)
        StableIdentity.convert()  // ids, as a real first start gives them; the rows below are filed by name and read by id
        History.ensureExists()

        let now = Date()
        func run(_ plan: Plan, _ ago: TimeInterval, dur: TimeInterval, _ status: OperationRecord.Status,
                 _ msg: String, stderr: String = "") {
            var r = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: plan.id)
            r.start = now.addingTimeInterval(-ago)
            r.end = r.start.addingTimeInterval(dur)
            r.status = status
            r.message = msg
            let f = ISO8601DateFormatter()
            var log = "macrest backup · plan \(plan.id)\nstarted: \(f.string(from: r.start))\nended:   \(f.string(from: r.end!))\nstatus:  \(status.rawValue)\n\n\(msg)\n"
            if !stderr.isEmpty { log += "\n--- restic stderr ---\n\(stderr)\n" }
            History.append(r, log: log)
        }
        let day = 86400.0, hour = 3600.0, min = 60.0
        func added(_ i: Int) -> String {
            let mb = 40 + (i * 37) % 400
            return "\(mb).\(i % 10) MiB added · \(10 + i % 40) new, \(i % 17) changed"
        }
        let dnsFail = "Fatal: unable to open repository at b2:demo-bucket:sample: dial tcp: lookup api.backblazeb2.com: no such host"

        // demo-cloud: mostly fine, with network flakes that recover on retry, a partial run, a cancel,
        // and a currently failing streak (so the status card is red).
        let l = plans[0]
        for d in stride(from: 21, through: 1, by: -1) {
            let base = Double(d) * day + 4 * hour
            switch d {
            case 17, 10, 3:
                run(l, base, dur: 12, .failed, dnsFail, stderr: dnsFail + "\nretrying in 10m")
                run(l, base - 10 * min, dur: 11, .failed, "Attempt 2 of 3 · " + dnsFail, stderr: dnsFail)
                run(l, base - 30 * min, dur: 4 * min, .success, "Attempt 3 of 3 · " + added(d))
            case 13:
                run(l, base, dur: 5 * min, .success, added(d) + " · some files unreadable",
                    stderr: "error: open /Users/demo/Library/Sample/Data: operation not permitted\nwarning: at least one source file could not be read")
            case 8:
                run(l, base, dur: 40, .cancelled, "Cancelled")
            default:
                run(l, base, dur: Double(180 + (d * 23) % 180), .success, added(d))
            }
        }
        let locked = "Fatal: unable to create lock in backend: repository is already locked exclusively by PID 4123 on demo-host by demo-user"
        run(l, 45 * min, dur: 9, .failed, locked, stderr: locked)
        run(l, 35 * min, dur: 9, .failed, "Attempt 2 of 3 · " + locked, stderr: locked)

        // demo-usb: runs every 6 h; the drive is unplugged for two days (couldn't start, halted, then resumed);
        // one run skipped at the prompt; a prune that fails.
        let s = plans[1]
        for i in stride(from: 20, through: 0, by: -1) {
            let ago = Double(i) * 6 * hour + 20 * min
            if (8...15).contains(i) {
                run(s, ago, dur: 0, .couldntStart, "Destination /Volumes/DEMO-USB/restic does not exist. Is /Volumes/DEMO-USB mounted?")
            } else if i == 17 {
                run(s, ago, dur: 0, .skipped, "Skipped at the pre-start prompt")
            } else if i == 0 {
                // Backed up, but cleanup didn't finish (another process held the repository): pending, retried on its own.
                run(s, ago, dur: 41, .success, RunMessage.compose(added(i), warnings: [
                    RunMessage.cleanupPrefix + "repository locked by another process · retrying on its own", "11 files unreadable"]))
                History.cleanup(CleanupEvent(planID: s.id, repoKey: s.repo.ident, at: now.addingTimeInterval(-ago + 41), kind: .pending,
                                             reason: "repository locked by another process"))
            } else {
                run(s, ago, dur: Double(20 + (i * 7) % 40), .success, added(i))
            }
        }

        // demo-nas: hourly; an SSH outage; one run that outlasts its hour; one interrupted run; healthy now.
        let p = plans[2]
        let ssh = "Fatal: unable to open repository at sftp:demo-nas:/tank/demo-restic: ssh: connect to host demo-nas port 22: Connection refused"
        for i in stride(from: 47, through: 0, by: -1) {
            let ago = Double(i) * hour + 7 * min
            switch i {
            case 30, 29, 28: run(p, ago, dur: 3, .failed, ssh, stderr: ssh)
            case 20: run(p, ago, dur: 72 * min, .success, "4.1 GiB added · 812 new, 3 changed")
            case 12: run(p, ago, dur: 0, .failed, "Interrupted (process exited)")
            default: run(p, ago, dur: Double(90 + (i * 11) % 150), .success, added(i))
            }
        }

        // demo-notes: boring and healthy.
        let dd = plans[3]
        // offsets match the snapshots made by scripts/demo-repos.sh (latest ~3 h ago, so the plan reads as fresh)
        for d in stride(from: 13, through: 0, by: -1) { run(dd, Double(d) * day + 3 * hour, dur: 14, .success, added(d)) }

        // What the last runs recorded about the repositories (the app's health and counts read these, not the repos).
        History.observe(SnapshotObservation(planID: dd.id, repoKey: dd.repo.ident, at: now.addingTimeInterval(-3 * hour + 20),
                                            count: localOnly ? 1 : 17, newest: now.addingTimeInterval(-3 * hour)))
        History.observe(SnapshotObservation(planID: p.id, repoKey: p.repo.ident, at: now.addingTimeInterval(-7 * min + 200),
                                            count: 48, newest: now.addingTimeInterval(-7 * min + 190)))

        // demo-scheduled: enabled, never run -> the blue "Scheduled" card with its next run time (no history rows).

        // demo-pool: healthy nights, then last night's drive was disconnected.
        for d in stride(from: 6, through: 1, by: -1) { run(pool, Double(d) * day + 10 * hour, dur: 300, .success, added(d)) }
        run(pool, 10 * hour, dur: 2, .couldntStart, "DEMO-POOL is not mounted")

        // demo-running: a few healthy nights, then a backup in progress right now.
        for d in stride(from: 5, through: 0, by: -1) { run(running, Double(d) * day + 23 * hour, dur: 600, .success, added(d)) }
        if liveRun && !localOnly {
            let sleeper = Process()
            sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
            sleeper.arguments = ["14400"]
            if (try? sleeper.run()) != nil {
                let pid = sleeper.processIdentifier
                var r = OperationRecord(kind: .backup, planID: running.id, repoID: running.repo.ident, title: running.id)
                r.start = Date()
                r.pid = pid
                History.append(r)
                var prog = BackupProgress()
                prog.phase = .scanning
                prog.percent = 0.42; prog.filesDone = 5_130; prog.totalFiles = 12_200
                prog.bytesDone = 3_100_000_000; prog.totalBytes = 7_400_000_000; prog.secondsRemaining = 540
                RunFiles.write(RunStatus(opID: r.id, planID: ConfigStore.load().plan(matching: running.id)?.id ?? running.id, pid: pid, start: r.start, progress: prog))
            }
        }

        // A restore and a check from the UI, so Activity has other kinds of rows.
        var chk = OperationRecord(kind: .check, planID: nil, repoID: b2.ident, title: "demo-cloud")
        chk.start = now.addingTimeInterval(-2 * day); chk.end = chk.start.addingTimeInterval(95)
        chk.status = .success; chk.message = "Repository is healthy"
        History.append(chk)
        var rs = OperationRecord(kind: .restore, planID: nil, repoID: ssd.ident, title: "3fa81c2e")
        rs.start = now.addingTimeInterval(-5 * day); rs.end = rs.start.addingTimeInterval(7)
        rs.status = .failed; rs.message = "Fatal: cannot create target /Volumes/DEMO-USB/restore: permission denied"
        History.append(rs)
    }
}
