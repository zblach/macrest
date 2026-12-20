import Foundation

/// One background item decides when backups run (DECISIONS 20, amended): macrest's bundled agent starts
/// `macrest-run tick` every minute; the tick reads the config and the log, and starts what is due. There are no
/// per-plan launchd jobs to generate, keep in step, or find modified.
public enum Scheduler {
    public static let agentLabel = Identity.bundleID + ".tick"
    public static let plistName = agentLabel + ".plist"
    /// How far back a tick looks for missed slots (a month covers a monthly schedule).
    public static let lookback: TimeInterval = 35 * 86400
    /// With nothing in the log yet, only slots this recent count (a new plan doesn't catch up on its past).
    public static let freshStart: TimeInterval = 120

    /// Slot times in (after, through], oldest first.
    public static func slots(_ s: Schedule, after from: Date, through to: Date, calendar: Calendar = .current) -> [Date] {
        guard s.isValid, from < to else { return [] }
        var out: [Date] = []
        var t = from
        while out.count < 5000, let n = s.next(after: t, calendar: calendar), n <= to {
            out.append(n); t = n
        }
        return out
    }

    public struct Decision: Equatable {
        public var run: Date?
        public var skipped: [Date] = []
        /// Skipped by the answer to the pre-start question.
        public var skippedAtPrompt: Date?
        public init(run: Date? = nil, skipped: [Date] = [], skippedAtPrompt: Date? = nil) {
            self.run = run; self.skipped = skipped; self.skippedAtPrompt = skippedAtPrompt
        }
    }

    /// The slot whose pre-start question is due now (askFirst plans, `PreStartPrompt.lead` before the slot), unless it
    /// was asked already.
    public static func promptDue(_ plan: Plan, asked: Set<Date>, now: Date, calendar: Calendar = .current) -> Date? {
        guard plan.enabled, plan.askFirst, plan.schedule.isValid,
              let n = plan.schedule.next(after: now, calendar: calendar), n.timeIntervalSince(now) <= PreStartPrompt.lead,
              !asked.contains(n) else { return nil }
        return n
    }

    /// What a tick does for one plan. `covered`: the latest slot already decided (run or skipped) in the log.
    /// `lastAttempt`: when the plan last started at all. Several slots missed while the Mac slept or was off become
    /// one run for the most recent, and the rest are recorded as skipped.
    /// `answers`: the pre-start question's answers by slot. No answer means run on time; Run Now starts the upcoming
    /// slot early (and covers it); Postpone holds the slot for `PreStartPrompt.postponeBy`; Skip records it skipped.
    public static func decide(_ plan: Plan, covered: Date?, lastAttempt: Date?, now: Date,
                              answers: [Date: PreStartPrompt.Answer] = [:], calendar: Calendar = .current) -> Decision {
        guard plan.enabled, plan.schedule.isValid else { return Decision() }
        let since = max(covered ?? lastAttempt ?? now.addingTimeInterval(-freshStart), now.addingTimeInterval(-lookback))
        let due = slots(plan.schedule, after: since, through: now, calendar: calendar)
        guard let last = due.last else {
            // Run Now, ahead of the slot
            if let n = plan.schedule.next(after: now, calendar: calendar), answers[n] == .run, n > (covered ?? .distantPast) {
                return Decision(run: n)
            }
            return Decision()
        }
        let older = Array(due.dropLast())
        switch answers[last] {
        case .skip?: return Decision(skipped: older, skippedAtPrompt: last)
        case .postpone? where now < last.addingTimeInterval(PreStartPrompt.postponeBy): return Decision(skipped: older)
        default: return Decision(run: last, skipped: older)
        }
    }

    // MARK: the background item's state, as System Settings › Login Items shows it

    public enum AgentStatus: Equatable { case enabled, requiresApproval, notRegistered, notFound }
    public enum State: Equatable {
        case on
        case off(String)
        public var isOn: Bool { self == .on }
        public var text: String {
            switch self { case .on: return "on"; case .off(let why): return "off (\(why))" }
        }
    }
    /// Why this copy of the app can't own scheduling right now (empty: it can).
    public static func blockers(configLoadFailed: Bool, demo: Bool, bundlePath: String) -> [String] {
        if configLoadFailed {
            return ["config.json could not be read and was moved to config.json.bak. Schedules are untouched, and changes are not saved until it is fixed."]
        }
        if demo { return ["Demo data (MACREST_HOME is set): scheduling is inactive and the background item is untouched."] }
        if !bundlePath.hasSuffix(".app") { return ["Not running from a built .app bundle, so scheduling is inactive. Build with scripts/build-app.sh."] }
        if let p = Plan.installProblem(bundlePath: bundlePath) { return [p] }
        return []
    }
    /// Whether scheduling can be set up at all (a broken config still lets the agent run: the tick reads nothing then).
    public static func canRegister(_ blockers: [String], configLoadFailed: Bool) -> Bool { blockers.isEmpty || configLoadFailed }

    /// Records the background item's state as observed, when it changed, so history explains a gap.
    public static func recordObserved(_ st: State) {
        var d: [String: String] = ["state": st.isOn ? "on" : "off"]
        if !st.isOn { d["reason"] = st.text }
        let last = History.events(type: "scheduler").last.flatMap { try? JSONSerialization.jsonObject(with: Data($0.payload.utf8)) as? [String: String] }
        guard last != d, let data = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]) else { return }
        History.append(events: [History.Event(at: Date(), planID: nil, repoKey: "", type: "scheduler", payload: String(decoding: data, as: UTF8.self))])
    }

    public static func state(_ s: AgentStatus) -> State {
        switch s {
        case .enabled: return .on
        case .requiresApproval: return .off("turned off in System Settings › General › Login Items")
        case .notRegistered: return .off("not set up")
        case .notFound: return .off("macrest's background item is missing from this copy of the app")
        }
    }

    // MARK: retiring the per-plan agents of earlier builds

    public static let legacyPrefixes = [Identity.bundleID + ".plan.", Identity.bundleID + ".cleanup."]
    /// Only our own old agents: `<bundle id>.plan.*` and `<bundle id>.cleanup.*` plists, nothing else.
    public static func legacyLabels(_ files: [String]) -> [String] {
        files.filter { f in f.hasSuffix(".plist") && legacyPrefixes.contains { f.hasPrefix($0) } }
            .map { String($0.dropLast(".plist".count)) }
    }

    /// Boots out and deletes earlier builds' per-plan and cleanup agents. One whose backup is running is left for a
    /// later tick (booting it out would kill the run). Returns the labels removed.
    @discardableResult
    public static func removeLegacyAgents() -> [String] {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var removed: [String] = []
        for label in legacyLabels(files) {
            let id = label.hasPrefix(legacyPrefixes[0]) ? String(label.dropFirst(legacyPrefixes[0].count)) : ""
            if !id.isEmpty, RunLock.isHeld(AppPaths.lock(id)) { continue }
            launchctl(["bootout", "gui/\(getuid())/\(label)"])
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(label + ".plist"))
            removed.append(label)
        }
        return removed
    }

    @discardableResult
    static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    // MARK: the tick

    /// One tick: records intents for due slots (one per plan and slot, so overlapping ticks can't double-start) and
    /// starts each claimed run detached; starts a pending cleanup whose backoff has passed. Reads no secrets.
    public static func tick(now: Date = Date(), runner: String, start: (String, [String]) -> Void) {
        History.ensureExists()
        if ProcessInfo.processInfo.environment["MACREST_HOME"] == nil { removeLegacyAgents() }
        let config = ConfigStore.load()
        guard !config.loadFailed else { return }
        let attempts = History.load()
        for plan in config.plans {
            let last = attempts.first { $0.planID == plan.id }?.start
            let answers = History.promptAnswers(planID: plan.id)
            // The question, 5 minutes ahead: asked once per slot; the app shows it and records the answer.
            if let slot = promptDue(plan, asked: History.promptsAsked(planID: plan.id), now: now) {
                History.append(events: [History.Event(at: now, planID: plan.id, repoKey: plan.repo.key, type: "prompt_asked",
                                                      payload: "{\"slot\":\(slot.timeIntervalSince1970)}")])
                PreStartPrompt.post(planID: plan.id, slot: slot, minutes: max(1, Int((slot.timeIntervalSince(now) / 60).rounded())))
            }
            let d = decide(plan, covered: History.lastCoveredSlot(planID: plan.id), lastAttempt: last, now: now, answers: answers)
            if !d.skipped.isEmpty { History.skipSlots(planID: plan.id, repoKey: plan.repo.key, d.skipped, reason: "missed while asleep or off") }
            if let s = d.skippedAtPrompt { History.skipSlots(planID: plan.id, repoKey: plan.repo.key, [s], reason: "skipped at the pre-start question") }
            if let slot = d.run, let intent = History.claimSlot(planID: plan.id, repoKey: plan.repo.key, slot: slot) {
                start(runner, ["run", plan.id, "--intent", String(intent)])
            }
        }
        // Cleanup that failed after a backup retries here, on its own backoff (DECISIONS 32).
        var repos = Set<String>()
        for p in CleanupState.pending(History.cleanupEvents()) where CleanupState.nextAttempt(p) <= now {
            if let plan = config.plans.first(where: { $0.id == p.planID }), repos.insert(plan.repositoryID).inserted {
                start(runner, ["cleanup", plan.repositoryID])
            }
        }
    }
}
