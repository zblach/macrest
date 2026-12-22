import Foundation
import Testing
@testable import MacrestCore

struct CoreTests {
    @MainActor @Test func stopDuringLockWaitRegistration() async throws {
        let repo = Repo(uri: "/test/" + UUID().uuidString)
        let holder = try await RepoWriteLock.acquire(repo, planName: "first")
        defer { withExtendedLifetime(holder) {} }
        let job = ResticJob()
        let start = Date()
        do {
            _ = try await RepoWriteLock.acquire(repo, planName: "second", timeout: 5, job: job) { _ in
                job.cancel()
            }
            Issue.record("Cancelled waiter acquired the lock")
        } catch is CancellationError {
            #expect(Date().timeIntervalSince(start) < 2)
        }
    }

    @Test func destinationChangesPreserveCoverageAndReview() throws {
        let a = Repo(uri: "/a"), b = Repo(uri: "/b")
        func config(_ repo: Repo) -> Config {
            var config = Config()
            config.plans = [Plan(id: "p", repo: repo, paths: ["/source"])]
            return config
        }
        func event(_ id: Int64, _ repo: String, _ type: String, _ payload: String) -> History.Event {
            var e = History.Event(at: Date(timeIntervalSince1970: Double(id)), planID: "p",
                                  repoKey: repo, type: type, payload: payload)
            e.id = id
            return e
        }
        let preview = #"{"reason":"large","remove":[{"id":"snapshot"}]}"#
        let facts = [
            event(1, a.ident, "observation", #"{"count":1,"newest":1}"#),
            event(2, a.ident, "retention_preview", preview),
            event(3, b.ident, "observation", #"{"count":0}"#),
            event(4, b.ident, "retention_preview", preview),
            event(5, "", "retention_decision", #"{"preview":4,"decision":"confirm"}"#),
            event(6, a.ident, "observation", #"{"unavailable":true}"#),
            event(7, a.ident, "retention_preview", preview),
            event(8, "", "retention_decision", #"{"preview":2,"decision":"confirm"}"#)
        ]
        var incremental = History.Projection(), cold = History.Projection()
        for fact in facts { incremental.apply([fact]) }
        cold.apply(facts)
        for history in [incremental, cold] {
            let prior = try #require(history.observations(in: config(a))["p"])
            #expect(prior.count == 1)
            #expect(prior.failedAt == facts[5].at)
            #expect(history.observations(in: config(b))["p"]?.count == 0)
            #expect(history.reviews["p"]?[b.ident]?.decision == .confirm)
            #expect(history.holds(in: config(b)).isEmpty)
            let held = history.holds(in: config(a))
            #expect(held["p"]?.id == 7)
            let answer = event(9, "", "retention_decision", #"{"preview":7,"decision":"keep"}"#)
            #expect(History.Event.fromApp([facts[7], answer, answer], held: held) == [answer])
        }
    }

    @Test func incrementalFactsRespectScopeAndRevocation() {
        var projection = History.Projection()
        func event(_ type: String, _ payload: String, _ repo: String = "r") -> History.Event {
            .init(at: Date(), planID: "p", repoKey: repo, type: type, payload: payload)
        }
        projection.apply([event("privacy", #"{"folder":"Music","ok":true}"#),
                          event("prompt_asked", #"{"slot":42}"#),
                          event("availability", #"{"online":true}"#)])
        #expect(projection.grants.folders.contains("Music"))
        projection.apply([event("privacy", #"{"folder":"Music","ok":false}"#),
                          event("availability", #"{"online":false}"#, "other")])
        #expect(projection.grants.folders.isEmpty)
        #expect(projection.asked["p"]?.contains(Date(timeIntervalSince1970: 42)) == true)
        #expect(projection.availability["p"]?.count == 2)
    }

    @Test func liveProgressRequiresMatchingWorkerAndAttempt() {
        let plan = Plan(id: "p", repo: Repo(uri: "/r"), paths: ["/source"])
        var run = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: "test")
        run.pid = 42
        var inputs = StatusInputs(config: Config(), history: [run])
        inputs.live[plan.id] = RunStatus(opID: UUID(), planID: plan.id, pid: 42, start: run.start)
        #expect(inputs.state(plan).execution == nil)
        #expect(inputs.busy(plan.repo))
        #expect(!inputs.busy(Repo(uri: "/other")))
        inputs.live[plan.id]?.opID = run.id
        #expect(inputs.state(plan).execution != nil)
        run.status = .success
        inputs.history = [run]
        #expect(!inputs.state(plan).running)
        #expect(!inputs.busy(plan.repo))
    }

    @Test func userPauseIsIndependentOfHealth() throws {
        var plan = Plan(id: "p", repo: Repo(uri: "/r"), paths: ["/source"])
        var config = Config()
        config.plans = [plan]
        let now = Date(timeIntervalSince1970: 10000)
        let pause = History.Event(at: now, planID: plan.id, repoKey: "", type: "plan_paused", payload: "{}")
        let resume = History.Event(at: now.addingTimeInterval(60), planID: plan.id, repoKey: "", type: "plan_resumed", payload: "{}")
        let old = History.Intent(id: 1, at: now, planID: plan.id, repoKey: plan.repo.ident,
                                 type: "scheduled", payload: #"{"slot":10000}"#)
        var projection = History.Projection()
        projection.apply([pause])
        let failures = (1...HaltPolicy.threshold).map { n in
            var run = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: "failed")
            run.start = now.addingTimeInterval(-Double(n))
            run.status = .failed
            return run
        }
        var inputs = StatusInputs(config: config, projection: projection, intents: [old], now: now)
        inputs.history = failures
        #expect(inputs.state(plan).failures == HaltPolicy.threshold)
        #expect(inputs.state(plan).nextAction == .paused)
        #expect(inputs.state(plan).canStart)
        var manual = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: "manual")
        inputs.history.insert(manual, at: 0)
        #expect(inputs.state(plan).nextAction == .running)
        #expect(Status.overview(inputs, scheduler: .on).plans.first?.enabled == false)
        manual.status = .success
        inputs.history[0] = manual
        #expect(inputs.state(plan).failures == 0)
        #expect(inputs.state(plan).nextAction == .paused)
        plan.repo = Repo(uri: "/other")
        #expect(inputs.state(plan).schedulePaused)
        projection.apply([resume])
        var resumed = StatusInputs(config: config, projection: projection, intents: [old], now: resume.at)
        resumed.history = failures
        let state = resumed.state(config.plans[0])
        #expect(!state.schedulePaused)
        #expect(state.failures == HaltPolicy.threshold)
        #expect(state.obligation.phase == .idle)
        #expect(state.plan.scheduleStart == resume.at)
        #expect(History.Event.fromApp([pause, resume], held: [:]).isEmpty)
    }

    @Test func retryAndPauseOverrideCalendar() {
        let plan = Plan(id: "p", repo: Repo(uri: "/r"), paths: ["/source"], schedule: Schedule(kind: .daily))
        let now = Date(timeIntervalSince1970: 1000)
        let claim = History.Intent(id: 5, at: now, planID: plan.id, repoKey: plan.repo.ident,
                                   type: "scheduled", payload: #"{"slot":1000}"#)
        var run = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: "test")
        run.start = now
        run.end = now
        run.status = .failed
        run.intentID = 5
        var inputs = StatusInputs(config: Config(), history: [run], intents: [claim], now: now)
        inputs.config.plans = [plan]
        let retry = now.addingTimeInterval(Scheduler.retryInterval)
        #expect(inputs.state(plan).nextAction == .retry(retry))
        #expect(Status.nextExpiry(inputs) == retry)
        #expect(Status.overview(inputs, scheduler: .on).plans.first?.nextRun == retry)
        inputs.now = retry
        #expect(inputs.state(plan).nextAction == .pending)
        inputs.scheduling[plan.id] = .paused
        #expect(inputs.state(plan).nextAction == .paused)
        #expect(inputs.state(plan).tone == .paused)
    }

    @Test func partialSnapshotsEscalateUntilComplete() {
        let plan = Plan(id: "p", repo: Repo(uri: "/r"), paths: ["/source"])
        func saved(_ partial: Bool) -> OperationRecord {
            var run = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: "test")
            run.status = .success
            run.partial = partial
            return run
        }
        var inputs = StatusInputs(config: Config(), history: [saved(true), saved(true), saved(true)])
        #expect(inputs.state(plan).health == .repeatedPartial(3))
        #expect(inputs.state(plan).failures == 0)
        inputs.history.insert(saved(false), at: 0)
        #expect(inputs.state(plan).partialStreak == 0)
    }

    @Test func warningReplayUsesIdentifiersAndPreservesUnknownText() throws {
        let id = UUID().uuidString
        let payload: [String: Any] = ["id": id, "kind": "backup", "status": "success",
            "summary": "42 MB", "warnings": ["texto anterior", "Détail · 文件"],
            "warningCodes": ["cleanupCancelled", "futureNotice"]]
        let finish = History.Event(at: Date(), planID: "p", repoKey: "r", type: "attempt_finished", payload: History.json(payload))
        let replayed = try #require(History.runs(starts: [], finishes: [finish]).first)
        #expect(replayed.parts.warnings == [BackupNotice.cleanupCancelled.text, "Détail · 文件"])
        #expect(replayed.status == .success)
        #expect(PlanHealth.waiting("照片 100%").text.contains("照片 100%"))
    }

    @Test func englishCatalogCoversStateAndProgress() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/en.lproj/Localizable.strings"))
        let strings = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        for notice in BackupNotice.allCases {
            #expect(strings["notice." + notice.rawValue] == notice.text)
        }
        for phase in BackupPhase.allCases {
            #expect(strings["phase." + phase.rawValue] == phase.label)
        }
        #expect(strings["health.cleanupPending"]?.components(separatedBy: "%@").count == 3)
    }

    @Test func projectionScopesEvidenceAndKeepsMaintenanceIndependent() throws {
        let plan = Plan(id: "a", repo: Repo(uri: "/current"), paths: ["/source"])
        var config = Config()
        config.plans = [plan]
        var previous = OperationRecord(kind: .backup, planID: plan.id, repoID: "old", title: "previous")
        previous.status = .success
        previous.restic = "old installation"
        var inputs = StatusInputs(config: config, history: [previous])
        #expect(inputs.state(plan).lastSuccess == nil)
        #expect(Status.overview(inputs, scheduler: .on).plans.first?.restic == nil)
        var cancelled = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: "current")
        cancelled.status = .cancelled
        inputs.history = [cancelled, previous]
        let since = inputs.now.addingTimeInterval(-CleanupState.escalateAge)
        inputs.cleanup[plan.id] = .init(planID: plan.id, since: since, failedAttempts: 1, lastAt: since, reason: "offline")
        let state = inputs.state(plan)
        #expect(state.lastAttempt?.status == .cancelled)
        #expect(state.health == .cleanupStuck(since, "offline"))
        let row = try #require(Status.overview(inputs, scheduler: .on).plans.first)
        #expect(row.text == state.health.text(now: inputs.now))
        #expect(row.protection == state.protection)
        #expect(row.obligation == state.obligation)
    }

    @Test func runningAttemptBridgesMissingProgressFile() {
        let plan = Plan(id: "a", repo: Repo(uri: "/r"), paths: ["/source"])
        let attempt = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: "current")
        let inputs = StatusInputs(config: Config(), history: [attempt])
        #expect(inputs.state(plan).running)
        #expect(inputs.state(plan).health == .running)
    }

    @Test func interruptionRespectsSnapshotCommit() throws {
        let id = UUID().uuidString
        let time = Date()
        func event(_ type: String, _ fields: [String: Any]) -> History.Event {
            .init(at: time, planID: "p", repoKey: "r", type: type, payload: History.json(fields))
        }
        let start = event("attempt_started", ["id": id, "kind": "backup", "pid": 999999])
        let save = event("snapshot_saved", ["id": id, "summary": "Saved", "partial": true])
        var projection = History.Projection()
        projection.apply([start])
        #expect(projection.runs(limit: 1).first?.status == .failed)
        projection.apply([save])
        let result = try #require(projection.runs(limit: 1).first)
        #expect(result.status == .success)
        #expect(result.summary == "Saved")
        #expect(result.warnings?.isEmpty == false)
    }

    @Test func coverageSurvivesOutagesAndManualCancellation() {
        let plan = Plan(id: "p", repo: Repo(uri: "/r"), paths: ["/data"])
        let due = Date(timeIntervalSince1970: 1000)
        let claim = History.Intent(id: 4, at: due, planID: plan.id, repoKey: plan.repo.ident,
                                   type: "scheduled", payload: #"{"slot":1000}"#)
        var manual = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: "manual")
        manual.status = .cancelled
        manual.intentID = 5
        var projection = History.Projection()
        func state() -> Scheduler.Obligation {
            var config = Config()
            config.plans = [plan]
            var inputs = StatusInputs(config: config, projection: projection, intents: [claim])
            inputs.history = [manual]
            return inputs.state(plan).obligation
        }
        func fact(_ seconds: Double, _ type: String, _ payload: String) -> History.Event {
            .init(at: due.addingTimeInterval(seconds), planID: plan.id, repoKey: plan.repo.ident, type: type, payload: payload)
        }
        #expect(state().phase == .claimed)
        projection.apply([fact(120, "retry_requested", #"{"intent":4}"#)])
        #expect(state().retryAt == due.addingTimeInterval(1020))
        projection.apply([fact(130, "observation", #"{"count":1,"newest":1100}"#),
                          fact(140, "observation", #"{"unavailable":true}"#)])
        #expect(state().phase == .satisfied)
        projection.apply([fact(150, "observation", #"{"count":0}"#)])
        #expect(state().phase == .satisfied)
        #expect(projection.observations[plan.repo.ident]?[plan.id]?.newest == nil)
    }
    @Test func protocolIsIndependentOfDisplayText() throws {
        let message = "Accès refusé · /Users/test\n\t文件"
        let line = RunnerEvent.failure(message, .folders).line
        #expect(!line.contains("\n"))
        guard case .failure(let decoded, .folders) = RunnerEvent.decode(line) else {
            Issue.record("Failed to decode error"); return
        }
        #expect(decoded == message)
        for phase in BackupPhase.allCases {
            #expect(!phase.label.contains(" · "))
            guard case .phase(let decoded) = RunnerEvent.decode(RunnerEvent.phase(phase).line) else {
                Issue.record("Missing phase"); return
            }
            #expect(decoded == phase)
        }
    }

    @Test func scanEventsAreNotFiles() {
        let tracker = ActivityTracker()
        _ = tracker.feed(ResticParsing.parseBackupLine(#"{"message_type":"status","seconds_remaining":21}"#))
        #expect(tracker.snapshot.scanFinished == false)
        _ = tracker.feed(ResticParsing.parseBackupLine(#"{"message_type":"verbose_status","action":"scan_finished"}"#))
        _ = tracker.feed(ResticParsing.parseBackupLine(#"{"message_type":"verbose_status","action":"future_action","item":"abc"}"#))
        #expect(tracker.snapshot.scanFinished == true)
        #expect(tracker.snapshot.changedFiles == 0)
        #expect(tracker.snapshot.recent?.isEmpty == true)
    }

    @Test func warningsSurvivePunctuation() {
        var run = OperationRecord(kind: .backup, planID: "p", repoID: "r", title: "test")
        run.summary = "Copied · 42"
        run.warnings = ["unreadable · one\nfile"]
        #expect(run.parts.warnings == run.warnings)
    }
    @Test func mountedTestDisk() throws {
        guard let root = ProcessInfo.processInfo.environment["MACREST_TEST_MOUNT"] else { return }
        let volumes = MountedVolumes.current()
        let id = try #require(volumes.identity(root))
        var repo = Repo(uri: "/Volumes/PreviousName/backup", password: .none)
        repo.volumeID = id
        let env = try ResticEnv.make(repo: repo, base: [:])
        #expect(env["RESTIC_REPOSITORY"] == root + "/backup")
        repo.volumeID = "different-drive"
        #expect(throws: (any Error).self) { try repo.mountedURI() }
    }

    @Test func destinationOptionsPreserveRepositorySelection() {
        #expect(Repo(flags: ["-o", "sftp.args=-p 22"]).argumentProblem == nil)
        #expect(Repo(flags: ["--repo=/tmp/other"]).argumentProblem != nil)
        #expect(Repo(flags: ["--no-lock"]).argumentProblem != nil)
    }
    @Test func manualIsIndependentOfPauseAndHistory() {
        var p = Plan(id: "a", repo: Repo(uri: "/backup"), schedule: Schedule(kind: .manual))
        p.askFirst = true
        let now = Date()
        let old = now.addingTimeInterval(-86400 * 30)
        let request = History.Intent(id: 1, at: old, planID: p.id, repoKey: p.repo.ident, type: "scheduled", payload: #"{"slot":100}"#)
        #expect(p.schedule.isValid)
        #expect(p.schedule.next(after: now) == nil)
        #expect(Scheduler.promptDue(p, asked: [], now: now) == nil)
        #expect(Scheduler.obligation(p, intents: [request], history: []).phase == .idle)
        #expect(FreshnessCheck.evaluate(p, newest: old, now: now).isOK)
        p.expectedWithinHours = 24
        #expect(!FreshnessCheck.evaluate(p, newest: old, now: now).isOK)
        p.schedule.kind = .daily
        p.scheduleStart = now
        #expect(Scheduler.obligation(p, intents: [request], history: []).phase == .idle)
        #expect(Scheduler.decide(p, covered: old, lastAttempt: nil, now: now).run == nil)
    }

    @Test func rotationKeepsIndependentRequestsAcrossEdits() throws {
        var c = Config()
        let a = Repo(id: "a", uri: "/Volumes/A/backups")
        let b = Repo(id: "b", uri: "/Volumes/B/backups")
        c.repositories = [a, b]
        let start = Date(timeIntervalSince1970: 1000)
        c.plans = c.rotationMembers(Plan(name: "Archive", repo: a), destinations: ["a", "b"], now: start)
        let left = c.plans[0], right = c.plans[1]
        #expect(left.id != right.id && left.rotationID == right.rotationID)
        var draft = right
        draft.paths = ["/data"]
        let edited = c.rotationMembers(draft, destinations: ["b", "a"])
        #expect(edited.map(\.id) == [right.id, left.id])
        #expect(edited.allSatisfy { $0.paths == ["/data"] })
        let due = [left, right].map { History.Intent(id: 1, at: start, planID: $0.id, repoKey: $0.repo.ident,
                                                     type: "scheduled", payload: #"{"slot":1000,"due":500}"#) }
        var manual = OperationRecord(kind: .backup, planID: left.id, repoID: a.ident, title: "manual")
        manual.status = .success
        manual.start = start.addingTimeInterval(259200)
        #expect(Scheduler.obligation(left, intents: due, history: [manual]).phase == .satisfied)
        #expect(Scheduler.obligation(right, intents: due, history: [manual]).dueSince == Date(timeIntervalSince1970: 500))
        let decoded = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(c))
        #expect(decoded == c)
    }

    @Test func mountIdentityBeatsPathAndConnectedHasCooldown() throws {
        let source = "/Volumes/Projects/docs"
        var p = Plan(id: "usb", repo: Repo(uri: "/backup"), paths: [source], schedule: Schedule(kind: .connected))
        p.volumeIDs[source] = "real"
        let wrong = MountedVolumes(roots: ["/Volumes/Projects": "other"])
        #expect(wrong.missing(p) == "Projects")
        let mounted = MountedVolumes(roots: ["/Volumes/Projects": "other", "/Volumes/Projects 1": "real"])
        let run = try mounted.resolved(p)
        #expect(run.paths == ["/Volumes/Projects 1/docs"])
        #expect(p.paths == [source])
        let now = Date()
        #expect(Scheduler.canStartOnConnection(p, connected: now, lastSuccess: nil))
        #expect(!Scheduler.canStartOnConnection(p, connected: now, lastSuccess: now.addingTimeInterval(-100)))
        #expect(Scheduler.canStartOnConnection(p, connected: now, lastSuccess: now.addingTimeInterval(-86400)))
        #expect(p.schedule.next(after: now) == nil)
    }

    @Test func tagsAndOptionsCannotClaimAnotherBackup() {
        var p = Plan(id: "a", extraTags: ["common"])
        p.adoptionTags = []
        #expect(!p.owns(tags: ["common"]))
        p.adoptionTags = ["common"]
        #expect(p.owns(tags: ["common"]))
        #expect(!p.owns(tags: ["common", "plan-id:b"]))
        #expect(Plan.flagProblem(["--ignore-inode", "--read-concurrency=2"]) == nil)
        for flag in ["--tag=plan-id:b", "--host", "-r", "--", "/extra", "--no-lock"] {
            #expect(Plan.flagProblem([flag]) != nil)
        }
    }

    @Test func activeStageFollowsTheOperation() {
        var p = BackupProgress()
        #expect(p.stage == .prepare)
        p.phase = .scanning
        #expect(p.stage == .transfer)
        p.phase = .retention
        #expect(p.stage == .finish)
        #expect(ProgressText.toast(p) == "Applying retention")
        #expect(ProgressText.headline(p) == ProgressText.toast(p))
    }
    @Test func cancellationShowsElapsedRuntime() {
        let plan = Plan(id: "a", repo: Repo(uri: "/backup"), paths: ["/data"])
        var run = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: "test")
        run.status = .cancelled
        run.end = run.start.addingTimeInterval(134)
        let result = Status.health(plan, StatusInputs(config: Config(), history: [run]))
        #expect(result.text(now: run.start) == "Cancelled · Ran for 2 min 14 sec")
        #expect(result.text(now: run.start.addingTimeInterval(86400)) == "Cancelled · Ran for 2 min 14 sec")
        #expect(PlanHealth.cancellationDetail(0.3) == "Ran for less than a second")
        #expect(PlanHealth.cancellationDetail(nil) == "Duration unavailable")
    }

    @Test func privacyAdviceUsesCurrentRunnerAccess() async {
        let home = Privacy.Requirements(fullDiskAccess: true)
        let allowed = Commands(runner: "/usr/bin/true", home: nil)
        let denied = Commands(runner: "/usr/bin/false", home: nil)
        let granted = await allowed.privacyDecision(home, grants: Privacy.Grants(fullDiskAccess: false))
        let revoked = await denied.privacyDecision(home, grants: Privacy.Grants(fullDiskAccess: true))
        #expect(granted == .ok)
        #expect(revoked == .needsFullDiskAccess)
    }

    @Test func toastKeepsScanAndTransferDetailsShort() {
        var p = BackupProgress()
        p.totalFiles = 254952
        p.totalBytes = 105780000000
        p.expectedTotalBytes = 151310000000
        p.expectedNewBytes = 4000000
        p.expectedNewBasis = "changed since the last run"
        p.phase = .scanning
        let lines = ProgressText.toast(p).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines.first?.hasPrefix("Scanning · ") == true)
        #expect(lines.last?.hasSuffix(" found") == true)
        #expect(lines.allSatisfy { $0.count < 30 })
        #expect(ProgressText.headline(p).contains("changed since the last run"))
        p.phase = .uploading
        p.scanFinished = true
        p.etaSeconds = 720
        #expect(ProgressText.toast(p).hasSuffix("\nabout 12 min left"))
        p.scanFinished = nil
        for phase in BackupPhase.allCases where phase.stage == .finish {
            p.phase = phase
            #expect(ProgressText.toast(p) == phase.label)
            #expect(ProgressText.headline(p) == phase.label)
        }
    }

    @Test func scheduledWorkReplaysFromFacts() {
        let plan = Plan(id: "a", repo: Repo(uri: "/backup"), paths: ["/data"])
        let due = Date(timeIntervalSince1970: 1000)
        let claim = History.Intent(id: 4, at: due, planID: plan.id, repoKey: plan.repo.ident,
                                   type: "scheduled", payload: #"{"slot":1000}"#)
        func state(_ history: [OperationRecord]) -> Scheduler.Obligation {
            Scheduler.obligation(plan, intents: [claim], history: history)
        }
        #expect(state([]).phase == .claimed)
        #expect(state([]).retryAt == due.addingTimeInterval(120))
        let observed = SnapshotObservation(planID: plan.id, repoKey: plan.repo.ident, at: due, count: 1, newest: due)
        #expect(Scheduler.obligation(plan, intents: [claim], history: [], observation: observed).phase == .satisfied)
        var run = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: "test")
        run.start = due
        run.intentID = claim.id
        #expect(state([run]).phase == .running)
        run.status = .couldntStart
        run.end = due.addingTimeInterval(5)
        #expect(state([run]).retryAt == due.addingTimeInterval(905))
        let failed = run
        run.status = .success
        #expect(state([run, failed]).phase == .satisfied)
        #expect(state([run, failed]).dueSince == nil)
        run.status = .cancelled
        #expect(state([run]).phase == .dismissed)
        run.repoID = "other"
        #expect(state([run]).phase == .claimed)
    }

    @Test func destinationEvidenceOverridesExecution() {
        let plan = Plan(id: "a", repo: Repo(uri: "/backup"), paths: ["/data"])
        let now = Date(timeIntervalSince1970: 1000000)
        var run = OperationRecord(kind: .backup, planID: plan.id, repoID: plan.repo.ident, title: "test")
        run.start = now.addingTimeInterval(-60)
        run.end = now.addingTimeInterval(-30)
        run.status = .success
        var inputs = StatusInputs(config: Config(), history: [run], now: now)
        #expect(Protection(plan, inputs).state == .unchecked)
        inputs.observations[plan.id] = SnapshotObservation(planID: plan.id, repoKey: plan.repo.ident, at: now, count: 0, newest: nil)
        #expect(Status.health(plan, inputs) == .overdue(nil))
        #expect(inputs.state(plan).symbol == "hourglass")
        #expect(inputs.state(plan).tone == .headsUp)
        #expect(PlanHealth.overdue(now).symbol == "hourglass")
        inputs.observations[plan.id]?.failedAt = now
        #expect(Protection(plan, inputs).state == .unavailable)
        #expect(Status.freshness(plan, inputs) == nil)
        inputs.observations[plan.id] = SnapshotObservation(planID: plan.id, repoKey: "other", at: now, count: 1, newest: now)
        #expect(Protection(plan, inputs).state == .unchecked)
        inputs.observations[plan.id] = SnapshotObservation(planID: plan.id, repoKey: plan.repo.ident, at: now, count: 1, newest: now)
        #expect(Protection(plan, inputs).state == .fresh)
        inputs.now = now.addingTimeInterval(plan.freshnessHours * 3600 + 1)
        #expect(Protection(plan, inputs).state == .stale)
    }

    let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    func date(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int) -> Date {
        cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
    }

    @Test func dailyNext() {
        let s = Schedule(kind: .daily, hour: 2, minute: 30)
        #expect(s.next(after: date(2026, 12, 18, 3, 0), calendar: cal) == date(2026, 12, 19, 2, 30))
        #expect(s.next(after: date(2026, 12, 18, 1, 0), calendar: cal) == date(2026, 12, 18, 2, 30))
    }

    @Test func weeklyNext() {
        // 2026-12-18 is a Friday. Mon(1) + Wed(3) at 09:00 -> Monday the 21st.
        let s = Schedule(kind: .daily, hour: 9, minute: 0, weekdays: [1, 3])
        #expect(s.next(after: date(2026, 12, 18, 10, 0), calendar: cal) == date(2026, 12, 21, 9, 0))
        #expect(s.calendarIntervals.count == 2)
    }

    @Test func hourlyAndInterval() {
        #expect(Schedule(kind: .hourly, minute: 15).next(after: date(2026, 1, 1, 10, 20), calendar: cal) == date(2026, 1, 1, 11, 15))
        let i = Schedule(kind: .interval, intervalHours: 6)
        #expect(i.calendarIntervals.map { $0["Hour"]! } == [3, 9, 15, 21])
        #expect(i.calendarIntervals.count == 4)
    }

    @Test func validity() {
        #expect(!Schedule(kind: .daily, weekdays: []).isValid)
        #expect(!Schedule(kind: .monthly, day: 31).isValid)
        #expect(Schedule().isValid)
    }

    @Test func bundledAgentPlist() throws {
        // A sleeping agent, triggered by notifications or one-shot deadlines.
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/LaunchAgents/io.github.zblach.macrest.tick.plist")
        let d = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        #expect(d["Label"] as? String == Scheduler.agentLabel)
        #expect(d["BundleProgram"] as? String == "Contents/MacOS/macrest-run")
        #expect(d["ProgramArguments"] as? [String] == ["macrest-run", "agent"])
        #expect(d["StartInterval"] == nil)
        #expect(d["KeepAlive"] as? Bool == true)
        #expect(d["AbandonProcessGroup"] as? Bool == true)
    }

    @Test func names() {
        var c = Config()
        c.plans = [Plan(id: StableID.new(), name: "Home docs", repo: Repo(uri: "/r"), paths: ["/tmp"])]
        #expect(c.nameProblem("Photos & video, 2026", planID: "") == nil)
        #expect(c.nameProblem("home DOCS", planID: "") != nil)
        #expect(c.nameProblem("Home docs", planID: c.plans[0].id) == nil)
        #expect(c.nameProblem("two\nlines", planID: "") != nil)
    }

    @Test func retentionArgs() {
        #expect(Retention().args == ["--keep-daily", "7", "--keep-weekly", "4", "--keep-monthly", "12"])
        #expect(Retention(keepDaily: nil, keepWeekly: nil, keepMonthly: nil).isEmpty)
    }

    @Test func resticDateNanoseconds() {
        #expect(ResticDate.parse("2026-12-18T08:52:31.123456789-05:00") != nil)
        #expect(ResticDate.parse("2026-12-18T08:52:31-05:00") != nil)
        #expect(ResticDate.parse("nope") == nil)
    }

    @Test func backupLineParsing() {
        if case .progress(let p) = ResticParsing.parseBackupLine(
            #"{"message_type":"status","percent_done":0.5,"total_files":10,"files_done":5,"total_bytes":2000,"bytes_done":1000,"seconds_remaining":12}"#) {
            #expect(p.percent == 0.5)
            #expect(p.filesDone == 5)
            #expect(p.secondsRemaining == 12)
        } else { Issue.record("status line not parsed") }
        if case .summary(let s) = ResticParsing.parseBackupLine(
            #"{"message_type":"summary","files_new":3,"files_changed":1,"data_added":4096,"snapshot_id":"abc"}"#) {
            #expect(s.snapshotId == "abc")
            #expect(s.dataAdded == 4096)
        } else { Issue.record("summary line not parsed") }
        if case .other = ResticParsing.parseBackupLine("garbage") {} else { Issue.record("garbage not ignored") }
    }

    @Test func snapshotDecoding() throws {
        let json = #"[{"time":"2026-12-18T08:52:31.123456789-05:00","tree":"t","paths":["/a"],"hostname":"h","username":"u","tags":["plan:x"],"id":"abcdef0123","short_id":"abcdef01"}]"#
        let s = try Restic.decoder.decode([Snapshot].self, from: Data(json.utf8))
        #expect(s.first?.shortId == "abcdef01")
        #expect(s.first?.tags == ["plan:x"])
    }
}
