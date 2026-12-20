import AppKit
import ServiceManagement
import SwiftUI
import MacrestCore

// macrest-run run <plan>
// Headless-by-design backup runner, launched by launchd. No Dock icon, no main window: it shows the
// Time Machine-style toast, runs restic through BackupRunner, records the result, then exits.

let args = CommandLine.arguments
if args.count >= 3, args[1] == "seed-demo" {  // UI fixture: macrest-run seed-demo <dir>
    DemoSeed.write(to: args[2])
    print("Seeded demo data in \(args[2]). Run the app with MACREST_HOME=\(args[2])")
    exit(0)
}
if args.count >= 2, args[1] == "restic" {  // the app's restic, secrets resolved here: macrest-run restic <args…>
    ResticBroker.exec(args: Array(args.dropFirst(2)))
}
if args.count >= 3, ["test-repo", "init-repo"].contains(args[1]) {  // the app's repository Test / Initialize
    guard let (repo, stored) = ResticBroker.requested(ProcessInfo.processInfo.environment) else {
        print(RepositoryTest.encode(.failed("no repository given"))); exit(2)
    }
    let verb = args[1]
    Task { @MainActor in
        let config = ConfigStore.load()
        if verb == "test-repo" {
            let r = await RepositoryTest.run(repo, stored: stored, config: config) { print($0.label); fflush(stdout) }
            print(RepositoryTest.encode(r)); fflush(stdout)
            exit(0)
        } else {
            if let problem = await RepositoryTest.initialize(repo, stored: stored, config: config) {
                print(problem); exit(1)
            }
            exit(0)
        }
    }
    dispatchMain()
}
if args.count >= 4, args[1] == "secret" {  // macrest's own Keychain slots: macrest-run secret set|delete <account>
    exit(SecretSlots.main(Array(args.dropFirst(2))))
}
if args.count >= 2, args[1] == "record" {  // the app's facts (a restore it ran, a listing it saw), as JSON on stdin
    History.ensureExists()  // also converts an old database, so the app's first read-only open finds the tables
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let dec = JSONDecoder()
    guard let events = try? dec.decode([History.Event].self, from: data) else { exit(2) }
    let accepted = events.filter { History.Event.appTypes.contains($0.type) }
    History.append(events: accepted)
    if accepted.contains(where: { $0.type == "prompt_answer" }) { tick() }  // Run Now starts now, not at the next tick
    exit(0)
}
if args.count >= 2, args[1] == "--version" { print(BuildInfo.summary); exit(0) }
if args.count >= 2, args[1] == "status" {  // macrest-run status [--json]: what the app shows, for a terminal or a script
    History.readOnly = true
    let agent = SMAppService.agent(plistName: Scheduler.plistName).status
    let st: Scheduler.AgentStatus = agent == .enabled ? .enabled : agent == .requiresApproval ? .requiresApproval
        : agent == .notRegistered ? .notRegistered : .notFound
    let o = Status.overview(StatusStore.load(), scheduler: ProcessInfo.processInfo.environment["MACREST_HOME"] != nil ? .off("demo data") : Scheduler.state(st))
    if args.contains("--json") {
        print(String(decoding: (try? Status.jsonEncoder.encode(o)) ?? Data(), as: UTF8.self))
    } else {
        print(Status.text(o))
    }
    exit(History.available ? 0 : 1)
}
if args.count >= 2, args[1] == "events" {  // macrest-run events [--since <id|ISO time>] [--plan P] [--type T] [--follow]
    History.readOnly = true  // a reader: never creates, converts or writes
    func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
    var after: Int64 = 0
    var since: Date?
    if let s = value("--since") {
        if let n = Int64(s) { after = n } else if let d = ISO8601DateFormatter().date(from: s) { since = d } else {
            FileHandle.standardError.write(Data("--since takes an event id or an ISO 8601 time\n".utf8)); exit(2)
        }
    }
    let plan = value("--plan"), type = value("--type")
    repeat {
        for e in History.events(after: after, since: since, planID: plan, type: type) {
            print(History.cliLine(e)); after = e.id
        }
        fflush(stdout)
        if args.contains("--follow") { Thread.sleep(forTimeInterval: 1) }
    } while args.contains("--follow")
    exit(History.available ? 0 : 1)
}
func tick() {
    let me = CommandLine.arguments[0].hasPrefix("/") ? CommandLine.arguments[0]
        : Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
    Scheduler.tick(runner: me) { path, a in
        // Detached: its own process group (the tick's exit doesn't end it) and its own responsible process (privacy
        // prompts and grants are macrest-run's, DECISIONS 28).
        let log = AppPaths.logs.appendingPathComponent((a.count > 1 ? a[1] : "tick") + ".log")
        _ = try? SpawnedProcess.launch(path, a, env: ProcessInfo.processInfo.environment, newProcessGroup: true, outputFile: log.path)
    }
}
if args.count >= 2, args[1] == "tick" { tick(); exit(0) }  // the background item, every minute (DECISIONS 20)
if args.count >= 3, ["pause", "resume"].contains(args[1]) {  // macrest-run pause|resume <plan>: the same switch as the app's
    var config = ConfigStore.load()
    guard !config.loadFailed, let i = config.plans.firstIndex(where: { $0.id == args[2] }) else {
        FileHandle.standardError.write(Data("no plan \(args[2])\n".utf8)); exit(2)
    }
    config.plans[i].enabled = args[1] == "resume"
    ConfigStore.save(config)
    print("\(args[2]): scheduled runs \(args[1] == "resume" ? "on" : "paused")")
    exit(0)
}
if args.count >= 3, args[1] == "cleanup" {  // the repository's cleanup agent: macrest-run cleanup <repository> [--now]
    let ref = args[2], force = args.contains("--now")
    Task { @MainActor in
        exit(await BackupRunner.cleanup(repositoryRef: ref, now: force) { print($0); fflush(stdout) })
    }
    dispatchMain()
}
if args.count >= 3, args[1] == "preflight" {  // the preamble without restic: macrest-run preflight <plan>|-
    // "-": the plan comes from the editor (MACREST_PLAN_JSON), saved or not, so its test runs with the runner's
    // own access (Full Disk Access for the sources, Keychain for the secrets).
    let edited = args[2] == "-" ? ProcessInfo.processInfo.environment["MACREST_PLAN_JSON"]
        .flatMap { try? JSONDecoder().decode(Plan.self, from: Data($0.utf8)) } : nil
    if args[2] == "-" && edited == nil { print("Invalid: no plan given"); exit(2) }
    let id = edited?.id ?? args[2]
    Task { @MainActor in
        exit(await BackupRunner.preflight(planID: id, edited: edited) { print($0); fflush(stdout) })
    }
    dispatchMain()
}
guard args.count >= 3, args[1] == "run" else {
    FileHandle.standardError.write(Data("usage: macrest-run run|preflight <plan>\n".utf8))
    exit(64)
}
let planID = args[2]

@MainActor
final class RunnerDelegate: NSObject, NSApplicationDelegate {
    let runner: BackupRunner
    let toast = ToastController()
    var sigterm: DispatchSourceSignal?

    init(planID: String) {
        let i = args.firstIndex(of: "--intent").map { args.index(after: $0) }
        runner = BackupRunner(planID: planID, intentID: i.flatMap { $0 < args.count ? Int64(args[$0]) : nil })
        runner.presenterRunning = {
            NSRunningApplication.runningApplications(withBundleIdentifier: Identity.bundleID).contains {
                $0.processIdentifier != getpid() && $0.executableURL?.lastPathComponent == "macrest"
            }
        }
    }

    func stop() {
        runner.requestStop()
        toast.stopping()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGTERM, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.stop() } }
        s.resume()
        sigterm = s

        Task { @MainActor [self] in
            let rec = await runner.run(
                onStart: { [weak self] r in
                    self?.toast.begin(title: "Backing up “\(r.title)”") { [weak self] in self?.stop() }
                },
                onProgress: { [weak self] p in self?.toast.update(p) })
            guard let rec = rec else {  // already running, or halted and still unavailable: this tick is skipped
                let why = runner.quietSkip ?? "\(planID) is still running"
                FileHandle.standardError.write(Data("\(Date()): skipped, \(why)\n".utf8))
                NSApp.terminate(nil)
                return
            }
            finish(rec)
        }
    }

    private func finish(_ rec: OperationRecord) {
        var linger = 0.5
        let firstLine = rec.message.split(separator: "\n").first.map(String.init) ?? rec.message
        switch rec.status {
        case .success:
            let (summary, warnings) = RunMessage.split(rec.message)
            toast.finish(success: warnings.isEmpty, title: warnings.isEmpty ? "Backup complete" : "Backed up, with a heads-up",
                         detail: "“\(rec.title)” · " + summary + (warnings.isEmpty ? "" : "\n" + warnings.joined(separator: " · ")))
            if runner.transition == .resumed {
                Notifier.post("Backups resumed: \(rec.title)", "The backup ran successfully again; scheduled runs are back to normal.")
            }
            linger = 6
        case .failed where runner.quiet, .couldntStart where runner.quiet:  // still halted: the halt notification said so
            toast.dismiss()
        case .failed, .couldntStart:
            let what = rec.status == .failed ? "Backup failed" : "Backup couldn’t start"
            toast.finish(success: false, title: what, detail: firstLine)
            if runner.transition == .halted {
                Notifier.post("Backups halted: \(rec.title)",
                              "\(HaltPolicy.threshold) runs in a row failed or couldn’t start (\(firstLine)). macrest keeps checking and resumes on its own.")
            } else if firstLine.hasPrefix("macrest-run needs access to") || firstLine.hasPrefix(Privacy.fullDiskAccessHint) {
                // Once per cause: a scheduled run never prompts; it says what to grant, and doesn't repeat itself.
                let previous = History.load().filter { $0.planID == rec.planID && $0.id != rec.id }.first
                if previous?.message != rec.message {
                    let what = firstLine.components(separatedBy: ". ").first ?? firstLine
                    Notifier.post("“\(rec.title)” couldn’t start", what.replacingOccurrences(of: "macrest-run needs", with: "It needs") + ". Open macrest and press Test to grant it.",
                                  planID: rec.planID)
                }
            } else {
                Notifier.post("\(what): \(rec.title)", firstLine)
            }
            linger = 11
        case .cancelled, .skipped:
            toast.dismiss()
        case .running:
            break
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(linger * 1_000_000_000))
            NSApp.terminate(nil)
        }
    }
}

MainActor.assumeIsolated {
    let delegate = RunnerDelegate(planID: planID)
    let app = NSApplication.shared
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
