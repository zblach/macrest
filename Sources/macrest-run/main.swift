import AppKit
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
        runner = BackupRunner(planID: planID)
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
            toast.finish(success: true, title: "Backup complete", detail: "“\(rec.title)” · \(rec.message)")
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
