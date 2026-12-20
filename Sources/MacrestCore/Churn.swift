import Foundation
import CoreServices

/// How much changed since the last run, from the FSEvents journal (DECISIONS 31). An estimate only: it feeds the
/// "≈ Y new" line, and never decides what restic reads.
public enum Churn {
    /// Where a run started in the journal: the event ID, and each source volume's FSEvents UUID (a new UUID means the
    /// journal was reset or the volume replaced, so the IDs no longer compare).
    public struct Mark: Codable, Equatable {
        public let eventID: UInt64
        public let at: Date
        public let volumes: [String: String]   // source path → volume UUID
        public init(eventID: UInt64, at: Date, volumes: [String: String]) {
            self.eventID = eventID; self.at = at; self.volumes = volumes
        }
    }

    public struct Estimate: Equatable {
        public let bytes: Int64
        public let files: Int
        public let directories: Int
    }

    /// The FSEvents UUID of the volume holding `path`, when that volume keeps an FSEvents journal (local volumes do;
    /// network and FUSE-style mounts such as NFS, SMB and anylinuxfs don't).
    public static func volumeUUID(_ path: String) -> String? {
        var fs = statfs()
        guard statfs(path, &fs) == 0, (fs.f_flags & UInt32(MNT_LOCAL)) != 0 else { return nil }
        var st = stat()
        guard stat(path, &st) == 0, let uuid = FSEventsCopyUUIDForDevice(st.st_dev) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// Taken just before restic starts, so changes made during a run count toward the next one.
    public static func mark(_ paths: [String], at: Date = Date()) -> Mark {
        var vols: [String: String] = [:]
        for p in paths.map(ParentSelection.normalize) { if let u = volumeUUID(p) { vols[p] = u } }
        return Mark(eventID: FSEventsGetCurrentEventId(), at: at, volumes: vols)
    }

    /// Whether the journal can answer for these sources since `mark`: every source still on the same journaled volume.
    public static func usable(_ mark: Mark, paths: [String], currentUUID: (String) -> String? = volumeUUID) -> Bool {
        let ps = paths.map(ParentSelection.normalize)
        return !ps.isEmpty && ps.allSatisfy { p in mark.volumes[p] != nil && currentUUID(p) == mark.volumes[p] }
    }

    /// Directories under `paths` that changed since `mark`, or nil when the journal can't say (history incomplete:
    /// dropped events, must-rescan, root changed, IDs wrapped) or it doesn't answer within `budget`.
    public static func changedDirectories(_ paths: [String], since mark: Mark, budget: TimeInterval = 10) -> Set<String>? {
        final class Box: @unchecked Sendable {
            var dirs = Set<String>()
            var incomplete = false
            let done = DispatchSemaphore(value: 0)
        }
        let box = Box()
        let callback: FSEventStreamCallback = { _, info, count, pathsPtr, flags, _ in
            let box = Unmanaged<Box>.fromOpaque(info!).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(pathsPtr).takeUnretainedValue() as? [String] ?? []
            let bad = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                             | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
                             | kFSEventStreamEventFlagEventIdsWrapped)
            for i in 0..<count {
                let f = flags[i]
                if f & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { box.done.signal(); continue }
                if f & bad != 0 { box.incomplete = true }
                if i < paths.count { box.dirs.insert(ParentSelection.normalize(paths[i])) }
            }
        }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(nil, callback, &ctx, paths.map(ParentSelection.normalize) as CFArray,
                                               FSEventStreamEventId(mark.eventID), 0.05, flags) else { return nil }
        let q = DispatchQueue(label: "macrest.churn")
        FSEventStreamSetDispatchQueue(stream, q)
        guard FSEventStreamStart(stream) else { FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); return nil }
        let answered = box.done.wait(timeout: .now() + budget) == .success
        FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream)
        return q.sync { answered && !box.incomplete ? box.dirs : nil }
    }

    /// New and changed bytes since `mark`: the files in the changed directories modified since the mark (allocated
    /// size, so a sparse image counts for what it holds). Excluded paths are skipped.
    public static func estimate(_ plan: Plan, since mark: Mark, budget: TimeInterval = 10) -> Estimate? {
        guard usable(mark, paths: plan.paths), let dirs = changedDirectories(plan.paths, since: mark, budget: budget) else { return nil }
        let excluded = HeadsUp.excludedPaths(plan)
        let deadline = Date().addingTimeInterval(budget)
        var bytes: Int64 = 0, files = 0, seen = 0
        for dir in dirs where !excluded.contains(where: { dir == $0 || dir.hasPrefix($0 + "/") }) {
            if Date() > deadline { return nil }
            seen += 1
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for name in names {
                var st = stat()
                guard lstat(dir + "/" + name, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
                let changed = max(Double(st.st_mtimespec.tv_sec), Double(st.st_ctimespec.tv_sec))
                if changed >= mark.at.timeIntervalSince1970 - 1 {
                    bytes += min(Int64(st.st_size), Int64(st.st_blocks) * 512)
                    files += 1
                }
            }
        }
        return Estimate(bytes: bytes, files: files, directories: seen)
    }
}
