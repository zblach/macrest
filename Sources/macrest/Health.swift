import AppKit
import SwiftUI
import MacrestCore

/// Colours for the core's status vocabulary (DECISIONS 22). Everything else about a status (label, meaning, glyph,
/// text) comes from MacrestCore, so every front end says the same thing.
extension Tone {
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
    /// In progress: yellow in dark mode (10:1), blue in light mode, where system yellow is ~1.3:1 on the sidebar.
    /// Both are system colours, so Increase Contrast still applies.
    static let busyColor = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua,
                                    .accessibilityHighContrastVibrantDark]) != nil ? .systemYellow : .systemBlue
    })
}

extension PlanHealth {
    var color: Color { tone.color }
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
