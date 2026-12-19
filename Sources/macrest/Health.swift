import AppKit
import SwiftUI
import MacrestCore

/// The operation currently executing. The job handle and progress live here, so they cannot
/// exist without a running operation.
struct ActiveOp {
    var record: OperationRecord
    let job: ResticJob
    var progress: BackupProgress?
}

/// What the app is doing right now. One value instead of four loose fields.
///
///     idle ──start──▶ running ──finish──▶ idle
///                        │
///                        └─stop requested─▶ stopping ──process exits──▶ idle
enum RunState {
    case idle
    case running(ActiveOp)
    case stopping(ActiveOp)

    var active: ActiveOp? {
        switch self {
        case .idle: return nil
        case .running(let a), .stopping(let a): return a
        }
    }
    var isIdle: Bool { if case .idle = self { return true } else { return false } }
    var isStopping: Bool { if case .stopping = self { return true } else { return false } }
    var progress: BackupProgress? {
        if case .running(let a) = self { return a.progress }
        return nil
    }
    func isBackingUp(_ planID: String) -> Bool {
        guard let a = active else { return false }
        return a.record.kind == .backup && a.record.planID == planID
    }
}

/// The one colour map for every status in the app: sidebar, detail header, history rows, menu bar and the legend.
/// Colours say what the user should make of it; see docs/DECISIONS.md (22).
enum Tone: CaseIterable {
    case scheduled, busy, ok, headsUp, needsYou, cancelled, paused, skipped

    var color: Color {
        switch self {
        // System colours only: each adapts to light, dark and Increase Contrast (HIG). Never the user's accent
        // colour: it would make the language vary per machine. Every state also has its own glyph and label,
        // so colour is never the only signal.
        case .scheduled: return .indigo           // nearest adaptive cornflower: a blueprint, nothing yet
        case .busy: return Self.busyColor         // with the spinning arrows
        case .ok: return .green
        case .headsUp: return .orange
        case .needsYou: return .red
        case .cancelled: return .brown            // adaptive "dark red"; red stays reserved for needs-you
        case .paused: return Color(nsColor: .secondaryLabelColor)
        case .skipped: return Color(nsColor: .tertiaryLabelColor)
        }
    }
    /// Shape carries the meaning as well as colour (road-sign logic): octagon = stop, needs you; inverted
    /// triangle = yield, heads-up; square = scheduled; circles = everything routine.
    var symbol: String {
        switch self {
        // SF Symbols throughout. Bare glyphs for routine states; only the two alarm states get a shape.
        case .scheduled: return "calendar.badge.clock"
        case .busy: return "arrow.triangle.2.circlepath"
        case .ok: return "checkmark"
        case .headsUp: return StatusSymbol.yield          // no inverted triangle in SF Symbols: composed
        case .needsYou: return "exclamationmark.octagon.fill"
        case .cancelled: return "xmark"
        case .paused: return "pause"
        case .skipped: return "forward.end"
        }
    }
    /// In progress: yellow in dark mode (10:1), blue in light mode, where system yellow is ~1.3:1 on the sidebar.
    /// Both are system colours, so Increase Contrast still applies.
    static let busyColor = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua,
                                    .accessibilityHighContrastVibrantDark]) != nil ? .systemYellow : .systemBlue
    })

    var label: String {
        switch self {
        case .scheduled: return "Scheduled"
        case .busy: return "In progress"
        case .ok: return "OK"
        case .headsUp: return "Heads-up"
        case .needsYou: return "Needs you"
        case .cancelled: return "Cancelled"
        case .paused: return "Paused"
        case .skipped: return "Skipped"
        }
    }
    var meaning: String {
        switch self {
        case .scheduled: return "Set up and waiting for its first run."
        case .busy: return "macrest is working on it right now."
        case .ok: return "Last run succeeded and the snapshot is recent."
        case .headsUp: return "A run failed or couldn’t start (its reason is shown), or is stalled or overrunning. Usually fixes itself."
        case .needsYou: return "Halted after runs kept failing or couldn’t start, or overdue: no recent snapshot. Won’t fix itself."
        case .cancelled: return "You stopped it."
        case .paused: return "Turned off by you."
        case .skipped: return "A run was deliberately not started."
        }
    }
}

/// Derived per-plan status: live run state first, then the last finished backup.
enum PlanHealth: Equatable {
    case neverRun, queued, running, stopping
    case ok(Date)
    case failed(Date, String)
    /// Setup or a preflight check failed, so restic never ran (DECISIONS 23). Carries the reason.
    case couldntStart(Date, String)
    /// Several failed runs in a row: scheduled ticks only probe and resume on their own (see HaltPolicy).
    case halted(Date, String, Int)
    case cancelled(Date)
    case skipped(Date)
    /// The repository has no recent enough snapshot for this plan (last one at the given date, if any).
    case overdue(Date?)

    private static func rel(_ d: Date) -> String {
        RelativeDateTimeFormatter().localizedString(for: d, relativeTo: Date())
    }

    var text: String {
        switch self {
        case .neverRun: return "Never run"
        case .queued: return "Queued"
        case .running: return "Backing up…"
        case .stopping: return "Stopping…"
        case .ok(let d): return "OK · \(Self.rel(d))"
        case .failed(let d, _): return "Failed · \(Self.rel(d))"
        case .couldntStart(_, let why): return "Couldn’t start · \(why)"
        case .halted(_, _, let n): return "Halted after \(n) failures"
        case .cancelled(let d): return "Cancelled · \(Self.rel(d))"
        case .skipped(let d): return "Skipped · \(Self.rel(d))"
        case .overdue(let d): return d.map { "Overdue · last snapshot \(Self.rel($0))" } ?? "Overdue"
        }
    }
    var symbol: String {
        switch self {
        case .neverRun: return Tone.scheduled.symbol
        case .queued: return "hourglass"
        case .running: return "arrow.triangle.2.circlepath"
        case .stopping: return "stop.circle.fill"
        case .ok: return Tone.ok.symbol
        case .failed, .couldntStart: return Tone.headsUp.symbol
        case .halted: return Tone.needsYou.symbol
        case .cancelled: return Tone.cancelled.symbol
        case .skipped: return Tone.skipped.symbol
        case .overdue: return Tone.needsYou.symbol
        }
    }
    var tone: Tone {
        switch self {
        case .neverRun: return .scheduled
        case .queued, .running, .stopping: return .busy
        case .ok: return .ok
        case .failed, .couldntStart: return .headsUp
        case .halted, .overdue: return .needsYou
        case .cancelled: return .cancelled
        case .skipped: return .skipped
        }
    }
    var color: Color { tone.color }
    /// In progress: the symbol turns.
    var spins: Bool { self == .running }
}

/// The colour key, shown from the ⓘ next to "Backups".
struct LegendView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Tone.allCases, id: \.self) { t in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    StatusSymbol(name: t.symbol).foregroundStyle(t.color).frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(t.label).font(.callout.weight(.semibold)).foregroundStyle(.primary)
                        Text(t.meaning).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 320)
        // Shown from a List section header, whose style (secondary, single line, small caps) must not leak in.
        .textCase(nil)
        .lineLimit(nil)
        .foregroundStyle(.primary)
    }
}

/// An SF Symbol that turns continuously while `spinning` (used for "running"). One implementation for every
/// place a run state is shown, so they stay in step. SwiftUI's own `.rotate` effect needs macOS 15.
struct StatusSymbol: View {
    /// Not an SF Symbol: an inverted (yield) triangle with "!", drawn from two symbols.
    static let yield = "macrest.yield"
    let name: String
    var spinning = false

    var body: some View {
        if name == Self.yield { Yield() }
        else if spinning { Spinner(name: name) }
        else { Image(systemName: name) }
    }

    private struct Yield: View {
        var body: some View {
            Image(systemName: "triangle.fill")
                .rotationEffect(.degrees(180))
                .overlay(alignment: .center) {
                    // Inherits the surrounding font size; sits in the wide (upper) part of the triangle.
                    Image(systemName: "exclamationmark")
                        .fontWeight(.black)
                        .scaleEffect(0.5)
                        .offset(y: -0.12 * 18)
                        .foregroundStyle(.background)
                }
        }
    }

    private struct Spinner: View {
        let name: String
        @State private var angle = 0.0
        var body: some View {
            Image(systemName: name)
                .rotationEffect(.degrees(angle))
                .onAppear {
                    withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) { angle = 360 }
                }
        }
    }
}
