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
        // Must be set before launch finishes so a response that launched the app is delivered.
        UNUserNotificationCenter.current().delegate = responder
        Notifier.registerPromptCategory()
        promptObserver = DistributedNotificationCenter.default().addObserver(
            forName: PreStartPrompt.question, object: nil, queue: .main) { n in
            guard let plan = n.userInfo?["plan"] as? String, let token = n.userInfo?["token"] as? String else { return }
            Notifier.postPrompt(planID: plan, token: token, minutes: n.userInfo?["minutes"] as? Int ?? 5)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let a = DemoLaunch.appearance { NSApp.appearance = NSAppearance(named: a) }
    }
    /// Stay resident in the menu bar as a status item while the app is open.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct MacrestApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var app = AppState()

    private var menuSymbol: String {
        if !app.live.isEmpty || !app.run.isIdle { return "arrow.triangle.2.circlepath" }
        // Only "needs you" (red) changes the glyph; heads-ups stay in the menu.
        let needsYou = app.config.plans.contains { $0.enabled && app.health(of: $0).tone == .needsYou }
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
                CommandGroup(replacing: .appInfo) {
                    Button("About macrest") {
                        // Version, build and the commit it came from (with -dirty for a local build).
                        NSApp.orderFrontStandardAboutPanel(options: [
                            .applicationVersion: "\(BuildInfo.version) (build \(BuildInfo.build))",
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

    private var liveRuns: [RunStatus] { app.live.values.sorted { $0.planID < $1.planID } }

    var body: some View {
        if liveRuns.isEmpty && app.run.isIdle {
            Text(app.lastRunSummary)
        }
        ForEach(liveRuns, id: \.planID) { s in
            if s.stopping {
                Text("Stopping “\(s.planID)”…")
            } else {
                if let p = s.progress, p.totalBytes > 0 {
                    Text("Backing up “\(s.planID)” — " + (ProgressText.fraction(p).map { "\(Int($0 * 100))%" } ?? (p.phase ?? "working")))
                } else {
                    Text("Backing up “\(s.planID)”…")
                }
                Button("Stop Backup “\(s.planID)”") { app.stop(planID: s.planID) }
            }
        }
        if let a = app.run.active {
            Text("\(a.record.kind.rawValue.capitalized) “\(a.record.title)”\(app.run.isStopping ? " — stopping…" : "…")")
            if !app.run.isStopping { Button("Stop") { app.cancelCurrent() } }
        }
        ForEach(app.failedPlans) { p in
            Text("⚠︎ “\(p.id)”: last backup failed")
        }
        ForEach(app.overduePlans) { p in
            Text("⚠︎ “\(p.id)”: no recent snapshot")
        }
        Divider()
        ForEach(app.config.plans) { p in
            Button("Back Up “\(p.id)” Now") { app.backupNow(p) }.disabled(app.isBackingUp(p))
        }
        Divider()
        Button("Open macrest") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Toggle("Show in Menu Bar at Login", isOn: loginBinding)
        Button("Quit macrest") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
