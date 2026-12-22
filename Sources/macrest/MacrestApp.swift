import AppKit
import SwiftUI
import ServiceManagement
import UserNotifications
import MacrestCore

/// Routes notification actions (the pre-start prompt) back to the runner that asked.
final class NotificationResponder: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let p = Notifier.promptAnswer(response) { DispatchQueue.main.async { PreStartPrompt.record(token: p.token, p.answer) } }
        else if let plan = Notifier.plan(of: response) {
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                NotificationCenter.default.post(name: Notifier.openPlan, object: plan)
            }
        }
        done()
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let responder = NotificationResponder()
    private var promptObserver: NSObjectProtocol?

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard !SampleSession.active else { return }
        // Must be set before launch finishes so a response that launched the app is delivered.
        UNUserNotificationCenter.current().delegate = responder
        Notifier.registerPromptCategory()
        promptObserver = DistributedNotificationCenter.default().addObserver(
            forName: PreStartPrompt.question, object: nil, queue: .main) { n in
            guard let plan = n.userInfo?["name"] as? String, let token = n.userInfo?["token"] as? String else { return }
            Notifier.postPrompt(plan: plan, token: token, minutes: n.userInfo?["minutes"] as? Int ?? 5)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let a = DemoLaunch.appearance { NSApp.appearance = NSAppearance(named: a) }
    }
    /// Stay resident in the menu bar as a status item while the app is open.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { SampleSession.active }
}

@main
enum Launch {
    @MainActor static func main() {
        if SampleSession.active {
            do { try DemoSeed.prepareSession() }
            catch { NSApplication.shared.presentError(error); return }
        }
        MacrestApp.main()
    }
}

struct MacrestApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var app = AppState()

    private var menuSymbol: String {
        if let run = app.live.values.sorted(by: { $0.planID < $1.planID }).first {
            return run.stage == .transfer ? "arrow.up.circle" : run.stage.symbol
        }
        if !app.cleaning.isEmpty || !app.operations.isEmpty { return "gearshape" }
        // Only "needs you" (red) changes the glyph; heads-ups stay in the menu.
        let needsYou = app.config.plans.contains { app.state($0).tone == .needsYou }
        return needsYou ? "externaldrive.badge.exclamationmark" : "externaldrive.badge.timemachine"
    }

    var body: some Scene {
        Window("macrest", id: "main") {
            ContentView()
                .environmentObject(app)
                .frame(minWidth: 940, minHeight: 580)
        }
        MenuBarExtra {
            MenuContent().environmentObject(app)
        } label: {
            Image(systemName: menuSymbol)
        }
        Settings { SettingsView().environmentObject(app) }
            .commands {
                CommandGroup(after: .help) {
                    Button("Open Demo") { SampleSession.open() }.disabled(SampleSession.active)
                }
                CommandGroup(replacing: .appInfo) {
                    Button("About macrest") {
                        // Version, build and the commit it came from (with -dirty for a local build).
                        NSApp.orderFrontStandardAboutPanel(options: [
                            .applicationVersion: BuildInfo.releaseTag.map { "Release \($0)" } ?? "Development",
                            .version: BuildInfo.build,
                            .credits: NSAttributedString(string: "Commit \(BuildInfo.commit)\nA native macOS front end for restic. BSD-2-Clause.",
                                                         attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]),
                        ])
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
            }
    }
}

struct MenuContent: View {
    @EnvironmentObject var app: AppState
    @Environment(\.openWindow) private var openWindow

    private var loginBinding: Binding<Bool> {
        Binding(
            get: { SMAppService.mainApp.status == .enabled },
            set: { on in
                if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
            })
    }

    private func name(_ id: String) -> String { app.config.plans.first { $0.id == id }?.displayTitle ?? "Deleted backup" }
    private var liveRuns: [RunStatus] { app.live.values.sorted { $0.planID < $1.planID } }

    var body: some View {
        ForEach(app.config.repositories.filter { app.cleaning.contains($0.key) }, id: \.ref) { repo in
            Text("Cleaning up \(repo.displayName)…")
        }
        if app.cleaning.isEmpty && liveRuns.isEmpty && app.operations.isEmpty {
            Text(app.lastRunSummary)
        }
        ForEach(liveRuns, id: \.planID) { s in
            if s.stopping {
                Text("Stopping “\(name(s.planID))”…")
            } else {
                Label("\(name(s.planID)) · \(s.operation.replacingOccurrences(of: "\n", with: " · "))", systemImage: s.stage.symbol)
                Button("Stop Backup “\(name(s.planID))”") { app.stop(planID: s.planID) }
            }
        }
        ForEach(app.operations) { operation in
            Text("\(operation.kind.rawValue.capitalized) “\(operation.title)”…")
            Button("Stop") { RepositoryOperation.cancel(operation.id) }
        }
        ForEach(app.failedPlans) { p in
            Text("⚠︎ “\(p.displayTitle)” · \(app.state(p).text)")
        }
        ForEach(app.overduePlans) { p in
            Label("“\(p.displayTitle)” · Overdue", systemImage: app.state(p).symbol)
        }
        Divider()
        ForEach(app.config.plans) { p in
            if let waiting = app.waiting(p) { Text(waiting) }
            Button("Back Up “\(p.displayTitle)” Now") { app.backupNow(p) }.disabled(!app.state(p).canStart)
        }
        Divider()
        Button("Open macrest") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        if !SampleSession.active { Toggle("Show in Menu Bar at Login", isOn: loginBinding) }
        Button("Quit macrest") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
