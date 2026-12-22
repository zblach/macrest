import Foundation

/// Only inspect mounts, never walk a network share in the scheduler. Paths in config
/// stay as entered. A run can resolve the same volume at a different mount point.
public struct MountedVolumes {
    let roots: [String: String]

    public init(roots: [String: String]) { self.roots = roots }

    public static func root(_ path: String) -> String? {
        guard path.hasPrefix("/Volumes/"), let name = path.dropFirst(9).split(separator: "/").first else { return nil }
        return "/Volumes/" + name
    }

    public static func current() -> Self {
        var roots = [String: String]()
        for url in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? [] {
            guard root(url.path) == url.path else { continue }
            let local = try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal
            let id = local == true ? try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString : nil
            roots[url.path] = id ?? ""
        }
        return Self(roots: roots)
    }

    public func identity(_ path: String) -> String? {
        guard let root = Self.root(path), let id = roots[root], !id.isEmpty else { return nil }
        return id
    }

    func resolve(_ path: String, id: String?) -> String? {
        guard let root = Self.root(path) else { return path }
        guard let id else { return roots[root] == nil ? nil : path }
        let matches = roots.filter { $0.value == id }
        guard matches.count == 1, let actual = matches.keys.first else { return nil }
        return actual + path.dropFirst(root.count)
    }

    public func missing(_ plan: Plan) -> String? {
        for path in plan.paths where resolve(path, id: plan.volumeIDs[path]) == nil {
            return Self.root(path).map { String($0.dropFirst(9)) }
        }
        if resolve(plan.repo.uri, id: plan.repo.volumeID) == nil { return plan.repo.displayName }
        return nil
    }

    func resolved(_ plan: Plan) throws -> Plan {
        if let name = missing(plan) { throw PreflightError("Waiting for " + name) }
        var copy = plan
        copy.paths = try plan.paths.map { path in
            guard let actual = resolve(path, id: plan.volumeIDs[path]) else { throw PreflightError("Waiting for " + path) }
            return actual
        }
        copy.excludes = plan.excludes.map { pattern in
            guard let root = Self.root(pattern), let path = plan.paths.first(where: { Self.root($0) == root }),
                  let actual = resolve(root, id: plan.volumeIDs[path]) else { return pattern }
            return actual + pattern.dropFirst(root.count)
        }
        return copy
    }
}

extension Repo {
    public var argumentProblem: String? {
        let reserved = ["--repo", "--repository-file", "--password-file", "--password-command", "--no-lock", "--json", "--host", "--tag", "--parent", "--dry-run", "--group-by"]
        for flag in flags {
            if flag == "--" || flag.hasPrefix("-r") || flag.hasPrefix("-H") || reserved.contains(where: { flag == $0 || flag.hasPrefix($0 + "=") }) {
                return "macrest manages repository selection, locking and snapshot identity. Remove \(flag)."
            }
        }
        if env.keys.contains("RESTIC_REPOSITORY") || env.keys.contains("RESTIC_REPOSITORY_FILE") { return "Set the repository in Destination." }
        return nil
    }

    func mountedURI() throws -> String {
        guard MountedVolumes.root(uri) != nil else { return uri }
        guard let path = MountedVolumes.current().resolve(uri, id: volumeID) else {
            throw PreflightError("Waiting for " + displayName)
        }
        return path
    }
}

extension Plan {
    public var usesVolume: Bool { (paths + [repo.uri]).contains { MountedVolumes.root($0) != nil } }
    public var missingVolume: String? { usesVolume ? MountedVolumes.current().missing(self) : nil }

    /// A deliberately narrow set of backup-only options. No other positional
    /// parameters or changes to identity, output, source selection or locking.
    public static func flagProblem(_ args: [String]) -> String? {
        for arg in args {
            if ["--force", "--ignore-ctime", "--ignore-inode", "--with-atime", "--no-scan"].contains(arg) { continue }
            if arg.hasPrefix("--read-concurrency="), let n = Int(arg.dropFirst("--read-concurrency=".count)), n > 0 { continue }
            return "Unsupported backup option “\(arg)”"
        }
        return nil
    }
}

extension Config {
    public func rotation(for plan: Plan) -> [Plan] {
        guard let group = plan.rotationID else { return plans.filter { $0.id == plan.id } }
        return plans.filter { $0.rotationID == group }
    }

    func rotationMembers(_ draft: Plan, destinations: [String], now: Date = Date()) -> [Plan] {
        let old = rotation(for: draft)
        guard !destinations.isEmpty, Set(destinations).count == destinations.count,
              destinations.allSatisfy({ repository($0) != nil }) else { return [] }
        let group = destinations.count > 1 ? (draft.rotationID ?? StableID.new()) : nil
        return destinations.compactMap { ref in
            guard let repo = repository(ref) else { return nil }
            let previous = old.first { $0.repositoryID == ref }
            var member = draft
            member.repositoryID = ref
            member.repo = repo
            member.id = previous?.id ?? StableID.new()
            member.legacyNames = previous?.legacyNames ?? []
            member.rotationID = group
            member.legacyPaused = previous?.legacyPaused ?? false
            if let previous, previous.schedule == draft.schedule {
                member.scheduleStart = previous.scheduleStart
            } else { member.scheduleStart = now }
            if let previous, previous.id != draft.id {
                member.retentionPaused = previous.retentionPaused
                member.adoptionTags = previous.adoptionTags ?? previous.extraTags
            } else if previous == nil && ref != draft.repositoryID { member.adoptionTags = [] }
            return member
        }
    }
}

extension Plan {
    public var displayTitle: String { rotationID == nil ? name : name + " · " + repo.displayName }
}
