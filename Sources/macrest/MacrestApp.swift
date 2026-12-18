import AppKit
import SwiftUI
import ServiceManagement
import MacrestCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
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
        return app.failedPlans.isEmpty && app.overduePlans.isEmpty ? "externaldrive.badge.timemachine" : "externaldrive.badge.exclamationmark"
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
                    Text("Backing up “\(s.planID)” — \(Int(p.percent * 100))%")
                } else {
                    Text("Backing up “\(s.planID)”…")
                }
                Button("Stop “\(s.planID)”") { app.stop(planID: s.planID) }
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
        ForEach(app.config.plans.filter { !$0.restoreOnly }) { p in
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
