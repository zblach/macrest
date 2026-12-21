import SwiftUI

enum CopyText {
    // The helper executable lives beside the app executable, including when launched directly by launchd.
    static let bundle: Bundle = {
        let app = Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if let app, app.pathExtension == "app", let bundle = Bundle(url: app) { return bundle }
        return .main
    }()
    static func get(_ key: String, _ fallback: String, _ args: CVarArg...) -> String {
        let format = bundle.localizedString(forKey: key, value: fallback, table: nil)
        return args.isEmpty ? format : String(format: format, locale: Locale.current, arguments: args)
    }
}

public enum BackupStage: Int, Codable, CaseIterable {
    case prepare, transfer, finish
    public var label: String { [CopyText.get("stage.prepare", "Prepare"), CopyText.get("stage.transfer", "Back up"), CopyText.get("stage.finish", "Finish")][rawValue] }
    public var title: String { [CopyText.get("title.prepare", "Preparing backup"), CopyText.get("title.transfer", "Backing up"), CopyText.get("title.finish", "Finishing backup")][rawValue] }
    public var symbol: String { ["magnifyingglass", "arrow.up", "gearshape"][rawValue] }
    public var color: Color { self == .transfer ? .yellow : .blue }
}

extension RunStatus {
    public var stage: BackupStage { progress?.stage ?? .prepare }
    public var operation: String { progress.map(ProgressText.toast) ?? BackupStage.prepare.title }
}

/// Static glyph with an independent activity ring. The stage remains legible without motion.
public struct StageIcon: View {
    let stage: BackupStage
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduce
    public init(_ stage: BackupStage, size: CGFloat) { self.stage = stage; self.size = size }
    public var body: some View {
        ZStack {
            Circle().stroke(lineWidth: 2).opacity(0.2)
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduce)) { time in
                Circle().trim(from: 0, to: 0.68).stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(reduce ? 0 : time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) * 180))
            }
            Image(systemName: stage.symbol).font(.system(size: size * 0.53, weight: .semibold))
        }
        .foregroundStyle(stage.color).frame(width: size, height: size)
        .accessibilityElement(children: .ignore).accessibilityLabel(stage.title)
    }
}
public enum BackupPhase: String, Codable, CaseIterable {
    case index, scanning, checking, uploading, finalizing, saving, retention, reclaiming, refreshing, waitingCleanup, waitingBackup, destination, repository, sources, parent, headsUp
    public var label: String {
        switch self {
        case .index: return CopyText.get("phase.index", "Loading index")
        case .scanning: return CopyText.get("phase.scanning", "Scanning")
        case .checking: return CopyText.get("phase.checking", "Checking unchanged files")
        case .uploading: return CopyText.get("phase.uploading", "Uploading new data")
        case .finalizing: return CopyText.get("phase.finalizing", "Finishing upload")
        case .saving: return CopyText.get("phase.saving", "Saving snapshot")
        case .retention: return CopyText.get("phase.retention", "Applying retention")
        case .reclaiming: return CopyText.get("phase.reclaiming", "Reclaiming space")
        case .refreshing: return CopyText.get("phase.refreshing", "Refreshing snapshots")
        case .waitingCleanup: return CopyText.get("phase.waitingCleanup", "Waiting for cleanup")
        case .waitingBackup: return CopyText.get("phase.waitingBackup", "Waiting for another backup")
        case .destination: return CopyText.get("phase.destination", "Checking destination")
        case .repository: return CopyText.get("phase.repository", "Opening destination")
        case .sources: return CopyText.get("phase.sources", "Reading sources")
        case .parent: return CopyText.get("phase.parent", "Finding previous snapshot")
        case .headsUp: return CopyText.get("phase.headsUp", "Checking for large disk images and mounted drives")
        }
    }
    public var stage: BackupStage {
        switch self {
        case .scanning, .checking, .uploading: return .transfer
        case .finalizing, .saving, .retention, .reclaiming, .refreshing: return .finish
        case .index, .waitingCleanup, .waitingBackup, .destination, .repository, .sources, .parent, .headsUp: return .prepare
        }
    }
    public var waiting: Bool { self == .waitingBackup || self == .waitingCleanup }
}
