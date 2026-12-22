import AppKit
import SwiftUI
import MacrestCore

/// Colours for the core's status vocabulary (DECISIONS 22). Everything else about a status (label, meaning, glyph,
/// text) comes from MacrestCore, so every front end says the same thing.
extension Tone {
    var color: Color {
        switch self {
        case .scheduled, .paused, .cancelled, .skipped: return .secondary
        case .busy: return .blue
        case .ok: return .green
        case .headsUp: return .orange
        case .needsYou: return .red
        }
    }
}

extension PlanHealth {
    var color: Color { isOverdue ? Self.overdueColor : tone.color }

    // Mute the hourglass without making it translucent against the sidebar.
    private static let overdueColor = Color(nsColor: NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor.systemOrange.blended(withFraction: 0.4, of: dark ? .systemGray : .darkGray) ?? .systemOrange
    })
}

extension PlanState {
    var color: Color { paused ? Tone.paused.color : health.color }
}

/// The colour key, shown from the ⓘ next to "Backups".
struct LegendView: View {
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
            ForEach([Tone.scheduled, .busy, .ok], id: \.self) { t in
                row(t.symbol, t.color, t.label, t.meaning)
            }
            Divider()
            let overdue = PlanHealth.overdue(nil)
            row(overdue.symbol, overdue.color, "Overdue", "No recent snapshot")
            ForEach([Tone.headsUp, .needsYou], id: \.self) { t in
                row(t.symbol, t.color, t.label, t.meaning)
            }
            Divider()
            ForEach([Tone.paused, .cancelled, .skipped], id: \.self) { t in
                row(t.symbol, t.color, t.label, t.meaning)
            }
        }
        .padding(14)
        .fixedSize()
        // Shown from a List section header, whose style (secondary, single line, small caps) must not leak in.
        .textCase(nil)
        .lineLimit(nil)
        .foregroundStyle(.primary)
    }

    private func row(_ symbol: String, _ color: Color, _ title: String, _ detail: String) -> some View {
        GridRow {
            StatusSymbol(name: symbol).foregroundStyle(color).frame(width: 18)
            Text(title).font(.callout.weight(.medium))
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// An SF Symbol that turns continuously while `spinning` (used for "running"). One implementation for every
/// place a run state is shown, so they stay in step. SwiftUI's own `.rotate` effect needs macOS 15.
struct StatusSymbol: View {
    /// Not an SF Symbol: an inverted (yield) triangle with "!", drawn from two symbols.
    static let yield = Tone.yieldSymbol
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
        @Environment(\.accessibilityReduceMotion) private var reduce
        @State private var angle = 0.0
        var body: some View {
            Image(systemName: name)
                .rotationEffect(.degrees(reduce ? 0 : angle))
                .onAppear {
                    withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) { angle = 360 }
                }
        }
    }
}
