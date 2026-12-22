import AppKit
import ServiceManagement
import SwiftUI
import MacrestCore

// macrest-run run <plan id or name>
// Headless-by-design backup runner, launched by launchd. No Dock icon, no main window: it shows the
// Time Machine-style toast, runs restic through BackupRunner, records the result, then exits.

let args = CommandLine.arguments
if args.count == 2, args[1] == "compare-selection" {
    Task {
        do { try await runComparison(); exit(0) }
        catch {
            print(error is CocoaError ? "Current item missing or inaccessible. Check source access with Test." : error.localizedDescription)
            exit(1)
        }
    }
    dispatchMain()
}
// Check under the same responsibility as the actual backup. Never open a source or resolve secrets here.
if args.count == 2, args[1] == "privacy-check" {
    let access = Privacy.hasFullDiskAccess()
    if History.privacyGrants.fullDiskAccess != access {
        Privacy.recordFullDiskAccess(access)
    }
    exit(access ? 0 : 1)
}
/// A plan named on the command line, by id or current name; anything unknown is passed through to be reported.
func planID(_ s: String) -> String { ConfigStore.load().plan(matching: s)?.id ?? s }
// Parse run options before migration or starting a worker. A mistyped preview must never start a backup.
if args.count >= 2, args[1] == "run" {
    let options = Array(args.dropFirst(3))
    guard args.count >= 3, !args[2].hasPrefix("--"),
          options.isEmpty || options == ["--manual"] || options == ["--dry-run"] ||
          (options.count == 2 && options[0] == "--intent" && Int64(options[1]) != nil) else {
        FileHandle.standardError.write(Data("usage: macrest-run run <plan> [--dry-run | --manual | --intent id]\n".utf8))
        exit(64)
    }
    if options == ["--dry-run"] {
        History.readOnly = true
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        let job = ResticJob()
        interrupt.setEventHandler { job.cancel() }
        interrupt.resume()
        Task { @MainActor in
            let result = await BackupRunner.preview(args[2], job: job) { print($0); fflush(stdout) }
            interrupt.cancel()
            exit(result)
        }
        dispatchMain()
    }
}
// An unreadable config stops everything that acts on it: alert once, exit. Never treated as "no plans".
if args.count >= 2, ["tick", "run", "cleanup", "preflight", "pause", "resume"].contains(args[1]) {
    let config = ConfigStore.load()
    if config.loadFailed { ConfigAlert.raise(config); exit(ConfigAlert.exitCode) }
}
// Commands that write also give an earlier build's plans and repositories their ids, once (DECISIONS 37).
if args.count >= 2, ["record", "agent", "tick", "run", "cleanup", "preflight", "pause", "resume"].contains(args[1]) { StableIdentity.convert() }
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
            let r = await RepositoryTest.run(repo, stored: stored, config: config) { print(RunnerEvent.phase($0).line); fflush(stdout) }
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
if args.count == 3, args[1] == "operation" {
    guard let work = try? JSONDecoder().decode(RepositoryOperation.self, from: FileHandle.standardInput.readDataToEndOfFile()) else { exit(2) }
    Task { @MainActor in exit(await work.execute(destination: args[2])) }
    dispatchMain()
}
if args.count >= 2, args[1] == "record" {  // the app's facts (a restore it ran, a listing it saw), as JSON on stdin
    History.ensureExists()  // also converts an old database, so the app's first read-only open finds the tables
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let dec = JSONDecoder()
    guard let events = try? dec.decode([History.Event].self, from: data) else { exit(2) }
    let accepted = History.Event.fromApp(events)
    let queued = History.queueConfirmed(accepted, config: ConfigStore.load(), recording: true)
    // A confirmed removal is cleanup that is due now.
    for repo in queued { launchSelf(["cleanup", repo, "--now"]) }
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
    let plan = value("--plan").map(planID), type = value("--type")
    func drain() {
      while true {
        let page = History.events(after: after, since: since, planID: plan, type: type, limit: 1000)
        for e in page {
            print(History.cliLine(e)); after = e.id
        }
        fflush(stdout)
        if page.count == 1000 { continue }
        break
      }
    }
    let observer = args.contains("--follow") ? HistoryObserver { drain() } : nil
    drain()
    if let observer, History.available { withExtendedLifetime(observer) { RunLoop.main.run() } }
    exit(History.available ? 0 : 1)
}
/// Detached: its own process group (this process's exit doesn't end it) and its own responsible process (privacy prompts
/// and grants are macrest-run's, DECISIONS 28).
func launchSelf(_ a: [String]) {
    let me = CommandLine.arguments[0].hasPrefix("/") ? CommandLine.arguments[0]
        : Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
    let log = AppPaths.logs.appendingPathComponent((a.count > 1 ? a[1] : "tick") + ".log")
    _ = try? SpawnedProcess.launch(me, a, env: ProcessInfo.processInfo.environment, newProcessGroup: true, outputFile: log.path)
}
func tick() { Scheduler.tick(runner: "") { _, a in launchSelf(a) } }
if args.count >= 2, args[1] == "agent" { Agent().run() }
if args.count >= 2, args[1] == "tick" { tick(); exit(0) }
if args.count >= 3, ["pause", "resume"].contains(args[1]) {
    let config = ConfigStore.load()
    guard !config.loadFailed, let plan = config.plan(matching: args[2]) else {
        FileHandle.standardError.write(Data("no plan \(args[2])\n".utf8)); exit(2)
    }
    guard StableID.isValid(plan.id), History.setPaused(args[1] == "pause", for: plan) else {
        FileHandle.standardError.write(Data("Could not record schedule change for \(plan.name)\n".utf8))
        exit(1)
    }
    print("\(plan.name): scheduled runs \(args[1] == "resume" ? "on" : "paused")")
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
    let id = edited?.id ?? planID(args[2])
    Task { @MainActor in
        exit(await BackupRunner.preflight(planID: id, edited: edited) { print($0); fflush(stdout) })
    }
    dispatchMain()
}
guard args.count >= 3, args[1] == "run" else {
    FileHandle.standardError.write(Data("usage: macrest-run run|preflight <plan>\n".utf8))
    exit(64)
}
let runPlan = planID(args[2])

@MainActor
final class RunnerDelegate: NSObject, NSApplicationDelegate {
    let runner: BackupRunner
    let toast = ToastController()
    var sigterm: DispatchSourceSignal?

    init(planID: String) {
        let i = args.firstIndex(of: "--intent").map { args.index(after: $0) }
        runner = BackupRunner(planID: planID, intentID: i.flatMap { $0 < args.count ? Int64(args[$0]) : nil }, manual: args.contains("--manual"))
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
                    self?.toast.begin(title: "Backup · “\(r.title)”") { [weak self] in self?.stop() }
                },
                onProgress: { [weak self] p in self?.toast.update(p) })
            guard let rec = rec else {  // already running, or halted and still unavailable: this tick is skipped
                let why = runner.quietSkip ?? "\(ConfigStore.load().plan(matching: runPlan)?.name ?? runPlan) is still running"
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
            let (summary, warnings) = rec.parts
            toast.finish(success: warnings.isEmpty, title: warnings.isEmpty ? "Backup complete" : "Backed up, with a heads-up",
                         detail: "“\(rec.title)” · " + summary + (warnings.isEmpty ? "" : "\n" + warnings.joined(separator: " · ")))
            if runner.transition == .resumed {
                Notifier.post("Backup recovered: \(rec.title)", "The backup succeeded after repeated failures.")
            }
            linger = 6
        case .failed where runner.quiet, .couldntStart where runner.quiet:  // still halted: the halt notification said so
            toast.dismiss()
        case .failed, .couldntStart:
            let what = rec.status == .failed ? "Backup failed" : "Backup couldn’t start"
            toast.finish(success: false, title: what, detail: firstLine)
            if runner.transition == .halted {
                Notifier.post("Backups halted: \(rec.title)",
                              "\(HaltPolicy.threshold) runs in a row failed or couldn’t start (\(firstLine)). macrest checks again when scheduling is active.")
            } else if rec.accessIssue != nil {
                // Once per cause: a scheduled run never prompts; it says what to grant, and doesn't repeat itself.
                let previous = History.load().filter { $0.planID == rec.planID && $0.id != rec.id }.first
                if previous?.accessIssue != rec.accessIssue {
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
    let delegate = RunnerDelegate(planID: runPlan)
    let app = NSApplication.shared
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
