import Foundation

/// Reconcile on system and history events or the next one-shot deadline.
public enum Scheduler {
    public static let agentLabel = Identity.bundleID + ".tick"
    public static let plistName = agentLabel + ".plist"
    /// How far back a tick looks for missed slots (a month covers a monthly schedule).
    public static let lookback: TimeInterval = 35 * 86400
    /// With nothing in the log yet, only slots this recent count (a new plan doesn't catch up on its past).
    public static let freshStart: TimeInterval = 120

    /// A slot claim only reserves work. A completed backup to the same destination satisfies it.
    public struct Obligation: Equatable, Codable {
        public enum Phase: String, Codable { case idle, claimed, running, retrying, satisfied, dismissed }
        public let phase: Phase
        public var intentID: Int64?
        public var dueSince: Date?
        public var retryAt: Date?
    }

    public static let retryInterval: TimeInterval = 15 * 60

    /// Pure replay. Multiple outstanding slots need one backup, with the oldest due time retained.
    public static func obligation(_ plan: Plan, intents: [History.Intent], history: [OperationRecord],
                                  observation: SnapshotObservation? = nil) -> Obligation {
        let runs = history.filter { $0.kind == .backup && $0.planID == plan.id && $0.repoID == plan.repo.ident }
            .sorted { $0.start > $1.start }
        return replay(plan, intents: intents, runs: runs, observation: observation)
    }

    /// PlanState already has the destination's backups in reverse chronological order.
    static func replay(_ plan: Plan, intents: [History.Intent], runs: [OperationRecord],
                       observation: SnapshotObservation?) -> Obligation {
        guard plan.schedule.kind != .manual else { return Obligation(phase: .idle) }
        let slots = intents.filter {
            $0.at >= (plan.scheduleStart ?? .distantPast) &&
            $0.planID == plan.id && $0.repoKey == plan.repo.ident && ($0.type == "scheduled" || $0.type == "skipped")
        }.sorted { $0.id < $1.id }
        guard let latest = slots.last else { return Obligation(phase: .idle) }
        guard latest.type == "scheduled" else { return Obligation(phase: .dismissed) }
        if let observation, observation.planID == plan.id, observation.repoKey == plan.repo.ident,
           let newest = observation.coveredThrough, let slot = latest.slot,
           observation.at >= latest.at, newest >= slot, newest <= observation.at {
            return Obligation(phase: .satisfied)
        }
        let terminal = runs.first { $0.status == .success ||
            ($0.intentID == latest.id && [.cancelled, .skipped].contains($0.status)) }
        if let terminal, terminal.intentID == latest.id || terminal.start >= latest.at {
            return Obligation(phase: terminal.status == .success ? .satisfied : .dismissed)
        }
        let cutoff = terminal?.start ?? .distantPast
        let dismissed = slots.last(where: { $0.type == "skipped" })?.id ?? 0
        let due = slots.first { $0.type == "scheduled" && $0.id > dismissed && $0.at > cutoff }?.due ?? latest.due
        if runs.contains(where: { $0.status == .running }) {
            return Obligation(phase: .running, intentID: latest.id, dueSince: due)
        }
        if let attempt = runs.first(where: { $0.intentID == latest.id ||
            ($0.start >= latest.at && [.failed, .couldntStart].contains($0.status)) }) {
            return Obligation(phase: .retrying, intentID: latest.id, dueSince: due,
                              retryAt: (attempt.end ?? attempt.start).addingTimeInterval(retryInterval))
        }
        return Obligation(phase: .claimed, intentID: latest.id, dueSince: due,
                          retryAt: latest.at.addingTimeInterval(freshStart))
    }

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
        guard plan.schedule.isCalendar, plan.askFirst, plan.schedule.isValid,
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
        guard plan.schedule.isCalendar, plan.schedule.isValid else { return Decision() }
        let baseline = [covered, lastAttempt, plan.scheduleStart].compactMap { $0 }.max()
        let since = max(baseline ?? now.addingTimeInterval(-freshStart), now.addingTimeInterval(-lookback))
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
    public static func blockers(configLoadFailed: Bool, configError: String? = nil, demo: Bool, bundlePath: String) -> [String] {
        if configLoadFailed {
            return ["config.json can't be read" + (configError.map { ": \($0)" } ?? "") + ". No backups run and nothing is saved until it is fixed."]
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
        let last = History.projection().scheduler.flatMap { try? JSONSerialization.jsonObject(with: Data($0.payload.utf8)) as? [String: String] }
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
        guard let c = try? SpawnedProcess.capture("/bin/launchctl", args, timeout: 30), !c.timedOut else { return -1 }
        return c.status
    }

    static func canStartOnConnection(_ plan: Plan, connected: Date, lastSuccess: Date?) -> Bool {
        guard let lastSuccess else { return true }
        return connected.timeIntervalSince(lastSuccess) >= Double(max(0, plan.schedule.minimumHours ?? 24)) * 3600
    }

    // MARK: the tick

    /// Reconcile once. Only outstanding deadlines require a timer. Volume changes, completion,
    /// wake and edits arrive separately, even if there is no next deadline.
    @discardableResult
    public static func tick(now: Date = Date(), runner: String, volumes: MountedVolumes = .current(), start: (String, [String]) -> Void) -> Date? {
        var deadline: Date?
        func arm(_ date: Date?) {
            if let date, date > now { deadline = min(deadline ?? date, date) }
        }
        History.ensureExists()
        let config = ConfigStore.load()
        guard !config.loadFailed else { return nil }
        let projection = History.projection()
        guard History.available else { return nil }
        var inputs = StatusInputs(config: config, projection: projection, intents: History.intents(), now: now)
        inputs.volumes = volumes
        for plan in config.plans where !plan.repo.hasHooks && plan.schedule.kind != .manual && plan.schedule.isValid {
            let state = inputs.state(plan)
            guard !state.schedulePaused else { continue }
            let plan = state.plan
            let available = state.missingVolume == nil
            let lastSuccess = state.lastSuccess.map { $0.end ?? $0.start }
            var connectedAt: Date?
            if plan.schedule.kind == .connected {
                guard plan.usesVolume else { continue }
                let prior = projection.availability[plan.id]?[plan.repo.ident].flatMap { $0.at >= (plan.scheduleStart ?? .distantPast) ? $0 : nil }
                let payload = available ? #"{"online":true}"# : #"{"online":false}"#
                if prior.flatMap({ History.dict($0.payload)["online"] as? Bool }) != available {
                    History.append(events: [History.Event(at: now, planID: plan.id, repoKey: plan.repo.ident,
                                                        type: "availability", payload: payload)])
                    if available { connectedAt = now }
                } else if available { connectedAt = prior?.at }
            }
            // While outstanding, new slots are already covered. Never replace the original due time.
            if let id = state.obligation.intentID {
                if available, let retry = state.obligation.retryAt {
                    if retry > now { arm(retry) }
                    else {
                        if History.claimRetry(plan, intent: id, now: now) {
                            start(runner, ["run", plan.id, "--intent", String(id)])
                        }
                        arm(now.addingTimeInterval(retryInterval))
                    }
                }
                continue
            }
            guard !state.running else { continue }
            let covered = state.coveredSlot
            if plan.schedule.kind == .connected {
                guard let edge = connectedAt, edge > (covered ?? .distantPast),
                      canStartOnConnection(plan, connected: edge, lastSuccess: lastSuccess),
                      let id = History.claimSlot(planID: plan.id, repoKey: plan.repo.ident, slot: edge, now: now) else { continue }
                start(runner, ["run", plan.id, "--intent", String(id)])
                arm(now.addingTimeInterval(freshStart))
                continue
            }
            let last = [lastSuccess, state.verifiedThrough].compactMap { $0 }.max()
            let answers = projection.answers[plan.id] ?? [:]
            if let next = plan.schedule.next(after: now) {
                arm(next)
                if plan.askFirst && available { arm(next.addingTimeInterval(-PreStartPrompt.lead)) }
            }
            if let slot = answers.filter({ $0.value == .postpone && $0.key <= now }).keys.max() {
                arm(slot.addingTimeInterval(PreStartPrompt.postponeBy))
            }
            // The question, 5 minutes ahead: asked once per slot; the app shows it and records the answer.
            if available, let slot = promptDue(plan, asked: projection.asked[plan.id] ?? [], now: now) {
                History.append(events: [History.Event(at: now, planID: plan.id, repoKey: plan.repo.ident, type: "prompt_asked",
                                                      payload: "{\"slot\":\(slot.timeIntervalSince1970)}")])
                PreStartPrompt.post(planID: plan.id, name: plan.displayTitle, slot: slot, minutes: max(1, Int((slot.timeIntervalSince(now) / 60).rounded())))
            }
            let d = decide(plan, covered: covered, lastAttempt: last, now: now, answers: answers)
            if let s = d.skippedAtPrompt {
                History.skipSlots(planID: plan.id, repoKey: plan.repo.ident, [s], reason: "skipped at the pre-start question", now: now)
            }
            if let slot = d.run,
               let id = History.claimSlot(planID: plan.id, repoKey: plan.repo.ident, slot: slot, due: d.skipped.first, now: now), available {
                start(runner, ["run", plan.id, "--intent", String(id)])
                arm(now.addingTimeInterval(freshStart))
            }
        }
        // Cleanup that failed after a backup retries here, on its own backoff (DECISIONS 32).
        var repos = Set<String>()
        let active = RunFiles.activeCleanups()
        for p in projection.pending(in: config) {
            let next = CleanupState.nextAttempt(p)
            if next > now { arm(next); continue }
            if let plan = config.plans.first(where: { $0.id == p.planID && !$0.repo.hasHooks && !projection.paused($0) }), volumes.resolve(plan.repo.uri, id: plan.repo.volumeID) != nil, repos.insert(plan.repositoryID).inserted {
                if !active.contains(plan.repo.key) { start(runner, ["cleanup", plan.repositoryID]) }
                arm(now.addingTimeInterval(retryInterval))
            }
        }
        return deadline
    }
}
