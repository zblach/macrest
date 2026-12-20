import AppKit
import SwiftUI
import MacrestCore

@MainActor
final class ToastModel: ObservableObject {
    enum Phase { case running, success, failure }
    @Published var phase: Phase = .running
    @Published var title = ""
    @Published var detail = ""
    @Published var fraction: Double?
    @Published var cancellable = false
    var onCancel: (() -> Void)?
    /// Hides the toast; the backup keeps running (the app shows its progress).
    var onDismiss: (() -> Void)?
    /// Opens the macrest app (the full progress card, with Stop).
    var onOpen: (() -> Void)?
}

struct ToastView: View {
    @ObservedObject var model: ToastModel

    /// The app icon (from the bundle) with a status badge once the run has finished.
    private var badge: (symbol: String, color: Color)? {
        switch model.phase {
        case .running: return nil
        case .success: return ("checkmark.circle.fill", .green)
        case .failure: return ("exclamationmark.triangle.fill", .orange)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 50, height: 50)
                .overlay(alignment: .bottomTrailing) {
                    if let b = badge {
                        Image(systemName: b.symbol)
                            .font(.system(size: 18))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, b.color)
                            .background(Circle().fill(.white).padding(2))
                            .offset(x: 4, y: 4)
                    }
                }

            VStack(alignment: .leading, spacing: 5) {
                Text(model.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                if model.phase == .running {
                    if let f = model.fraction {
                        ProgressView(value: min(max(f, 0), 1)).progressViewStyle(.linear)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                Text(model.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            // Fixed-width panel: without this the content is centred and the slack splits into gaps on both sides.
            Spacer(minLength: 0)
            // ⓧ only hides the toast; the backup keeps running. Stopping is in the app and the menu bar
            // ("Stop Backup"); clicking the toast opens the app on this backup.
            Button { model.onDismiss?() } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 15))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Hide; the backup keeps running")
            .accessibilityLabel("Hide notification")
        }
        .padding(.horizontal, 14)
        .frame(width: 380, height: 88)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { model.onOpen?() }
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.14)))
    }
}

/// Time Machine–style banner: slides in at the top-right, shows live progress, auto-dismisses.
@MainActor
final class ToastController {
    let model = ToastModel()
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?
    private let size = NSSize(width: 380, height: 88)

    func begin(title: String, onCancel: (() -> Void)?) {
        model.phase = .running
        model.title = title
        model.detail = "Preparing…"
        model.fraction = nil
        model.onCancel = onCancel
        model.cancellable = onCancel != nil
        present()
    }

    func update(_ p: BackupProgress) {
        guard model.phase == .running else { return }
        // What restic is doing, not just a number (DECISIONS 30): no bar while it scans, never a bar going backwards.
        model.fraction = ProgressText.fraction(p)
        let activity = ProgressText.activity(p)
        model.detail = ProgressText.headline(p) + (activity.isEmpty ? "" : "\n" + activity)
    }

    func finish(success: Bool, title: String, detail: String) {
        model.phase = success ? .success : .failure
        model.title = title
        model.detail = detail
        model.fraction = 1
        model.cancellable = false
        present()
        scheduleHide(after: success ? 5 : 10)
    }

    func fail(title: String, detail: String) {
        begin(title: title, onCancel: nil)
        finish(success: false, title: title, detail: detail)
    }

    func stopping() {
        model.detail = "Stopping…"
        model.cancellable = false
    }

    func dismiss() { hide() }

    init() {
        model.onDismiss = { [weak self] in self?.hide() }
        model.onOpen = {
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Identity.bundleID) {
                NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }

    // MARK: panel

    private func frame(offsetX: CGFloat = 0) -> NSRect {
        let vf = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        return NSRect(x: vf.maxX - size.width - 14 + offsetX, y: vf.maxY - size.height - 10,
                      width: size.width, height: size.height)
    }

    private func present() {
        hideTask?.cancel()
        if panel == nil {
            let host = NSHostingView(rootView: ToastView(model: model))
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.contentView = host
            // Demo data only (MACREST_HOME set): MACREST_APPEARANCE=light|dark, for screenshots, like the app.
            let env = ProcessInfo.processInfo.environment
            if !(env["MACREST_HOME"] ?? "").isEmpty, let a = env["MACREST_APPEARANCE"] {
                p.appearance = NSAppearance(named: a == "dark" ? .darkAqua : .aqua)
            }
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .statusBar
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel = p
        }
        guard let p = panel else { return }
        if !p.isVisible {
            p.setFrame(frame(offsetX: 48), display: false)
            p.alphaValue = 0
            p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                p.animator().setFrame(frame(), display: true)
                p.animator().alphaValue = 1
            }
        } else {
            p.setFrame(frame(), display: true)
            p.alphaValue = 1
        }
    }

    private func scheduleHide(after seconds: Double) {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { self?.hide() }
        }
    }

    private func hide() {
        hideTask?.cancel()
        guard let p = panel, p.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            p.animator().setFrame(frame(offsetX: 48), display: true)
            p.animator().alphaValue = 0
        }, completionHandler: { p.orderOut(nil) })
    }

    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    static func remaining(_ s: Double) -> String {
        if s < 60 { return "less than a minute left" }
        if s < 3600 { return "about \(Int((s / 60).rounded())) min left" }
        return String(format: "about %.1f hr left", s / 3600)
    }
}
