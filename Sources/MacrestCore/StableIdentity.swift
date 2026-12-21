import Foundation

/// Identity is generated, never typed (DECISIONS 37). Every plan and repository has a UUID, made once and kept in the
/// config; history, locks, live files, slot claims, Keychain slots and restic's `plan-id:` tag are keyed on it. The
/// name is a label and can change at any time.
public enum StableID {
    public static func new() -> String { UUID().uuidString.lowercased() }
    public static func isValid(_ s: String) -> Bool { UUID(uuidString: s) != nil }
}

/// One old key and the id that replaced it, recorded as an `identity` event so the write-once log keeps reading right:
/// rows filed under the old key are never rewritten, they are read as the new id.
public struct IdentityAlias: Equatable {
    public enum Kind: String { case plan, repository }
    public let kind: Kind
    public let was: String
    public let id: String
    public init(kind: Kind, was: String, id: String) { self.kind = kind; self.was = was; self.id = id }
}

extension Config {
    public var needsIdentities: Bool {
        plans.contains { !StableID.isValid($0.id) } || repositories.contains { !StableID.isValid($0.id) }
    }

    /// Gives every plan and repository from an earlier build its id, remembering the keys it used to be filed under.
    /// `known`: aliases already in the log, reused so a conversion that was cut short (or a config restored from a
    /// backup) ends up with the same ids. Pure: the caller records the aliases and saves.
    public mutating func assignIdentities(known: [IdentityAlias] = []) -> [IdentityAlias] {
        var made: [IdentityAlias] = []
        func id(_ kind: IdentityAlias.Kind, _ was: String) -> String {
            known.first { $0.kind == kind && $0.was == was }?.id ?? StableID.new()
        }
        var newRepos = repositories, newPlans = plans
        for i in newRepos.indices where !StableID.isValid(newRepos[i].id) {
            let ref = newRepos[i].ref, key = newRepos[i].key
            newRepos[i].id = id(.repository, ref)
            newRepos[i].legacyKeys = key == ref ? [key] : [key, ref]
            for j in newPlans.indices where newPlans[j].repositoryID == ref {
                newPlans[j].repositoryID = newRepos[i].id
                newPlans[j].repo = newRepos[i]
            }
            for was in newRepos[i].legacyKeys { made.append(IdentityAlias(kind: .repository, was: was, id: newRepos[i].id)) }
            // the repository as a whole is observed under "repo:<ref>", in the plan column
            made.append(IdentityAlias(kind: .plan, was: "repo:" + ref, id: "repo:" + newRepos[i].id))
        }
        for j in newPlans.indices where !StableID.isValid(newPlans[j].id) {
            let was = newPlans[j].id
            newPlans[j].id = id(.plan, was)
            newPlans[j].legacyNames = [was]
            made.append(IdentityAlias(kind: .plan, was: was, id: newPlans[j].id))
        }
        repositories = newRepos
        plans = newPlans
        return made.filter { a in !known.contains { $0.kind == a.kind && $0.was == a.was } }
    }

    /// A plan by id, current name, or the name it had before ids (command line only; code uses ids).
    public func plan(matching s: String) -> Plan? {
        plans.first { $0.id == s } ?? plans.first { $0.name == s } ?? plans.first { $0.legacyNames.contains(s) }
    }
    public func repository(matching s: String) -> Repo? {
        repository(s) ?? repositories.first { $0.displayName == s } ?? repositories.first { $0.legacyKeys.contains(s) }
    }

    /// Why a plan can't be called `name`, or nil. Names only have to be tellable apart; nothing is keyed on them.
    public func nameProblem(_ name: String, planID: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { return nil }  // incomplete, not wrong: Save is disabled
        if n.count > 64 { return "Use at most 64 characters." }
        if n.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return "Use plain text on one line." }
        let group = plans.first { $0.id == planID }?.rotationID
        if plans.contains(where: { $0.id != planID && (group == nil || $0.rotationID != group) && $0.name.caseInsensitiveCompare(n) == .orderedSame }) { return "Another backup has this name." }
        return nil
    }

    /// The saved repository a request is about: macrest's stored values are read only for one with the same location
    /// and flags (DECISIONS 24), and only from the slots the config, not the request, says are its own.
    func saved(_ repo: Repo) -> Repo? {
        let same = repositories.filter { $0.key == repo.key && $0.volumeID == repo.volumeID && $0.flags == repo.flags }
        return same.first { $0.ref == repo.ref } ?? same.first
    }
}

extension Repo {
    /// This repository with a saved one's slots: which slots to read is the config's to say, never the request's.
    func filed(as saved: Repo?) -> Repo {
        guard let s = saved else { return self }
        var r = self; r.id = s.id; r.legacyKeys = s.legacyKeys
        return r
    }
}

/// Converts an earlier build's config once (macrest-run only). Aliases go into the log first, then the config is
/// saved, so an interruption in between only means doing it again with the same ids. The old file is kept next to it.
public enum StableIdentity {
    @discardableResult
    public static func convert() -> Bool {
        guard !History.readOnly, ConfigStore.load().needsIdentities else { return false }
        // Overlapping starts (a tick, the app's launch): one converts, the others find it done.
        let fd = open(AppPaths.runDir.appendingPathComponent("identity.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        var config = ConfigStore.load()
        guard !config.loadFailed, config.needsIdentities else { return false }
        // A backup started by the earlier build holds a lock under the old name; wait for a later start.
        guard !config.plans.contains(where: { RunLock.isHeld(AppPaths.lock($0.id)) }) else { return false }
        History.ensureExists()
        let made = config.assignIdentities(known: History.identityAliases())
        let kept = AppPaths.support.appendingPathComponent("config-before-ids.json")
        if !FileManager.default.fileExists(atPath: kept.path) { try? FileManager.default.copyItem(at: AppPaths.config, to: kept) }
        History.append(aliases: made)
        ConfigStore.save(config)
        return true
    }
}
