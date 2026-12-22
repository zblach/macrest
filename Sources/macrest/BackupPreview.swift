import AppKit
import SwiftUI
import MacrestCore

/// Launch the normal UI in a separate process with a disposable data home.
enum SampleSession {
    static let active = CommandLine.arguments.contains("--demo")

    @MainActor static func open() {
        let launch = NSWorkspace.OpenConfiguration()
        launch.createsNewApplicationInstance = true
        launch.arguments = ["--demo"]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: launch) { _, error in
            if let error { DispatchQueue.main.async { NSApp.presentError(error) } }
        }
    }
}

struct BackupPreview: View {
    let plan: Plan
    let commands: MacrestCore.Commands
    @Environment(\.dismiss) private var dismiss
    @State private var running = false
    @State private var message = ""
    @State private var result: Int32?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Preview “\(plan.displayTitle)”").font(.headline)
            Text("restic will read your source files and contact \(plan.repo.displayName). It won’t save a snapshot or run cleanup.")
            if running {
                HStack { ProgressView().controlSize(.small); Text(message) }
            } else if let result {
                Label(result == 0 ? "Preview complete" : result == 3 ? "Incomplete preview" : "Preview failed",
                      systemImage: result == 0 ? "checkmark" : "exclamationmark.triangle")
                Text(message).textSelection(.enabled).lineLimit(8)
            }
            HStack {
                Spacer()
                Button(running ? "Cancel" : "Close") { dismiss() }.keyboardShortcut(.cancelAction)
                if !running && result == nil {
                    Button("Run Preview") { running = true }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20).frame(width: 430)
        .task(id: running) {
            guard running else { return }
            var last = ""
            do {
                let code = try await commands.runRunner(["run", plan.id, "--dry-run"], env: [:]) { line in
                    last = line
                    Task { @MainActor in if running { message = line } }
                }
                guard !Task.isCancelled else { return }
                result = code
                message = last.isEmpty ? "No preview was returned." : last
            } catch {
                result = 1
                message = error.localizedDescription
            }
            running = false
        }
    }
}
