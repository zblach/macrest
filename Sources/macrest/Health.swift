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

/// Derived per-plan status: live run state first, then the last finished backup.
enum PlanHealth: Equatable {
    case neverRun, queued, running, stopping
    case ok(Date)
    case failed(Date, String)
    /// Several failed runs in a row: scheduled ticks only probe and resume on their own (see StallPolicy).
    case stalled(Date, String, Int)
    case cancelled(Date)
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
        case .stalled(_, _, let n): return "Stalled after \(n) failures"
        case .cancelled(let d): return "Cancelled · \(Self.rel(d))"
        case .overdue(let d): return d.map { "Overdue · last snapshot \(Self.rel($0))" } ?? "Overdue"
        }
    }
    var symbol: String {
        switch self {
        case .neverRun: return "calendar.badge.clock"
        case .queued: return "hourglass"
        case .running: return "arrow.triangle.2.circlepath"
        case .stopping: return "stop.circle.fill"
        case .ok: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .stalled: return "exclamationmark.arrow.circlepath"
        case .cancelled: return "slash.circle"
        case .overdue: return "exclamationmark.triangle"
        }
    }
    var color: Color {
        switch self {
        case .cancelled: return .secondary
        case .neverRun: return .blue
        case .queued, .running, .stopping: return .orange
        case .ok: return .green
        case .failed: return .red
        case .stalled: return .red
        case .overdue: return .yellow
        }
    }
}

/// An SF Symbol that turns continuously while `spinning` (used for "running"). One implementation for every
/// place a run state is shown, so they stay in step. SwiftUI's own `.rotate` effect needs macOS 15.
struct StatusSymbol: View {
    let name: String
    var spinning = false

    var body: some View {
        if spinning { Spinner(name: name) } else { Image(systemName: name) }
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
