import Foundation
import SQLite3
@testable import MacrestCore

// Framework-free checks, so `swift run selfcheck` works without XCTest / Swift Testing macros.
// Uses a throwaway MACREST_HOME so nothing touches your real macrest data.

let home = NSTemporaryDirectory() + "macrest-selfcheck-\(UUID().uuidString)"
try? FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
setenv("MACREST_HOME", home, 1)

var failures = 0
var total = 0
func check(_ cond: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    total += 1
    if !cond() { failures += 1; print("FAIL (line \(line)): \(what)") }
}

var cal = Calendar(identifier: .gregorian)
cal.timeZone = TimeZone(identifier: "UTC")!
func date(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int) -> Date {
    cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
}

extension Config {
    static func with(_ p: Plan) -> Config { var c = Config(); c.plans = [p]; return c }
}

// MARK: Schedule
let daily = Schedule(kind: .daily, hour: 2, minute: 30)
check(daily.next(after: date(2026, 12, 18, 3, 0), calendar: cal) == date(2026, 12, 19, 2, 30), "daily rolls to tomorrow")
check(daily.next(after: date(2026, 12, 18, 1, 0), calendar: cal) == date(2026, 12, 18, 2, 30), "daily same day")
let weekly = Schedule(kind: .daily, hour: 9, minute: 0, weekdays: [1, 3])
check(weekly.next(after: date(2026, 12, 18, 10, 0), calendar: cal) == date(2026, 12, 21, 9, 0), "selected days: Fri -> Mon")
check(weekly.calendarIntervals.count == 2, "selected days emit one entry per day")
check(Schedule(kind: .hourly, minute: 15).next(after: date(2026, 1, 1, 10, 20), calendar: cal) == date(2026, 1, 1, 11, 15), "hourly")
let interval = Schedule(kind: .interval, intervalHours: 6)
check(interval.calendarIntervals == [3, 9, 15, 21].map { ["Hour": $0, "Minute": 30] }, "every 6h from 03:30 is four wall-clock slots")
check(!Schedule(kind: .interval, intervalHours: 5).isValid, "intervals must divide 24")
check(interval.next(after: date(2026, 12, 18, 16, 0), calendar: cal) == date(2026, 12, 18, 21, 30), "interval next slot is wall-clock")
check(!Schedule(kind: .daily, weekdays: []).isValid, "empty weekdays invalid")
check(daily.calendarIntervals.count == 1, "every-day schedule emits a single entry")
check((try? JSONDecoder().decode(Schedule.self, from: Data(#"{"kind":"weekly","hour":9,"minute":0,"weekdays":[1],"day":1,"intervalHours":4}"#.utf8)))?.kind == .weekly, "weekly retains weekday selection")
check((0..<200).allSatisfy { _ in let m = Schedule.jitteredMinute(); return m <= 8 || m >= 52 }, "hourly jitter stays within ±8 minutes of the hour")
check(Schedule(kind: .daily, weekdays: [1, 3, 5]).expectedWindowHours == 74, "overdue window covers the longest gap between chosen days")
check(!Schedule(kind: .monthly, day: 31).isValid, "day 31 invalid")
check(Schedule().isValid, "default valid")
check(Schedule(kind: .hourly).periodSeconds == 3600 && Schedule(kind: .interval, intervalHours: 6).periodSeconds == 21600 && Schedule(kind: .monthly).periodSeconds == nil, "schedule periods for overrun detection")

// MARK: the one background item: the tick decides (DECISIONS 20)
let plan = Plan(id: "docs", repo: Repo(uri: "/r"), paths: ["/tmp"], schedule: Schedule(kind: .daily, hour: 3, minute: 30))
check(Scheduler.slots(plan.schedule, after: date(2026, 12, 18, 0, 0), through: date(2026, 12, 20, 12, 0), calendar: cal)
      == [date(2026, 12, 18, 3, 30), date(2026, 12, 19, 3, 30), date(2026, 12, 20, 3, 30)], "slots between two times")
let asleep = Scheduler.decide(plan, covered: nil, lastAttempt: date(2026, 12, 17, 4, 0), now: date(2026, 12, 20, 12, 0), calendar: cal)
check(asleep.run == date(2026, 12, 20, 3, 30) && asleep.skipped == [date(2026, 12, 18, 3, 30), date(2026, 12, 19, 3, 30)],
      "after sleep: one run for the latest missed slot, the rest skipped")
check(Scheduler.decide(plan, covered: date(2026, 12, 20, 3, 30), lastAttempt: nil, now: date(2026, 12, 20, 12, 0), calendar: cal) == Scheduler.Decision(),
      "a covered slot isn't started again")
check(Scheduler.decide(plan, covered: nil, lastAttempt: nil, now: date(2026, 12, 20, 3, 30).addingTimeInterval(30), calendar: cal).run == date(2026, 12, 20, 3, 30)
      && Scheduler.decide(plan, covered: nil, lastAttempt: nil, now: date(2026, 12, 20, 4, 30), calendar: cal) == Scheduler.Decision(),
      "a new plan starts at its next slot; it doesn't catch up on the past")
check(!StatusInputs(config: Config()).state(plan).schedulePaused, "without a pause event the schedule starts active")
// the pre-start question, 5 minutes ahead, and what each answer does at the slot
var asking = plan; asking.askFirst = true
let slot330 = date(2026, 12, 20, 3, 30)
check(Scheduler.promptDue(asking, asked: [], now: date(2026, 12, 20, 3, 26), calendar: cal) == slot330
      && Scheduler.promptDue(asking, asked: [slot330], now: date(2026, 12, 20, 3, 27), calendar: cal) == nil
      && Scheduler.promptDue(asking, asked: [], now: date(2026, 12, 20, 3, 20), calendar: cal) == nil
      && Scheduler.promptDue(plan, asked: [], now: date(2026, 12, 20, 3, 26), calendar: cal) == nil,
      "the question is asked once, 5 minutes before the slot, only for ask-first plans")
let lastRan = date(2026, 12, 19, 3, 30)
check(Scheduler.decide(asking, covered: lastRan, lastAttempt: nil, now: date(2026, 12, 20, 3, 30), calendar: cal).run == slot330,
      "no answer: runs on time")
check(Scheduler.decide(asking, covered: lastRan, lastAttempt: nil, now: date(2026, 12, 20, 3, 27), answers: [slot330: .run], calendar: cal).run == slot330,
      "Run Now: starts at once and covers the slot")
check(Scheduler.decide(asking, covered: lastRan, lastAttempt: nil, now: date(2026, 12, 20, 3, 30), answers: [slot330: .skip], calendar: cal)
      == Scheduler.Decision(skippedAtPrompt: slot330), "Skip: the slot is recorded skipped")
check(Scheduler.decide(asking, covered: lastRan, lastAttempt: nil, now: date(2026, 12, 20, 4, 0), answers: [slot330: .postpone], calendar: cal) == Scheduler.Decision()
      && Scheduler.decide(asking, covered: lastRan, lastAttempt: nil, now: date(2026, 12, 20, 4, 31), answers: [slot330: .postpone], calendar: cal).run == slot330,
      "Postpone: held for an hour, then runs")
check(PreStartPrompt.parse(token: PreStartPrompt.token(planID: "a|b", slot: slot330)).map { $0.planID == "a|b" && $0.slot == slot330 } == true,
      "the question's token carries plan and slot")
check(Scheduler.state(.enabled) == .on && !Scheduler.state(.requiresApproval).isOn && Scheduler.state(.requiresApproval).text.contains("Login Items")
      && Scheduler.state(.notRegistered) == .off("not set up") && !Scheduler.state(.notFound).isOn, "background item status maps to on/off with a reason")
check(Scheduler.legacyLabels(["io.github.zblach.macrest.plan.docs.plist", "io.github.zblach.macrest.cleanup.ab12.plist",
                              "io.github.zblach.macrest.tick.plist", "local.zblach.backup-b2.plist", "com.other.plan.x.plist",
                              "io.github.zblach.macrest.plan.notes.plist.bak"])
      == ["io.github.zblach.macrest.plan.docs", "io.github.zblach.macrest.cleanup.ab12"], "only our own old per-plan and cleanup agents are retired")
check(Plan.installProblem(bundlePath: "/Applications/macrest.app", home: "/Users/u") == nil, "/Applications is fine")
check(Plan.installProblem(bundlePath: "/Users/u/Applications/macrest.app", home: "/Users/u") == nil, "~/Applications is fine")
check(Plan.installProblem(bundlePath: "/private/var/folders/x/AppTranslocation/ABC/d/macrest.app", home: "/Users/u") != nil, "translocated copy refused")
check(Plan.installProblem(bundlePath: "/Users/u/src/macrest/build/macrest.app", home: "/Users/u") != nil, "build dir refused")

// MARK: Retention
check(Retention().args == ["--keep-daily", "7", "--keep-weekly", "4", "--keep-monthly", "12"], "default retention args")
check(Retention(keepDaily: nil, keepWeekly: nil, keepMonthly: nil).isEmpty, "empty retention")

// MARK: restic parsing
check(ResticDate.parse("2026-12-18T08:52:31.123456789-05:00") != nil, "nanosecond date")
check(ResticDate.parse("2026-12-18T08:52:31-05:00") != nil, "plain date")
check(ResticDate.parse("nope") == nil, "garbage date")
if case .progress(let p) = ResticParsing.parseBackupLine(
    #"{"message_type":"status","percent_done":0.5,"total_files":10,"files_done":5,"total_bytes":2000,"bytes_done":1000,"seconds_remaining":12}"#) {
    check(p.percent == 0.5 && p.filesDone == 5 && p.secondsRemaining == 12, "status fields")
} else { check(false, "status line parsed") }
if case .summary(let s) = ResticParsing.parseBackupLine(
    #"{"message_type":"summary","files_new":3,"files_changed":1,"data_added":4096,"snapshot_id":"abc"}"#) {
    check(s.snapshotId == "abc" && s.dataAdded == 4096, "summary fields")
} else { check(false, "summary line parsed") }
if case .other = ResticParsing.parseBackupLine("garbage") {} else { check(false, "garbage ignored") }

let snapJSON = #"[{"time":"2026-12-18T08:52:31.123456789-05:00","tree":"t","paths":["/a"],"hostname":"h","username":"u","tags":["plan:x"],"id":"abcdef0123","short_id":"abcdef01"}]"#
if let s = try? Restic.decoder.decode([Snapshot].self, from: Data(snapJSON.utf8)) {
    check(s.first?.shortId == "abcdef01" && s.first?.tags == ["plan:x"], "snapshot decode")
} else { check(false, "snapshot JSON decodes") }

// MARK: locks, status files, event log
let lockURL = AppPaths.lock("lk")
check(!RunLock.isHeld(lockURL), "lock free initially")
var held = RunLock.tryAcquire(lockURL)
check(held != nil, "acquire lock")
check(RunLock.tryAcquire(lockURL) == nil, "second acquire refused while held")
check(RunLock.isHeld(lockURL), "isHeld sees the lock")
held = nil
check(!RunLock.isHeld(lockURL), "lock released on dealloc")

let st = RunStatus(opID: UUID(), planID: "st", pid: getpid(), start: Date(), progress: BackupProgress(), stopping: false)
RunFiles.write(st)
check(RunFiles.active().contains { $0.planID == "st" }, "live status visible for a live pid")
RunFiles.write(RunStatus(opID: UUID(), planID: "dead", pid: 999_999, start: Date()))
check(!RunFiles.active().contains { $0.planID == "dead" }, "status of a dead pid is ignored")
RunFiles.remove("st"); RunFiles.remove("dead")
check(RunFiles.active().isEmpty, "status files removed")

History.ensureExists()
// overlapping ticks: one slot, many claimers, exactly one winner
let slot = date(2026, 12, 20, 3, 30)
let claims = Locked<[Int64]>([])
DispatchQueue.concurrentPerform(iterations: 8) { _ in
    if let id = History.claimSlot(planID: "tick", repoKey: "r", slot: slot) { claims.with { $0.append(id) } }
}
check(claims.with { $0.count } == 1 && History.claimSlot(planID: "tick", repoKey: "r", slot: slot) == nil, "a slot is claimed once, however many ticks overlap")
History.skipSlots(planID: "tick", repoKey: "r", [date(2026, 12, 21, 3, 30), date(2026, 12, 22, 3, 30)], reason: "missed while asleep or off")
check(History.lastCoveredSlot(planID: "tick") == date(2026, 12, 22, 3, 30), "skipped slots count as covered")
check(History.intents(planID: "tick").map(\.type) == ["scheduled", "skipped"], "intents: one scheduled, one skipped record")
var a = OperationRecord(kind: .backup, planID: "p", repoID: "r", title: "p")
a.pid = getpid()
History.append(a)
a.status = .success; a.message = "done"; a.end = Date()
History.append(a, log: "full log text")
History.append(a)   // a later write without a log must not erase it
var crashed = OperationRecord(kind: .backup, planID: "c", repoID: "r", title: "c")
crashed.pid = 999_999
History.append(crashed)
if let newer = RunLock.tryAcquire(AppPaths.lock("c")) {
    withExtendedLifetime(newer) {
        check(!History.isAlive(crashed), "a new attempt's lock cannot revive a crashed worker")
    }
}
let loaded = History.load()
check(loaded.filter { $0.id == a.id }.count == 1, "a run shows once, computed from its start and finish events")
check(loaded.first { $0.id == a.id }?.status == .success, "the latest finish wins")
check(loaded.first { $0.id == a.id }?.message == "done" && loaded.first { $0.id == a.id }?.end != nil, "fields round-trip")
check(History.log(for: a.id) == "full log text", "run log stored with the row and kept across later writes")
check(loaded.first { $0.id == crashed.id }?.status == .failed && loaded.first { $0.id == crashed.id }?.message.hasPrefix("Interrupted") == true, "dead running record reported as interrupted")

// write-once (DECISIONS 33): rows are never changed or removed; state is computed and replays identically
func sqlite(_ sql: String) -> Int32 {
    var db: OpaquePointer?
    guard sqlite3_open(AppPaths.history.path, &db) == SQLITE_OK else { return -1 }
    defer { sqlite3_close(db) }
    return sqlite3_exec(db, sql, nil, nil, nil)
}
History.intent(planID: "p", repoKey: "r", manual: true)
check(History.intentCount(planID: "p") == 1, "an intent is recorded")
check(sqlite("UPDATE events SET type = 'x'") != SQLITE_OK && sqlite("DELETE FROM events") != SQLITE_OK
      && sqlite("UPDATE intents SET type = 'x'") != SQLITE_OK && sqlite("DELETE FROM intents") != SQLITE_OK,
      "UPDATE and DELETE on events and intents are rejected by triggers")
let startsNow = History.events(type: "attempt_started"), finishesNow = History.events(type: "attempt_finished")
check(finishesNow.filter { $0.payload.contains(a.id.uuidString) }.count == 2, "each finish appends; nothing is overwritten")
let replayed = History.runs(starts: startsNow.shuffled(), finishes: finishesNow)
check(replayed.map(\.id) == History.load().map(\.id) && replayed.map(\.status) == History.load().map(\.status),
      "computed runs are the same when replayed")
// a runner killed mid-phase: its start and log chunks remain, no finish; replay shows Interrupted with the partial log
var killed = OperationRecord(kind: .backup, planID: "killed", repoID: "r", title: "killed")
killed.pid = 999_999
History.append(killed)
History.logChunk(attempt: killed.id, planID: "killed", seq: 0, phase: "Scanning", text: "[10:00:00] · Scanning\n")
History.logChunk(attempt: killed.id, planID: "killed", seq: 1, phase: "Uploading new data", text: "[10:00:09] · Uploading new data\n")
let killedRun = History.load().first { $0.id == killed.id }
check(killedRun?.status == .failed && killedRun?.message == "Interrupted · runner exited without finishing (last phase: uploading new data)",
      "a killed run reads as Interrupted with its last phase")
check(History.log(for: killed.id)?.contains("Uploading new data") == true && History.log(for: killed.id)?.contains("Scanning") == true,
      "a killed run keeps the log it had appended")
check(HaltPolicy.consecutiveFailures(planID: "killed", in: History.load()) == 1, "an interrupted run counts toward halting")
_ = History.reconcileWorkers()
_ = History.reconcileWorkers()
check(History.events(type: "attempt_finished", attempt: killed.id).count == 1,
      "agent reconciliation seals a dead attempt exactly once")
// the app opens read-only: its writes go to the forwarder (macrest-run), never the file
var forwarded: [History.Event] = []
let rowsBefore = History.events(type: "observation").count
History.readOnly = true
History.forwarder = { forwarded += $0 }
History.observe(SnapshotObservation(planID: "p", repoKey: "r", at: Date(), count: 1, newest: nil))
History.readOnly = false
History.forwarder = nil
check(forwarded.count == 1 && History.events(type: "observation").count == rowsBefore, "the app can't write: its facts are forwarded")
// identity is generated, never typed (DECISIONS 37): an earlier build's config and history convert once, and a rename
// afterwards changes nothing but the label
let idHome = home + "-ids"
try? FileManager.default.createDirectory(atPath: idHome, withIntermediateDirectories: true)
setenv("MACREST_HOME", idHome, 1)
try? #"""
{"plans":[{"id":"br-restic-laptop","repositoryID":"repo-1a2b3c4d","paths":["/a"],"extraTags":["laptop"]},
          {"id":"smoke","repositoryID":"repo-1a2b3c4d","paths":["/b"]}],
 "repositories":[{"id":"repo-1a2b3c4d","name":"B2","uri":"b2:bucket:restic","password":{"stored":{}},"env":{"B2_ACCOUNT_KEY":{"stored":{}}}}]}
"""#.write(to: AppPaths.config, atomically: true, encoding: .utf8)
let before = ConfigStore.load()
let oldKey = before.repositories[0].key, oldSlots = before.repositories[0].storedSlots
var oldRun = OperationRecord(kind: .backup, planID: "br-restic-laptop", repoID: oldKey, title: "br-restic-laptop")
oldRun.start = Date().addingTimeInterval(-7200); oldRun.end = oldRun.start.addingTimeInterval(60); oldRun.status = .success; oldRun.message = "ok"
History.append(oldRun, log: "old log")
History.observe(SnapshotObservation(planID: "br-restic-laptop", repoKey: oldKey, at: Date(), count: 7, newest: oldRun.end))
History.observe(SnapshotObservation(planID: "repo:repo-1a2b3c4d", repoKey: oldKey, at: Date(), count: 212, newest: nil))
History.recordStats(RunStats(planID: "br-restic-laptop", at: Date(), totalFiles: 1, totalBytes: 2, dataAdded: 3, duration: 4))
History.cleanup(CleanupEvent(planID: "br-restic-laptop", repoKey: oldKey, at: Date(), kind: .pending, reason: "locked"))
let oldSlot = Date(timeIntervalSince1970: 1_797_000_000)
_ = History.claimSlot(planID: "br-restic-laptop", repoKey: oldKey, slot: oldSlot)
let rowsBeforeIDs = History.events(after: 0).count
var heldLock = RunLock.tryAcquire(AppPaths.lock("smoke"))
check(!StableIdentity.convert() && ConfigStore.load() == before, "a backup running under its old name postpones the conversion")
withExtendedLifetime(heldLock) {}
heldLock = nil
check(StableIdentity.convert() && !StableIdentity.convert(), "conversion happens once")
var ids = ConfigStore.load()
let lapID = ids.plan(matching: "br-restic-laptop")?.id ?? ""
check(StableID.isValid(lapID) && ids.plans.allSatisfy { StableID.isValid($0.id) && $0.repo.id == ids.repositories[0].id } && StableID.isValid(ids.repositories[0].id)
      && ids.plans.map(\.name) == ["br-restic-laptop", "smoke"] && ids.repositories[0].name == "B2", "every plan and repository has a UUID and keeps its name")
check(ConfigStore.load() == ids && ConfigStore.load().plans[0].id == lapID, "ids are the same on every start")
check(FileManager.default.fileExists(atPath: idHome + "/config-before-ids.json"), "the config from before ids is kept")
check(ids.repositories[0].storedSlots.isSuperset(of: oldSlots) && ids.repositories[0].storedSlots.contains(ids.repositories[0].id + "/password"),
      "Keychain: values typed into the earlier build are still found, next to the repository's own slots")
func seenAs(_ id: String, _ what: String) {
    check(History.load().first { $0.id == oldRun.id }?.planID == id && History.log(for: oldRun.id) == "old log"
          && History.latestObservations()[id]?.count == 7 && History.recentStats(planID: id).count == 1
          && History.lastCoveredSlot(planID: id) == oldSlot && History.intentCount(planID: id) == 1
          && CleanupState.pending(History.cleanupEvents()).map(\.planID) == [id], "\(what): runs, observations, stats, claimed slots and cleanup are this plan's")
}
seenAs(lapID, "after conversion")
check(History.latestObservations()["repo:" + ids.repositories[0].id]?.count == 212 && History.load().first { $0.id == oldRun.id }?.repoID == ids.repositories[0].id,
      "after conversion: the repository's observation and rows are its own")
// the same log with the old config back (a restored backup): the same ids again
ConfigStore.save(before)
check(StableIdentity.convert() && ConfigStore.load() == ids, "converting the old config again gives the same ids")
// rename
let healthBefore = Status.health(ids.plans[0], StatusStore.load())
func snapshot(_ tags: [String], _ id: String) -> Snapshot {
    try! Restic.decoder.decode(Snapshot.self, from: Data(#"{"time":"2026-12-18T10:00:00Z","tree":"t","paths":["/a"],"hostname":"mbp","tags":["\#(tags.joined(separator: "\",\""))"],"id":"\#(id)","short_id":"\#(id)"}"#.utf8))
}
let tagged = [snapshot(["plan:br-restic-laptop", "created-by:macrest"], "old"), snapshot(["plan-id:" + lapID, "plan:br-restic-laptop"], "new"),
              snapshot(["laptop"], "script"), snapshot(["plan-id:other", "plan:br-restic-laptop"], "stranger")]
let mineBefore = tagged.filter { ids.plans[0].owns(tags: $0.tags ?? []) }.map(\.id)
check(mineBefore == ["old", "new", "script"], "matching: the id tag, the old name on snapshots without an id, the extra tags; never another plan's id (\(mineBefore))")
let forgetBefore = Restic.forgetArgs(plan: ids.plans[0], hosts: ["mbp"]), lockBefore = AppPaths.lock(ids.plans[0].id), slotsBefore = ids.repositories[0].storedSlots
var renamedPlan = ids.plans[0]; renamedPlan.name = "Laptop, everything"
Commands(runner: "/nonexistent", home: nil).savePlan(renamedPlan, in: &ids)
var renamedRepo = ids.repositories[0]; renamedRepo.name = "Backblaze"
try? Commands(runner: "/nonexistent", home: nil).saveRepository(renamedRepo, stored: StoredSecrets(), in: &ids)
ids = ConfigStore.load()
check(ids.plans[0].name == "Laptop, everything" && ids.plans[0].id == lapID && ids.plans[0].repo.name == "Backblaze" && ids.plans.count == 2, "names are editable; the ids stay")
seenAs(lapID, "after a rename")
check(Status.health(ids.plans[0], StatusStore.load()) == healthBefore, "after a rename: same health")
check(tagged.filter { ids.plans[0].owns(tags: $0.tags ?? []) }.map(\.id) == mineBefore
      && ParentSelection.choose(ids.plans[0], snapshots: [tagged[0]], hosts: ["mbp"])?.id == "old", "after a rename: same snapshots, same parent")
check(Restic.forgetArgs(plan: ids.plans[0], hosts: ["mbp"]) == forgetBefore && forgetBefore.contains("--dry-run") && forgetBefore.contains("plan-id:" + lapID) && forgetBefore.contains("plan:br-restic-laptop")
      && !forgetBefore.contains("laptop"), "after a rename: same retention scope, and never the adopted extra tags (\(forgetBefore.joined(separator: " ")))")
check(AppPaths.lock(ids.plans[0].id) == lockBefore && ids.repositories[0].storedSlots == slotsBefore, "after a rename: same lock and Keychain slots")
check(History.events(type: "renamed").map(\.payload) == [#"{"from":"br-restic-laptop","kind":"plan","to":"Laptop, everything"}"#, #"{"from":"B2","kind":"repository","to":"Backblaze"}"#],
      "renames are recorded, old and new (\(History.events(type: "renamed").map(\.payload)))")
check(ids.plan(matching: "Laptop, everything")?.id == lapID && ids.plan(matching: lapID)?.id == lapID && ids.plan(matching: "br-restic-laptop")?.id == lapID,
      "the command line finds a plan by name, id or its old name")
// a new plan takes the freed name: a new id, and a label the renamed plan's retention can't match
var reuse = Plan(name: "br-restic-laptop", repo: ids.repositories[0], paths: ["/c"])
check(ids.nameProblem(reuse.name, planID: "") == nil && ids.nameProblem("LAPTOP, everything", planID: "") != nil, "a freed name can be used again; a taken one can't")
Commands(runner: "/nonexistent", home: nil).savePlan(reuse, in: &ids)
reuse = ids.plans.last!
check(StableID.isValid(reuse.id) && reuse.id != lapID && ids.plan(matching: "br-restic-laptop")?.id == reuse.id && reuse.labelTag(others: ids.plans) == nil
      && ids.plans[0].labelTag(others: ids.plans) == "plan:Laptop  everything" && !reuse.owns(tags: ["plan:br-restic-laptop"]),
      "a new plan under an old name shares neither history nor snapshots, and isn't tagged with it")
check(History.lastCoveredSlot(planID: reuse.id) == nil, "a new plan under an old name starts with no history")
check(History.events(after: 0).count == rowsBeforeIDs + 5 + 2, "conversion and renames only append (\(History.events(after: 0).count - rowsBeforeIDs) rows)")
// stored values: which slots to read comes from the config, not from the request
var forged = ids.repositories[0]; forged.id = "x"; forged.legacyKeys = ["someone-elses"]
check(forged.filed(as: ids.saved(forged)).slotKeys == ids.repositories[0].slotKeys, "a request can't name another repository's Keychain slots")
setenv("MACREST_HOME", home, 1)
try? FileManager.default.removeItem(atPath: idHome)
// a legacy `runs` table converts once, losslessly, and is kept as runs_legacy
let legacyHome = home + "-legacy"
try? FileManager.default.createDirectory(atPath: legacyHome, withIntermediateDirectories: true)
setenv("MACREST_HOME", legacyHome, 1)
_ = sqlite("CREATE TABLE runs (id TEXT PRIMARY KEY, kind TEXT, plan_id TEXT, repo_key TEXT, title TEXT, started REAL, ended REAL, status TEXT, message TEXT, pid INTEGER, log TEXT)")
let legacyID = UUID().uuidString
_ = sqlite("INSERT INTO runs VALUES ('\(legacyID)', 'backup', 'zfs', 'k', 'zfs', 1000, 1100, 'success', '5 GB added', 42, 'the log')")
_ = sqlite("INSERT INTO runs VALUES ('\(UUID().uuidString)', 'backup', 'zfs', 'k', 'zfs', 2000, 2005, 'failed', 'dial tcp: timeout', 43, NULL)")
let converted = History.load()
check(converted.count == 2 && converted.contains { $0.id.uuidString == legacyID && $0.status == .success && $0.message == "5 GB added" && $0.end == Date(timeIntervalSince1970: 1100) }
      && History.log(for: UUID(uuidString: legacyID)!) == "the log", "legacy runs convert to events, losslessly")
check(sqlite("SELECT 1 FROM runs_legacy") == SQLITE_OK && sqlite("SELECT 1 FROM runs") != SQLITE_OK, "the old table is kept as runs_legacy")
_ = History.load()
check(History.load().count == 2, "conversion happens once")
// read-only after the writer closed (idle WAL): the app's normal case
History.readOnly = true
check(History.load().count == 2 && History.available, "the app's read-only open reads an idle database")
History.readOnly = false
// an old database the app opens before macrest-run converted it: unknown, not empty-and-overdue
let rawHome = home + "-raw"
try? FileManager.default.createDirectory(atPath: rawHome, withIntermediateDirectories: true)
setenv("MACREST_HOME", rawHome, 1)
_ = sqlite("CREATE TABLE runs (id TEXT PRIMARY KEY, kind TEXT, plan_id TEXT, repo_key TEXT, title TEXT, started REAL, ended REAL, status TEXT, message TEXT, pid INTEGER, log TEXT)")
_ = sqlite("INSERT INTO runs VALUES ('\(UUID().uuidString)', 'backup', 'zfs', 'k', 'zfs', 1000, 1100, 'success', 'ok', 42, NULL)")
History.readOnly = true
check(History.load().isEmpty && !History.available, "before conversion the app reports the log as unavailable, not empty")
History.readOnly = false
History.ensureExists()  // what `macrest-run record` does at app launch
History.readOnly = true
check(History.load().count == 1 && History.available, "after the launch step the app reads the converted log")
History.readOnly = false
try? FileManager.default.removeItem(atPath: rawHome)
setenv("MACREST_HOME", home, 1)
try? FileManager.default.removeItem(atPath: legacyHome)

// MARK: secret sources / restic env
if let r = try? JSONDecoder().decode(Repo.self, from: Data(#"{"uri":"/tmp/x"}"#.utf8)) {
    check(r.password == .stored && r.env.isEmpty && r.flags.isEmpty, "minimal repo JSON decodes with defaults")
} else { check(false, "minimal repo JSON decodes") }
let fancy = Repo(uri: "b2:bkt:x", password: .keychain(service: "restic-b2-pass", account: "restic"),
                 env: ["B2_ACCOUNT_ID": .keychain(service: "kid", account: "restic"), "X": .command("echo hi"), "Y": .file("/tmp/y"), "Z": .stored])
let fancyPlan = Plan(id: "p", repo: fancy, paths: ["/a"], extraTags: ["laptop"], expectedWithinHours: 30)
if let d = try? JSONEncoder().encode(Config.with(fancyPlan)), let back = try? JSONDecoder().decode(Config.self, from: d) {
    check(back.plans == [fancyPlan], "plan with embedded repo and secret sources round-trips")
} else { check(false, "config encode/decode") }
if let old = try? JSONDecoder().decode(Config.self, from: Data(#"{"repos":[{"id":"r","uri":"/x"}],"plans":[{"id":"p","repoID":"r"}]}"#.utf8)) {
    check(old.plans.count == 1 && old.plans[0].repo.uri.isEmpty, "pre-refactor config loads without crashing")
} else { check(false, "pre-refactor config decodes") }
check(Repo(uri: "/a/b").key == Repo(uri: "/a/b/").key && Repo(uri: "/a/b").key != Repo(uri: "/a/c").key, "repo key ignores trailing slash, differs by location")
check(Schedule(kind: .daily).expectedWindowHours == 26 && Schedule(kind: .interval, intervalHours: 6).expectedWindowHours == 13, "derived overdue windows")
check(Plan(id: "a").owns(tags: ["plan:a"]) && !Plan(id: "a").owns(tags: ["laptop"]) && Plan(id: "a", extraTags: ["laptop"]).owns(tags: ["laptop"]), "match tags: own tag, or adopted tags")

check(SecretResolver.shellQuote("a'b") == "'a'\\''b'", "shell quoting")
// Scoped Keychain access (DECISIONS 24): no code path shells out to `security`, and listing never asks for secrets.
let sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let swiftFiles = (FileManager.default.enumerator(atPath: sourceDir.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".swift") && !$0.hasPrefix("selfcheck") }
let securityUses = swiftFiles.filter { (try? String(contentsOfFile: sourceDir.path + "/" + $0, encoding: .utf8))?.contains("/usr/bin/" + "security") == true }
check(!swiftFiles.isEmpty && securityUses.isEmpty, "no code runs /usr/bin/security (\(securityUses))")
let storeSrc = (try? String(contentsOfFile: sourceDir.path + "/MacrestCore/Store.swift", encoding: .utf8)) ?? ""
if let r = storeSrc.range(of: "func existingItems"), let e = storeSrc[r.upperBound...].range(of: "\n    }\n") {
    let body = storeSrc[r.upperBound..<e.lowerBound]
    check(body.contains("kSecReturnAttributes") && !body.contains("kSecReturnData"), "listing Keychain items asks for names only, never secrets")
} else { check(false, "existingItems found") }
check((try? Shell.capture("printf 'secret\\n\\n'")) == "secret", "capture trims trailing newlines")
check((try? Shell.capture("exit 3")) == nil, "failing command throws")
check((try? Shell.capture("sleep 5", timeout: 0.5)) == nil, "slow command times out")
do {  // the deadline takes the whole tree: a grandchild holding stdout can't keep the read open
    let t0 = Date()
    check((try? Shell.capture("sleep 30 & echo hi; wait", timeout: 0.5)) == nil && Date().timeIntervalSince(t0) < 5,
          "timeout kills grandchildren too (\(Date().timeIntervalSince(t0))s)")
    let c = try? SpawnedProcess.capture("/bin/echo", ["--", "-x"], timeout: 5)
    check(c?.status == 0 && String(decoding: c?.stdout ?? Data(), as: UTF8.self) == "-- -x\n", "capture returns stdout and status")
}
do {  // an unreadable config is reported and left alone, never moved aside or treated as empty
    let saved = try? Data(contentsOf: AppPaths.config)
    try? Data("{ not json".utf8).write(to: AppPaths.config)
    let bad = ConfigStore.load(), again = ConfigStore.load()
    check(bad.loadFailed && again.loadFailed && bad.loadError?.contains("JSON") == true
          && FileManager.default.fileExists(atPath: AppPaths.config.path), "invalid config: loadFailed, file untouched (\(bad.loadError ?? "-"))")
    ConfigStore.save(bad)
    check((try? Data(contentsOf: AppPaths.config)) == Data("{ not json".utf8), "nothing saves over an invalid config")
    if let s = saved { try? s.write(to: AppPaths.config) } else { try? FileManager.default.removeItem(at: AppPaths.config) }
}

let secretFile = home + "/pw.txt"
try? "filepw\n".write(toFile: secretFile, atomically: true, encoding: .utf8)
let base = ["RESTIC_PASSWORD": "leak", "RESTIC_REPOSITORY": "leak", "HOME": "/h", "PATH": "/usr/bin"]
if let e = try? ResticEnv.make(repo: Repo(uri: "/r", password: .command("echo pw")), base: base) {
    check(e["RESTIC_PASSWORD"] == "pw" && e["RESTIC_PASSWORD_COMMAND"] == nil, "command password resolved once into env, inherited RESTIC_PASSWORD replaced")
    check(e["RESTIC_REPOSITORY"] == "/r" && e["HOME"] == "/h", "repository set, base env kept")
    check(e["PATH"]?.hasPrefix("/opt/homebrew/bin:") == true, "PATH extended")
} else { check(false, "command password env") }
if let e = try? ResticEnv.make(repo: Repo(uri: "/r", password: .file(secretFile)), base: [:]) {
    check(e["RESTIC_PASSWORD_FILE"] == secretFile && e["RESTIC_PASSWORD"] == nil, "file password via restic")
} else { check(false, "file password env") }
// MARK: health from the execution log (DECISIONS 26)
let logPlan = Plan(id: "lp", repo: Repo(id: "lr", uri: "/lr"), paths: ["/x"], schedule: Schedule(kind: .daily))
let t10 = ResticDate.parse("2026-12-18T10:00:00Z")!
var okRun = OperationRecord(kind: .backup, planID: "lp", repoID: "", title: "lp"); okRun.status = .success; okRun.end = t10.addingTimeInterval(7200)
okRun.repoID = logPlan.repo.ident
okRun.start = t10.addingTimeInterval(7100)
let seen = SnapshotObservation(planID: "lp", repoKey: logPlan.repo.ident, at: t10, count: 5, newest: t10)
var evidence = StatusInputs(config: Config(), observations: ["lp": seen], now: t10)
check(Protection(logPlan, evidence).state == .fresh, "observed matching snapshot")
evidence.history = [okRun]
check(Protection(logPlan, evidence).state == .unchecked, "a later successful run still needs verification")
evidence.observations["lp"] = SnapshotObservation(planID: "lp", repoKey: logPlan.repo.ident, at: okRun.end!, count: 0, newest: nil)
check(Status.health(logPlan, evidence) == .overdue(nil), "a later empty listing overrides success")
check(FreshnessCheck.evaluate(logPlan, newest: t10, now: t10.addingTimeInterval(27 * 3600)) != .missing
      && !FreshnessCheck.evaluate(logPlan, newest: t10, now: t10.addingTimeInterval(27 * 3600)).isOK, "an old recorded snapshot is overdue")

// MARK: privacy (DECISIONS 28)
let h = "/Users/alex"
// the macOS home-folder exclude preset: bundled, versioned, with a reason per entry; plans turn entries off
let homePreset = ExcludePreset.load(ExcludePreset.macOSHome)
check(homePreset?.version == 1 && (homePreset?.entries.count ?? 0) >= 15 && homePreset?.entries.allSatisfy { !$0.reason.isEmpty && $0.pattern.hasPrefix("$HOME/") } == true
      && homePreset?.entries.contains { $0.pattern == "$HOME/Library/Mobile Documents" } == true,
      "the home preset loads: version 1, every entry home-relative with its reason")
check(ExcludePreset.suggested(for: [NSHomeDirectory()]) == ExcludePreset.macOSHome && ExcludePreset.suggested(for: ["/opt/data"]) == nil
      && ExcludePreset.suggested(for: [NSHomeDirectory() + "/Documents"]) == nil, "suggested for a home-folder source only")
var presetPlan = Plan(id: "preset-p", repo: Repo(uri: "/r"), paths: ["/tmp"])
presetPlan.excludePreset = ExcludePreset.macOSHome
check(ExcludePreset.file(for: presetPlan) == homePreset?.url.path, "no entries off: restic reads the bundled file")
presetPlan.presetDisabled = ["$HOME/.cache"]
let filtered = ExcludePreset.file(for: presetPlan).flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
check(ExcludePreset.file(for: presetPlan) != homePreset?.url.path && !filtered.contains("$HOME/.cache") && filtered.contains("$HOME/Library/Caches"),
      "an entry turned off: restic reads a copy without it")
let presetBack = try? JSONDecoder().decode(Plan.self, from: JSONEncoder().encode(presetPlan))
check(presetBack?.excludePreset == ExcludePreset.macOSHome && presetBack?.presetDisabled == ["$HOME/.cache"], "preset and its toggles survive save and load")
check((try? JSONDecoder().decode(Plan.self, from: Data(#"{"id":"old","paths":["/a"]}"#.utf8)))?.excludePreset == nil, "older plans: no preset")
// the scrubber on its own
let scr = Scrubber([(name: "RESTIC_PASSWORD", value: "p@ss word/1"), (name: "RESTIC_COMPRESSION", value: "auto"), (name: "B2_ACCOUNT_KEY", value: "K005abcdEFGH")]) // betterleaks:allow
check(scr.scrub("pw p@ss word/1, url p%40ss%20word%2F1, json \"p@ss word\\/1\" key K005abcdEFGH mode auto")
      == "pw «redacted:RESTIC_PASSWORD», url «redacted:RESTIC_PASSWORD», json \"«redacted:RESTIC_PASSWORD»\" key «redacted:B2_ACCOUNT_KEY» mode auto",
      "raw, URL-encoded and JSON-escaped forms are redacted; short non-credentials are left alone")
check(Scrubber.scrubPatterns("rest:https://u:p@nas:8000/ s3:https://AKIA:secret@s3.example.com/b B2_ACCOUNT_KEY=abc x=1")
      == "rest:https://«redacted»@nas:8000/ s3:https://«redacted»@s3.example.com/b B2_ACCOUNT_KEY=«redacted» x=1",
      "URL userinfo and credential variables are removed by pattern")
// which sources need Full Disk Access, which need one folder's prompt, which need nothing
let needTable: [(String, Privacy.Need)] = [
    ("/", .fullDiskAccess), ("/Users", .fullDiskAccess), ("/Users/alex", .fullDiskAccess), ("~/", .fullDiskAccess),
    ("/Users/alex/Documents", .folder("Documents")), ("/Users/alex/Documents/taxes", .folder("Documents")),
    ("/Users/alex/Downloads", .folder("Downloads")), ("/Users/alex/Desktop/x", .folder("Desktop")),
    ("/Users/alex/Library/Mobile Documents/com~apple~CloudDocs", .folder("iCloud Drive")),
    ("/Volumes/USB/photos", .folder("Removable and network volumes")), ("/Volumes", .fullDiskAccess),
    ("/Users/alex/Library/Mail", .fullDiskAccess), ("/Users/alex/Library", .fullDiskAccess),
    ("/Users/alex/src", .none), ("/Users/alex/Downloadsx", .none), ("/opt/data", .none), ("/Users/alex/Pictures", .none),
]
let wrongNeeds = needTable.filter { Privacy.need($0.0.replacingOccurrences(of: "~", with: h), home: h) != $0.1 }
check(wrongNeeds.isEmpty, "privacy needs per source: \(wrongNeeds.map(\.0))")
let docs = Privacy.requirements(["/Users/alex/Documents/taxes", "/Users/alex/Downloads", "/Users/alex/src"], home: h)
check(docs == Privacy.Requirements(fullDiskAccess: false, folders: ["Documents", "Downloads"]), "folders are collected per plan")
check(Privacy.requirements(["/Users/alex", "/Users/alex/Documents"], home: h) == Privacy.Requirements(fullDiskAccess: true, folders: []),
      "Full Disk Access covers the folders")
check(Privacy.decide(docs, Privacy.Grants()) == .needsFolders(["Documents", "Downloads"]), "needs a grant: both folders")
check(Privacy.decide(docs, Privacy.Grants(fullDiskAccess: false, folders: ["Documents"])) == .needsFolders(["Downloads"]), "one granted, one to go")
check(Privacy.decide(docs, Privacy.Grants(fullDiskAccess: false, folders: ["Documents", "Downloads"])) == .ok, "already granted")
check(Privacy.decide(docs, Privacy.Grants(fullDiskAccess: true)) == .ok, "Full Disk Access grants everything")
check(Privacy.decide(Privacy.requirements(["/Users/alex/src"], home: h), Privacy.Grants()) == .ok, "unprotected: nothing to ask")
check(Privacy.decide(Privacy.requirements(["/Users/alex"], home: h), Privacy.Grants()) == .needsFullDiskAccess, "home folder: Full Disk Access")
let privacyEvents = [
    History.Event(at: Date(), planID: nil, repoKey: "", type: "privacy", payload: #"{"full_disk_access":false}"#),
    History.Event(at: Date(), planID: nil, repoKey: "", type: "privacy", payload: #"{"folder":"Documents","ok":true}"#),
    History.Event(at: Date(), planID: nil, repoKey: "", type: "privacy", payload: #"{"folder":"Downloads","ok":true}"#),
    History.Event(at: Date(), planID: nil, repoKey: "", type: "privacy", payload: #"{"folder":"Downloads","ok":false}"#),
]
check(Privacy.ask(.ok, plan: "p") == nil && Privacy.ask(.needsFolders(["Documents"]), plan: "p")?.title == "macOS will ask to let macrest-run access Documents"
      && Privacy.ask(.needsFullDiskAccess, plan: "p")?.fullDiskAccess == true, "the up-front warning: none when granted, the folder or Full Disk Access otherwise")
check(Privacy.grants(privacyEvents) == Privacy.Grants(fullDiskAccess: false, folders: ["Documents"]), "grants come from the log; a later denial wins")
check(RepositoryTest.decode(RepositoryTest.encode(.existing(total: 212, hosts: 2, listError: nil))) == .existing(total: 212, hosts: 2, listError: nil)
      && RepositoryTest.decode(RepositoryTest.encode(.existing(total: nil, hosts: 0, listError: "b2: 503"))) == .existing(total: nil, hosts: 0, listError: "b2: 503")
      && RepositoryTest.decode(RepositoryTest.encode(.failed("wrong\tpassword"))) == .failed("wrong\tpassword")
      && RepositoryTest.decode(RepositoryTest.encode(.empty)) == .empty, "repository test results survive the trip from macrest-run")
check(SpawnedProcess.canDisclaim, "responsibility can be disclaimed when starting macrest-run")
func spawnCheck() async {
    let sp = try? SpawnedProcess.launch("/bin/sh", ["-c", "echo hello; exit 4"], env: [:])
    var lines: [String] = []
    let got = Locked<[String]>([])
    if let sp { await PipeLines.read(sp.stdout) { l in got.with { $0.append(l) } } }
    lines = got.with { $0 }
    let code = await sp?.wait()
    check(lines == ["hello"] && code == 4, "disclaimed spawn passes output and exit status through (\(lines), \(String(describing: code)))")
}
await spawnCheck()
// A chatty stdout and a silent stderr (restic -v --json): both pipes drain, nothing waits for the other to end.
func chattyCheck() async {
    let script = NSTemporaryDirectory() + "macrest-chatty-\(UUID().uuidString).sh"
    try? "#!/bin/sh\nyes '{\"message_type\":\"verbose_status\",\"action\":\"unchanged\",\"item\":\"/x\"}' | head -n 20000\nsleep 1\n"
        .write(toFile: script, atomically: true, encoding: .utf8)
    chmod(script, 0o755)
    let count = Locked(0)
    let t0 = Date()
    let r = try? await Restic(binary: URL(fileURLWithPath: script), env: [:]).run(
        [], repo: Repo(uri: "/r"), onStdout: { _ in count.with { $0 += 1 } })
    check(r?.status == 0 && count.with { $0 } == 20000 && Date().timeIntervalSince(t0) < 10,
          "20,000 lines on stdout with a silent stderr are all read while the process runs (\(count.with { $0 }))")
    try? FileManager.default.removeItem(atPath: script)
}
await chattyCheck()

// MARK: progress (DECISIONS 30)
func line(_ s: String) -> BackupLine { ResticParsing.parseBackupLine(s) }
if case .progress(let p) = line(#"{"message_type":"status","percent_done":0.16,"total_files":900,"files_done":10,"total_bytes":106000000,"bytes_done":17000000}"#) {
    check(p.scanFinished == false, "no seconds_remaining yet: still scanning, totals provisional")
} else { check(false, "status parses") }
if case .progress(let p) = line(#"{"message_type":"status","percent_done":0.14,"total_files":2000000,"files_done":10,"total_bytes":267940000000,"bytes_done":36940000000,"seconds_remaining":5400,"current_files":["/Users/z/a.mov"]}"#) {
    check(p.scanFinished == false && p.currentFile == "/Users/z/a.mov", "seconds_remaining is only an estimate; current file kept")
} else { check(false, "status with eta parses") }
if case .file(let a, let item, let b) = line(#"{"message_type":"verbose_status","action":"modified","item":"/x/b1","duration":0.01,"data_size":2000000,"data_size_in_repo":2000214}"#) {
    check(a == .modified && item == "/x/b1" && b == 2000214, "verbose_status: action, item, bytes added to the repository")
} else { check(false, "verbose_status parses") }
if case .error(let item, let m) = line(#"{"message_type":"error","error":{"message":"open /x/secret: permission denied"},"during":"archival","item":"/x/secret"}"#) {
    check(item == "/x/secret" && m.contains("permission denied"), "error lines are recognised")
} else { check(false, "error parses") }
var clockT = Date(timeIntervalSince1970: 1000)
let tracker = ActivityTracker(parent: "s2 · Mac · 19 Dec", expectedTotalBytes: 230_000_000_000, expectedNewBytes: 1_000_000_000, clock: { clockT })
check(tracker.snapshot.phase == .index, "before any output: loading the index")
_ = tracker.feed(line(#"{"message_type":"status","percent_done":0.1,"total_files":500,"files_done":0,"total_bytes":5000000,"bytes_done":500000}"#))
check(tracker.snapshot.phase == .scanning && ProgressText.fraction(tracker.snapshot) == nil && ProgressText.headline(tracker.snapshot).hasPrefix("Scanning · 500 files"),
      "scanning: no percentage, 'Scanning · N files, X found' (\(ProgressText.headline(tracker.snapshot)))")
clockT += 2
_ = tracker.feed(line(#"{"message_type":"verbose_status","action":"scan_finished"}"#))
_ = tracker.feed(line(#"{"message_type":"status","percent_done":0.5,"total_files":1000,"files_done":500,"total_bytes":10000000,"bytes_done":5000000,"seconds_remaining":30}"#))
for i in 0..<30 { _ = tracker.feed(line(#"{"message_type":"verbose_status","action":"unchanged","item":"/x/f\#(i)","data_size":0,"data_size_in_repo":0}"#)) }
check(tracker.snapshot.phase == .checking && ProgressText.headline(tracker.snapshot).hasPrefix("Checking"),
      "after the scan, unchanged files: 'Checking … against the repository'")
clockT += 2
_ = tracker.feed(line(#"{"message_type":"verbose_status","action":"new","item":"/x/new.bin","data_size":3000000,"data_size_in_repo":2500000}"#))
check(tracker.snapshot.phase == .uploading && tracker.snapshot.uploadedBytes == 2_500_000 && tracker.snapshot.recent?.last?.text.hasPrefix("+ /x/new.bin") == true,
      "new data: uploading, bytes added counted, shown in recent lines")
_ = tracker.feed(line(#"{"message_type":"status","percent_done":0.4,"total_files":1000,"files_done":400,"total_bytes":10000000,"bytes_done":4000000,"seconds_remaining":30}"#))
check(ProgressText.fraction(tracker.snapshot) == 0.5, "the bar never goes backwards")
clockT += 10
_ = tracker.feed(line(#"{"message_type":"status","percent_done":0.7,"total_files":1000,"files_done":700,"total_bytes":10000000,"bytes_done":7000000,"seconds_remaining":10}"#))
check(tracker.snapshot.phase == .checking && tracker.snapshot.readBytesPerSec != nil, "no upload for a while: back to checking; read rate known")
for i in 0..<25 { _ = tracker.feed(line(#"{"message_type":"error","error":{"message":"denied"},"item":"/x/e\#(i)"}"#)) }
check(tracker.snapshot.errors == 25 && tracker.snapshot.recent?.count == 20, "errors counted; recent lines capped at 20")
_ = tracker.feed(line(#"{"message_type":"summary","files_new":1,"data_added":2500000,"total_bytes_processed":10000000,"total_duration":12.5}"#))
check(tracker.snapshot.phase == .saving, "summary: saving the snapshot")
check(ProgressText.timeLeft(tracker.snapshot) == nil && ProgressText.fraction(tracker.snapshot) == nil, "saving: no time left, indeterminate bar")

// Time left (DECISIONS 30, amended). A finalize-phase stream as restic sends it: everything read, the last packs
// uploading, and restic's own seconds_remaining exploding. None of it may reach the screen.
var fClock = Date(timeIntervalSince1970: 5000)
let fin = ActivityTracker(clock: { fClock })
for i in 0...40 {
    fClock += 1
    let done = min(268_000_000_000, Int64(i) * 6_700_000_000)
    _ = fin.feed(line(#"{"message_type":"status","percent_done":\#(Double(done) / 268e9),"total_files":900000,"files_done":\#(i * 22000),"total_bytes":268000000000,"bytes_done":\#(done),"seconds_remaining":\#(i < 40 ? 600 : 66806485000)}"#))
}
check(fin.snapshot.phase == .finalizing && ProgressText.timeLeft(fin.snapshot) == nil
      && ProgressText.fraction(fin.snapshot) == nil && !ProgressText.activity(fin.snapshot).contains("left"),
      "finishing: restic's exploding estimate is ignored; no time left, indeterminate bar (\(ProgressText.activity(fin.snapshot)))")
// estimating first, then a real estimate, then "slowed down" when the rate collapses
var eClock = Date(timeIntervalSince1970: 9000)
let etaT = ActivityTracker(usualSeconds: 3900, clock: { eClock })
var eDone: Int64 = 0
func eFeed(_ add: Int64, final: Bool = true) {
    if final { _ = etaT.feed(.scanFinished) }
    eClock += 1; eDone += add
    _ = etaT.feed(line(#"{"message_type":"status","percent_done":\#(Double(eDone) / 1e10),"total_files":10,"files_done":1,"total_bytes":10000000000,"bytes_done":\#(eDone)\#(final ? #","seconds_remaining":5"# : "")}"#))
    _ = etaT.feed(line(#"{"message_type":"verbose_status","action":"unchanged","item":"/x","data_size":0,"data_size_in_repo":0}"#))
}
for _ in 0..<5 { eFeed(10_000_000) }
check(ProgressText.timeLeft(etaT.snapshot) == "usually about 1 h 5 min", "before the rate is known: the plan's usual duration (\(ProgressText.timeLeft(etaT.snapshot) ?? "nil"))")
for _ in 0..<20 { eFeed(10_000_000) }
check(ProgressText.timeLeft(etaT.snapshot)?.hasPrefix("about ") == true && ProgressText.timeLeft(etaT.snapshot)?.hasSuffix(" left") == true,
      "after 15 s and 1%: an estimate (\(ProgressText.timeLeft(etaT.snapshot) ?? "nil"))")
for _ in 0..<6 { eFeed(100_000) }
check(ProgressText.timeLeft(etaT.snapshot) == "slowed down", "rate under 10% of the run's median: slowed down (\(ProgressText.timeLeft(etaT.snapshot) ?? "nil"))")
// duration formatting: two units, never negative, never raw hours, capped at a week
check(ProgressText.duration(-5) == "under a minute" && ProgressText.duration(.nan) == "more than a week" && ProgressText.duration(.infinity) == "more than a week"
      && ProgressText.duration(59) == "under a minute" && ProgressText.duration(12 * 60) == "12 min" && ProgressText.duration(130 * 60) == "2 h 10 min"
      && ProgressText.duration(3 * 86400 + 4 * 3600) == "3 days 4 h" && ProgressText.duration(8 * 86400) == "more than a week",
      "durations: under a minute, minutes, hours and minutes, days and hours, more than a week")
// property: random and edge streams (zero rate, rate dropping to nothing, totals shrinking, done past total) never
// produce a negative, raw-hours or beyond-a-week time left, and never one while finishing or saving
var rng = SystemRandomNumberGenerator()
var badETA: [String] = []
for _ in 0..<200 {
    var pc = Date(timeIntervalSince1970: 0)
    let t = ActivityTracker(usualSeconds: Bool.random(using: &rng) ? Double.random(in: 1...900_000, using: &rng) : nil, clock: { pc })
    var total = Int64.random(in: 0...500_000_000_000, using: &rng), done: Int64 = 0
    for _ in 0..<Int.random(in: 1...120, using: &rng) {
        pc += Double.random(in: 0.1...30, using: &rng)
        switch Int.random(in: 0..<6, using: &rng) {
        case 0: break                                                       // stalled
        case 1: total = max(0, total - Int64.random(in: 0...1_000_000_000, using: &rng))   // shrinking
        case 2: done += Int64.random(in: 0...50_000_000_000, using: &rng)                  // a burst, maybe past total
        default: done += Int64.random(in: 0...200_000_000, using: &rng)
        }
        let fin = Bool.random(using: &rng)
        _ = t.feed(line(#"{"message_type":"status","percent_done":\#(total > 0 ? min(1.5, Double(done) / Double(total)) : 0),"total_files":5,"files_done":1,"total_bytes":\#(total),"bytes_done":\#(done)\#(fin ? #","seconds_remaining":\#(Int.random(in: 0...Int(Int32.max), using: &rng))"# : "")}"#))
        if Bool.random(using: &rng) { _ = t.feed(line(#"{"message_type":"verbose_status","action":"new","item":"/y","data_size":10,"data_size_in_repo":10}"#)) }
        let snap = t.snapshot, text = ProgressText.timeLeft(snap) ?? ""
        let hours = text.range(of: #"(\d+) h"#, options: .regularExpression).flatMap { Int(text[$0].dropLast(2)) } ?? 0
        let days = text.range(of: #"(\d+) days"#, options: .regularExpression).flatMap { Int(text[$0].dropLast(5)) } ?? 0
        if (snap.etaSeconds ?? 0) < 0 || text.contains("-") || hours >= 48 || days > 7
            || (!ProgressText.estimablePhases.contains(snap.phase ?? .index) && !text.isEmpty) {
            badETA.append("\(snap.phase?.label ?? "?"): \(text)")
        }
    }
}
check(badETA.isEmpty, "time left over 200 random streams stays sane (\(badETA.prefix(3)))")
let snapsP = try! Restic.decoder.decode([Snapshot].self, from: Data(#"""
[{"time":"2026-12-18T10:00:00Z","tree":"t","paths":["/Users/alex"],"hostname":"Mac","id":"old","short_id":"old"},
 {"time":"2026-12-19T10:00:00Z","tree":"t","paths":["/Users/alex/"],"hostname":"Mac","id":"newer","short_id":"newer"},
 {"time":"2026-12-20T10:00:00Z","tree":"t","paths":["/Users/alex","/opt"],"hostname":"mbp","id":"otherpaths","short_id":"otherpaths"},
 {"time":"2026-12-20T11:00:00Z","tree":"t","paths":["/Users/alex"],"hostname":"stranger","id":"foreign","short_id":"foreign"}]
"""#.utf8))
let alexPlan = Plan(id: "z", repo: Repo(uri: "/r"), paths: ["/Users/alex"])
check(ParentSelection.choose(alexPlan, snapshots: snapsP, hosts: ["mbp", "Mac"])?.id == "newer", "parent: newest of this install's names with exactly the plan's paths")
check(ParentSelection.choose(alexPlan, snapshots: snapsP, hosts: ["mbp"]) == nil, "parent: nothing from this install's names → none (restic decides)")
check(ParentSelection.choose(Plan(id: "y", repo: Repo(uri: "/r"), paths: ["/Users/alex", "/opt"]), snapshots: snapsP, hosts: ["mbp"])?.id == "otherpaths",
      "parent: paths must match exactly")
let est = RunStats.expectation([10, 30, 20, 1000, 25].enumerated().map { RunStats(planID: "z", at: Date(timeIntervalSince1970: Double(100 - $0.offset)), totalFiles: 1, totalBytes: 500 + Int64($0.offset), dataAdded: Int64($0.element), duration: 1) })
check(est?.total == 500 && est?.new == 25, "estimate: last run's size, median of what recent runs added")

// MARK: heads-ups: sparse files (DECISIONS 30)
check(HeadsUp.isSparse(logical: 550_000_000_000, onDisk: 300_000_000) && !HeadsUp.isSparse(logical: 20_000_000_000, onDisk: 19_000_000_000)
      && !HeadsUp.isSparse(logical: 5_000_000_000, onDisk: 0), "sparse: ≥ 10 GB logical with under 10% on disk")
let sparseDir = home + "/sparse-src"
try? FileManager.default.createDirectory(atPath: sparseDir + "/vm", withIntermediateDirectories: true)
let sparseFD = open(sparseDir + "/vm/disk.img", O_CREAT | O_RDWR, 0o600); _ = ftruncate(sparseFD, 50_000_000_000); close(sparseFD)
try? "small".write(toFile: sparseDir + "/note.txt", atomically: true, encoding: .utf8)
let found = HeadsUp.scan(Plan(id: "s", repo: Repo(uri: "/r"), paths: [sparseDir], oneFileSystem: true))
check(found.complete && found.items.map(\.path) == [sparseDir + "/vm/disk.img"] && found.items.first?.logical == 50_000_000_000,
      "a fabricated 50 GB sparse file is found (\(found.items.map(\.path)))")
check(HeadsUp.summary(found.items).first?.hasPrefix("1 sparse disk image (50 GB logical") == true, "heads-up wording: \(HeadsUp.summary(found.items))")
let skipped = HeadsUp.scan(Plan(id: "s", repo: Repo(uri: "/r"), paths: [sparseDir], excludes: [sparseDir + "/vm"], oneFileSystem: true))
check(skipped.items.isEmpty, "an excluded folder is not walked")
check(HeadsUp.decode(HeadsUp.encode(found.items[0])) == found.items[0], "heads-ups survive the trip from macrest-run")
try? FileManager.default.removeItem(atPath: sparseDir)

// MARK: failed after success: warnings and cleanup (DECISIONS 32)
let composed = RunMessage.compose("5 GB added · 8 new, 7 changed", warnings: [RunMessage.cleanupPrefix + "repository locked", "37 files unreadable"])
check(RunMessage.split(composed).summary == "5 GB added · 8 new, 7 changed" && RunMessage.split(composed).warnings.count == 2
      && RunMessage.cleanupFailed(composed) && !RunMessage.cleanupFailed("5 GB added"), "summary line and warnings line")
let t0c = Date(timeIntervalSince1970: 1_000_000)
var evs = [CleanupEvent(planID: "p", repoKey: "k", at: t0c, kind: .pending, reason: "locked")]
var pend = CleanupState.pending(evs)
check(pend.count == 1 && pend[0].failedAttempts == 0 && CleanupState.nextAttempt(pend[0]) == t0c.addingTimeInterval(3600),
      "pending after a failed prune; first retry an hour later")
for i in 1...4 { evs.append(CleanupEvent(planID: "p", repoKey: "k", at: t0c.addingTimeInterval(Double(i) * 3600), kind: .failed, reason: "locked")) }
pend = CleanupState.pending(evs)
check(pend[0].failedAttempts == 4 && CleanupState.nextAttempt(pend[0]) == t0c.addingTimeInterval(4 * 3600 + 43200) && !CleanupState.escalated(pend[0], now: t0c.addingTimeInterval(5 * 3600)),
      "backoff grows to every 12 h; four failures is not yet red")
evs.append(CleanupEvent(planID: "p", repoKey: "k", at: t0c.addingTimeInterval(20 * 3600), kind: .failed))
check(CleanupState.escalated(CleanupState.pending(evs)[0], now: t0c.addingTimeInterval(21 * 3600)), "five failed attempts: red")
check(CleanupState.escalated(CleanupState.pending([CleanupEvent(planID: "q", repoKey: "k", at: t0c, kind: .pending)])[0], now: t0c.addingTimeInterval(3 * 86400 + 1)),
      "pending for three days: red")
evs.append(CleanupEvent(planID: "p", repoKey: "k", at: t0c.addingTimeInterval(22 * 3600), kind: .done))
check(CleanupState.pending(evs).isEmpty, "a successful cleanup clears it")

// MARK: plan editor logic
check(RepoLocation.Backend.b2.credentials.filter(\.required).map(\.key) == ["B2_ACCOUNT_ID", "B2_ACCOUNT_KEY"], "B2 needs account id and key")
check(RepoLocation.Backend.s3.credentials.filter(\.required).map(\.key) == ["AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"]
      && RepoLocation.Backend.s3.credentials.contains { $0.key == "AWS_DEFAULT_REGION" && !$0.required }, "S3 needs keys; region optional")
check(RepoLocation.Backend.rest.credentials.allSatisfy { !$0.required }, "REST credentials are optional")
check([RepoLocation.Backend.local, .sftp, .rclone, .other].allSatisfy { $0.credentials.isEmpty }, "local, SFTP, rclone: no credentials")
let schedPlan = Plan(id: "sched", repo: Repo(id: "r-s", uri: "/r-s"), paths: ["/x"],
                     schedule: Schedule(kind: .daily, hour: 3, minute: 30, weekdays: [1, 3, 5]))
var schedCfg = Config(); schedCfg.plans = [schedPlan]
let schedBack = try? JSONDecoder().decode(Config.self, from: try! JSONEncoder().encode(schedCfg))
check(schedBack?.plans.first?.schedule == schedPlan.schedule && schedBack?.plans.first?.paths == ["/x"],
      "plan round-trips with its schedule and sources")

for u in ["/Volumes/DEMO/restic", "sftp:alex@nas.lan:/tank/restic", "sftp:nas:/tank", "rest:https://u:p@h.example:8000/r",
          "s3:s3.amazonaws.com/bucket/sub/dir", "b2:bucket:path/x", "rclone:remote:path", "azure:c:/p"] {
    check(RepoLocation(uri: u).uri == u, "location round-trips through the editor fields: \(u)")
}
let sl = RepoLocation(uri: "sftp:alex@nas.lan:/tank/restic")
check(sl.backend == .sftp && sl.user == "alex" && sl.host == "nas.lan" && sl.path == "/tank/restic", "sftp fields")
check(RepoLocation(uri: "s3:http://minio.lan:9000/b/p").host == "http://minio.lan:9000"
      && RepoLocation(uri: "s3:http://minio.lan:9000/b/p").uri == "s3:http://minio.lan:9000/b/p", "s3 endpoint keeps its scheme")

let kcItems: [(service: String, account: String)] = [("restic-b2", "alex"), ("nas", "alex"), ("nas", "backup")]
check(KeychainLabel.label(service: "restic-b2", account: "alex", among: kcItems) == "restic-b2", "unique service: account hidden")
check(KeychainLabel.label(service: "nas", account: "backup", among: kcItems) == "nas · backup", "shared service: account shown")
var led = ConnectionLight()
check(led.state == .untested, "light starts untested")
led.begin(1); check(led.state == .testing, "test in progress")
led.finish(1, error: nil); check(led.state == .connected, "success turns green")
led.inputsChanged(1); check(led.state == .connected, "same inputs keep the result")
led.inputsChanged(2); check(led.state == .untested, "changed inputs: untested again")
led.begin(2); led.inputsChanged(3); led.finish(2, error: nil)
check(led.state == .untested, "a result for inputs edited mid-test is dropped")
led.begin(3); led.finish(3, error: "wrong password"); check(led.state == .failed("wrong password"), "failure turns red with the reason")
// The editors' shared save rule: valid fields can be saved, but only a green light saves without asking.
var rule = ConnectionLight()
check(rule.saveNeedsConfirmation, "untested: Save asks first")
rule.begin(7); rule.finish(7, error: nil); check(!rule.saveNeedsConfirmation, "passing test: Save without asking")
rule.inputsChanged(8); check(rule.saveNeedsConfirmation, "edit after a pass: asks again")
rule.begin(8); rule.finishEmpty(8); check(rule.saveNeedsConfirmation, "no repository there yet: asks")
rule.begin(9); rule.finish(9, error: "offline"); check(rule.saveNeedsConfirmation, "failed test: asks (offline destinations can still be saved)")

// A Keychain source is read by macrest-run itself (once per run); a missing item fails here, before restic.
check((try? ResticEnv.make(repo: Repo(uri: "/r", password: .keychain(service: "macrest-selfcheck-absent", account: "a")), base: [:])) == nil,
      "missing Keychain item fails while resolving, not inside restic")
if let e = try? ResticEnv.make(repo: Repo(uri: "/r", password: .stored, env: ["A": .stored, "B": .command("echo bee"), "C": .file(secretFile)]),
                               base: [:], stored: StoredSecrets(password: "typed", env: ["A": "ay"])) { // betterleaks:allow
    check(e["RESTIC_PASSWORD"] == "typed" && e["A"] == "ay" && e["B"] == "bee" && e["C"] == "filepw", "stored overrides + env sources resolve")
} else { check(false, "stored env") }
check((try? ResticEnv.make(repo: Repo(uri: "/no-such-repo-\(UUID().uuidString)", password: .stored), base: [:])) == nil,
      "missing stored password is an error, not an empty password")

// MARK: freshness
let snaps = try! Restic.decoder.decode([Snapshot].self, from: Data("""
[{"time":"2026-12-18T10:00:00Z","tree":"t","paths":["/a"],"hostname":"mbp","tags":["laptop"],"id":"a1","short_id":"a1"},
 {"time":"2026-12-17T09:00:00Z","tree":"t","paths":["/a"],"hostname":"mbp","tags":["laptop"],"id":"a0","short_id":"a0"},
 {"time":"2026-12-18T11:00:00Z","tree":"t","paths":["/b"],"hostname":"other","tags":["models"],"id":"b1","short_id":"b1"}]
""".utf8))
let t0 = ResticDate.parse("2026-12-18T10:00:00Z")!
let lap = Plan(id: "laptop", paths: ["/a"], schedule: Schedule(kind: .daily), extraTags: ["laptop"])
check(FreshnessCheck.evaluate(lap, snapshots: snaps, now: t0.addingTimeInterval(3600), hosts: ["mbp"]) == .fresh(snapshot: t0, deadline: t0.addingTimeInterval(26 * 3600)), "fresh within window")
check(!FreshnessCheck.evaluate(lap, snapshots: snaps, now: t0.addingTimeInterval(27 * 3600), hosts: ["mbp"]).isOK, "stale after window")
check(FreshnessCheck.evaluate(Plan(id: "x", extraTags: ["nope"]), snapshots: snaps) == .missing, "no matching tag is missing")
check(FreshnessCheck.evaluate(lap, snapshots: snaps, hosts: ["ghost"]) == .missing, "snapshots from another host don't count")
check(FreshnessCheck.latest(for: Plan(id: "m", extraTags: ["models"]), in: snaps, hosts: nil)?.id == "b1", "tag filter picks the matching snapshot")
check(FreshnessCheck.evaluate(Plan(id: "own"), snapshots: snaps) == .missing, "plan without adopted tags only counts its own plan: tag")
check(FreshnessCheck.evaluate(lap, snapshots: [], now: t0) == .missing, "empty repo is missing")
check(!localHostname().isEmpty, "local hostname available")
check(FreshnessCheck.evaluate(lap, snapshots: snaps, now: t0, hosts: ["new-name", "mbp"]).isOK, "snapshots under a known older host name still count")

// MARK: preconditions
check(Preconditions.parseDF("Filesystem 512-blocks Used Available Capacity Mounted on\n/dev/disk3s5 100 50 50 50% /System/Volumes/Data\n") == "/System/Volumes/Data", "df mount point")
check(Preconditions.parseDF("Filesystem 512-blocks Used Available Capacity Mounted on\nhost:/x 100 50 50 50% /Volumes/zfs root\n") == "/Volumes/zfs root", "df mount point with spaces")

// MARK: halt policy
func rec(_ s: OperationRecord.Status, _ plan: String = "p") -> OperationRecord {
    var r = OperationRecord(kind: .backup, planID: plan, repoID: "", title: plan); r.status = s; return r
}
check(HaltPolicy.consecutiveFailures(planID: "p", in: [rec(.failed), rec(.cancelled), rec(.failed), rec(.success), rec(.failed)]) == 2,
      "failures count back to the last success, skipping cancelled")
check(HaltPolicy.consecutiveFailures(planID: "p", in: [rec(.failed, "q"), rec(.failed)]) == 1, "other plans don't count")
check(HaltPolicy.transition(priorFailures: 2, status: .failed) == .halted, "Nth failure halts")
check(HaltPolicy.transition(priorFailures: 3, status: .failed) == .none, "further failures stay halted, no new transition")
check(HaltPolicy.transition(priorFailures: 3, status: .success) == .resumed, "success resumes")
check(HaltPolicy.transition(priorFailures: 1, status: .success) == .none, "success without halt is no transition")
check(HaltPolicy.consecutiveFailures(planID: "p", in: [rec(.couldntStart), rec(.skipped), rec(.failed), rec(.success)]) == 2,
      "couldn't start counts toward a halt like a failure; skipped doesn't")
check(HaltPolicy.transition(priorFailures: 2, status: .couldntStart) == .halted, "Nth couldn't-start halts")
check(OperationRecord.Status(rawValue: "couldnt_start") == .couldntStart, "couldn't start is stored as couldnt_start")

// MARK: preflight (DECISIONS 23)
let hookedRepo = Repo(id: "r1", name: "Pool", uri: "/Volumes/P/restic", setupCommand: "mount-it", setupTimeout: 45, teardownCommand: "unmount-it")
check((try? JSONDecoder().decode(Repo.self, from: try! JSONEncoder().encode(hookedRepo))) == hookedRepo,
      "repository with hooks survives save and load")
var refCfg = Config()
refCfg.plans = [Plan(id: "a", repo: hookedRepo, paths: ["/x"]), Plan(id: "b", repo: hookedRepo, paths: ["/y"])]
let refJSON = try! JSONEncoder().encode(refCfg)
let refBack = try? JSONDecoder().decode(Config.self, from: refJSON)
check(refBack?.repositories.count == 1 && refBack?.plans.allSatisfy { $0.repositoryID == "r1" && $0.repo == hookedRepo } == true,
      "plans reference one shared repository and are linked to it on load")
check(!String(decoding: refJSON, as: UTF8.self).contains("mount-it\",\"paths"), "plans don't embed the repository")
// A config from before repositories were objects (7f852cf): two plans share a location, one carries hooks.
let legacyJSON = #"""
{"plans":[{"id":"zfs-a","repo":{"uri":"/Volumes/tank/restic","password":{"file":{"_0":"/pw"}}},"paths":["/a"],
           "setupCommand":"anylinuxfs mount tank","setupTimeout":200,"teardownCommand":"anylinuxfs unmount"},
          {"id":"zfs-b","repo":{"uri":"/Volumes/tank/restic/","password":{"file":{"_0":"/pw"}}},"paths":["/b"]},
          {"id":"cloud","repo":{"uri":"b2:bucket:x"},"paths":["/c"],"enabled":false}],
 "resticPath":"/opt/homebrew/bin/restic"}
"""#
let legacy = try? JSONDecoder().decode(Config.self, from: Data(legacyJSON.utf8))
check(legacy?.plans.map(\.id) == ["zfs-a", "zfs-b", "cloud"] && legacy?.resticPath == "/opt/homebrew/bin/restic", "old config keeps every plan")
check(legacy?.repositories.count == 2, "old config: one repository per location (\(legacy?.repositories.map(\.uri) ?? []))")
let tank = legacy?.plans.first { $0.id == "zfs-b" }?.repo
check(tank?.setupCommand == "anylinuxfs mount tank" && tank?.setupTimeout == 200 && tank?.teardownCommand == "anylinuxfs unmount",
      "old config: hooks move to the shared repository, so both plans get them")
check(legacy?.plans.first { $0.id == "cloud" }?.legacyPaused == true && legacy?.plans.first { $0.id == "zfs-a" }?.paths == ["/a"],
      "old config: plan settings kept")
// Old restore-only plans become just their repository.
let roJSON = #"""
{"plans":[{"id":"archive","repo":{"uri":"b2:old:archive","password":{"keychain":{"service":"b2pw","account":"alex"}}},"enabled":false,"restoreOnly":true},
          {"id":"live","repo":{"uri":"/Volumes/x/r"},"paths":["/a"]}]}
"""#
let ro = try? JSONDecoder().decode(Config.self, from: Data(roJSON.utf8))
check(ro?.plans.map(\.id) == ["live"] && ro?.repositories.contains { $0.uri == "b2:old:archive" && $0.password == .keychain(service: "b2pw", account: "alex") } == true,
      "a restore-only plan becomes its repository, losslessly, and the plan goes")
// Delete rules: blocked while in use; cascade; only macrest's own typed values; history stays.
var del = Config()
let typedRepo = Repo(id: "t", uri: "/t", password: .stored, env: ["B2_ACCOUNT_KEY": .stored, "B2_ACCOUNT_ID": .keychain(service: "picked", account: "z")])
del.plans = [Plan(id: "p1", repo: typedRepo, paths: ["/x"]), Plan(id: "p2", repo: typedRepo, paths: ["/y"])]
check((try? del.deleteRepository("t", cascade: false)) == nil && del.repositories.count == 1 && del.plans.count == 2,
      "deleting a repository is refused while backups use it")
let cascaded = try? del.deleteRepository("t", cascade: true)
check(cascaded?.plans == ["p1", "p2"] && del.plans.isEmpty && del.repositories.isEmpty, "cascade deletes its backups too")
check(cascaded?.slots == [typedRepo.key + "/env/B2_ACCOUNT_KEY", typedRepo.key + "/password"],
      "only macrest's own typed values are deleted, never a picked Keychain item (\(cascaded?.slots ?? []))")
var shareSlots = Config()
shareSlots.upsert(typedRepo); var twin = typedRepo; twin.id = "t2"; shareSlots.upsert(twin)
check((try? shareSlots.deleteRepository("t", cascade: false))?.slots.isEmpty == true, "a slot another repository at the same location uses is kept")
var keepPlan = Config(); keepPlan.plans = [Plan(id: "gone", repo: typedRepo, paths: ["/x"])]
keepPlan.deletePlan("gone")
check(keepPlan.plans.isEmpty && keepPlan.repositories.count == 1, "deleting a backup keeps its repository")

check(Preflight.sourceProblem(["/nonexistent-macrest-source"])?.contains("does not exist") == true, "missing source reported")
check(Preflight.sourceProblem(["/tmp"]) == nil, "readable source passes")
/// Whether a process whose command line contains `pattern` is still running.
func survivors(_ pattern: String) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-f", pattern]
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    try? p.run(); p.waitUntilExit()
    return p.terminationStatus == 0
}
// MARK: host identity
let seeded = HostIdentity.make(seed: "alexs-mbp", machineHostname: "alexs-mbp.lan.example")
check(seeded.name == "alexs-mbp" && seeded.knownHosts == ["alexs-mbp.lan.example"], "identity seeds from LocalHostName, remembers machine hostname")
check(HostIdentity.make(seed: "box.local", machineHostname: "box").knownHosts.isEmpty, "domain lopped off the seed; no duplicate known host")
check(HostIdentity.make(seed: nil, machineHostname: "h").name.hasPrefix("mac-"), "random name when LocalHostName is unset")
let idA = HostIdentity.current(), idB = HostIdentity.current()
check(idA == idB && !idA.name.isEmpty, "identity is created once and then stable")
let renamed = try? HostIdentity.rename(to: "renamed-box")
check(renamed?.name == "renamed-box" && renamed?.knownHosts.first == idA.name, "rename keeps the old name as a known host")
check(HostIdentity.current().name == "renamed-box", "rename persists")
check((try? HostIdentity.rename(to: "bad name")) == nil, "invalid rename rejected")
let fa = Restic.forgetArgs(plan: Plan(id: "p"), hosts: ["a", "b"]).joined(separator: " ")
check(fa.contains("--host a --host b") && fa.contains("--group-by  --tag plan-id:p --tag plan:p"), "forget scoped to install hosts and the plan's tags, as one group")

// MARK: end-to-end runner against a fake restic
@MainActor
func endToEnd() async {
    let fake = home + "/restic"
    let script = """
    #!/bin/bash
    case "$1" in
      forget)
        case "$*" in *--dry-run*) cat "$MACREST_HOME/forget.json" 2>/dev/null || echo "[]" ;; *) echo "$@" >> "$MACREST_HOME/forgot.txt" ;; esac
        exit 0 ;;
      version) echo "restic 0.99.1 compiled with go1.99 on darwin/arm64"; exit 0 ;;
      backup)
        case "$*" in *plan:leaky*) echo "$(cat "$RESTIC_PASSWORD_FILE") $AWS_SECRET_ACCESS_KEY rest:https://alex:userinfo-SECRET-7731@nas/" >&2; exit 3 ;; esac # betterleaks:allow
        case "$*" in *plan:share*) echo "backup" >> "$MACREST_HOME/share-marks.txt" ;; esac
        case "$*" in *plan:shareslow*) sleep 1 ;; esac
        case "$*" in *plan:stoptree*) sleep 32.5 & sleep 32.6 ;; esac
        env > "$MACREST_HOME/restic-env.txt"
        echo "$@" > "$MACREST_HOME/restic-args.txt"
        case " $* " in *" --dry-run "*)
            echo '{"message_type":"summary","files_new":2,"files_changed":1,"files_unmodified":4,"total_bytes_processed":100}'
            exit 0 ;;
        esac
        echo '{"message_type":"status","percent_done":0.5,"total_files":2,"files_done":1,"total_bytes":100,"bytes_done":50}'
        echo '{"message_type":"summary","files_new":2,"files_changed":0,"data_added":100,"snapshot_id":"deadbeef"}'
        if [[ -f "$MACREST_HOME/incomplete" ]]; then exit 3; fi
        exit 0 ;;
      snapshots)
        echo '[{"time":"2026-12-18T10:00:00Z","tree":"t","paths":["/a"],"hostname":"'"$MACREST_TEST_HOST"'","tags":["plan:e2e","laptop"],"id":"s1","short_id":"s1"},{"time":"2026-12-19T10:00:00Z","tree":"t","paths":["/a"],"hostname":"'"$MACREST_TEST_HOST"'","tags":["plan:e2e","laptop"],"id":"s2","short_id":"s2"},{"time":"2026-12-19T11:00:00Z","tree":"t","paths":["/a"],"hostname":"elsewhere","tags":["plan:e2e"],"id":"s3","short_id":"s3"},{"time":"2026-12-17T09:00:00Z","tree":"t","paths":["'"$MACREST_HOME"'"],"hostname":"'"${MACREST_TEST_PARENT_HOST:-nobody}"'","tags":["laptop-old"],"id":"s4","short_id":"s4"}]'
        exit 0 ;;
      *) exit 0 ;;
    esac
    """
    try? script.write(toFile: fake, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake)

    var cfg = Config()
    cfg.resticPath = fake
    let dest = Repo(uri: home + "/repo", password: .command("echo hunter2"), env: ["B2_ACCOUNT_ID": .command("echo kid")])
    cfg.plans = [Plan(id: "e2e", repo: dest, paths: [home], extraTags: ["laptop"]), Plan(id: "orphan", paths: [home])]
    ConfigStore.save(cfg)

    setenv("MACREST_TEST_HOST", HostIdentity.current().name, 1)
    let eventsBeforePreview = History.events(after: 0).count
    let requestsBeforePreview = History.intentCount(planID: "e2e")
    var preview = ""
    let previewCode = await BackupRunner.preview("e2e", job: ResticJob()) { preview = $0 }
    check(previewCode == 0 && preview.contains("2 new · 1 changed · 4 unchanged"),
          "preview accepts a dry-run summary without a snapshot ID")
    check(History.events(after: 0).count == eventsBeforePreview && History.intentCount(planID: "e2e") == requestsBeforePreview &&
          !FileManager.default.fileExists(atPath: home + "/forgot.txt"), "preview leaves history, requests and retention alone")
    var sawStart = false, sawProgress = false
    let rec = await BackupRunner(planID: "e2e").run(onStart: { _ in sawStart = true }, onProgress: { _ in sawProgress = true })
    check(rec?.status == .success, "runner succeeds with fake restic (got \(String(describing: rec?.status)): \(rec?.message ?? ""))")
    check(sawStart, "onStart fired")
    check(rec?.message.contains("added") == true, "summary recorded")
    check(History.load().first { $0.id == rec?.id }?.status == .success, "finish record in history")
    let foreign = await RepositoryTest.run(dest, stored: nil, config: cfg) { _ in }
    check(foreign == .existing(total: 4, hosts: 3, listError: nil),
          "repository test counts every snapshot, including other hosts' (\(foreign))")
    var afterDelete = cfg; afterDelete.deletePlan("e2e"); ConfigStore.save(afterDelete)
    check(History.load().contains { $0.planID == "e2e" }, "a deleted backup's history stays in the log")
    ConfigStore.save(cfg)
    let obs = History.latestObservations()["e2e"]
    History.listingFailed(dest, plans: cfg.plans)
    let failedCheck = History.latestObservations()["e2e"]
    check(failedCheck?.failedAt != nil && failedCheck?.newest == obs?.newest, "an unavailable listing preserves the last successful evidence")
    History.observeListing([], repo: dest, plans: cfg.plans, hosts: [])
    let emptyCheck = History.latestObservations()["e2e"]
    check(emptyCheck?.failedAt == nil && emptyCheck?.count == 0 && emptyCheck?.newest == nil,
          "a successful empty listing clears old evidence and the error")
    check(obs?.count == 2 && obs?.newest == ResticDate.parse("2026-12-19T10:00:00Z"),
          "a backup records what the repository shows for the plan: this install's matching snapshots (\(String(describing: obs)))")
    check(rec.map { History.log(for: $0.id)?.contains("macrest backup") == true } == true, "run log recorded for the backup")
    let seen = (try? String(contentsOfFile: home + "/restic-env.txt", encoding: .utf8)) ?? ""
    check(seen.contains("RESTIC_PASSWORD=hunter2") && !seen.contains("RESTIC_PASSWORD_COMMAND"), "runner resolves the password itself and hands restic the value in its environment")
    check(seen.contains("B2_ACCOUNT_ID=kid"), "runner resolves env sources for restic")
    let argv = (try? String(contentsOfFile: home + "/restic-args.txt", encoding: .utf8)) ?? ""
    check(argv.contains("plan:e2e") && argv.contains("laptop"), "extra tags are passed to restic backup")
    check(argv.contains("--host \(HostIdentity.current().name)"), "backup pins --host to the install identity")
    check(argv.contains("--exclude-caches") && !argv.contains("--one-file-system"), "exclude-caches on, one-file-system off by default")
    check(!argv.contains("--parent"), "no snapshot from this install with these paths: no --parent, restic decides")
    // A snapshot of the same paths from a name this install answers to (an earlier script, a rename): used as parent.
    var parentCfg = cfg
    parentCfg.plans = [Plan(id: "parented", repo: dest, paths: [home])]
    ConfigStore.save(parentCfg)
    let knownName = HostIdentity.current().all.last ?? HostIdentity.current().name
    setenv("MACREST_TEST_PARENT_HOST", knownName, 1)
    _ = await BackupRunner(planID: "parented").run()
    let parentArgs = (try? String(contentsOfFile: home + "/restic-args.txt", encoding: .utf8)) ?? ""
    var presetCfg = ConfigStore.load()
    if let i = presetCfg.plans.firstIndex(where: { $0.id == "e2e" }) {
        presetCfg.plans[i].excludePreset = ExcludePreset.macOSHome
        ConfigStore.save(presetCfg)
        _ = await BackupRunner(planID: "e2e").run()
        let presetArgs = (try? String(contentsOfFile: home + "/restic-args.txt", encoding: .utf8)) ?? ""
        check(presetArgs.contains("--exclude-file \(homePreset?.url.path ?? "?")"), "restic receives the preset's file (\(presetArgs.prefix(300)))")
        presetCfg.plans[i].excludePreset = nil
        ConfigStore.save(presetCfg)
    }
    check(parentArgs.contains(" -v ") && parentArgs.contains("--parent s4"), "backup runs verbose, with the parent picked from a known host (\(parentArgs))")
    unsetenv("MACREST_TEST_PARENT_HOST")
    ConfigStore.save(cfg)

    // One run reads each secret once, however many times it calls restic (cat config, backup, forget).
    let counter = home + "/secret-reads.txt"
    var once = cfg
    once.plans = [Plan(id: "once", repo: Repo(id: "once-repo", uri: home + "/repo", password: .command("echo pw >> \(counter); echo hunter2"),
                                         env: ["B2_ACCOUNT_KEY": .command("echo env >> \(counter); echo k")]),
                       paths: [home])]
    ConfigStore.save(once)
    let onceRun = await BackupRunner(planID: "once").run()
    let reads = ((try? String(contentsOfFile: counter, encoding: .utf8)) ?? "").split(separator: "\n").sorted()
    check(onceRun?.status == .success && reads == ["env", "pw"], "each secret is read exactly once per run (\(reads), \(onceRun?.message ?? ""))")
    try? FileManager.default.removeItem(atPath: counter)
    var pfLines: [String] = []
    _ = await BackupRunner.preflight(planID: "once") { pfLines.append($0) }
    let pfReads = ((try? String(contentsOfFile: counter, encoding: .utf8)) ?? "").split(separator: "\n").sorted()
    check(pfReads == ["env", "pw"], "preflight subcommand reads each secret once (\(pfReads))")
    // The app's path: macrest-run resolves the secrets; the request carries the repo, never a resolved value.
    let req = try! ResticBroker.request(repo: once.plans[0].repo, stored: StoredSecrets(password: nil, env: [:]),
                                        base: ["PATH": "/usr/bin:/bin", "RESTIC_PASSWORD": "leak"])
    check(req["RESTIC_PASSWORD"] == nil && req["MACREST_REPO_JSON"] != nil, "broker request carries the repo, no password")
    let prepared = try? ResticBroker.prepare(args: ["snapshots", "--json"], environment: req)
    check(prepared?.binary == fake && prepared?.argv == [fake, "snapshots", "--json"], "broker execs the requested restic with the app's args")
    check(prepared?.env["RESTIC_PASSWORD"] == "hunter2" && prepared?.env["B2_ACCOUNT_KEY"] == "k"
          && prepared?.env.keys.contains { $0.hasPrefix("MACREST_REPO") || $0 == "MACREST_STORED_JSON" } == false,
          "broker resolves secrets in the runner and drops the request keys")
    let typed = try! ResticBroker.request(repo: Repo(uri: "/r", password: .stored), stored: StoredSecrets(password: "typed"), base: [:]) // betterleaks:allow
    check((try? ResticBroker.prepare(args: [], environment: typed))?.env["RESTIC_PASSWORD"] == "typed", "values typed in the editor reach restic via the broker")
    check((try? ResticBroker.prepare(args: ["-o", "sftp.command=x"], environment: req)) == nil
          && (try? ResticBroker.prepare(args: ["--password-command=cat"], environment: req)) == nil,
          "broker refuses option, repository and password arguments")
    let unsavedSlot = try! ResticBroker.request(repo: Repo(uri: home + "/elsewhere", password: .stored), stored: nil, base: [:])
    check((try? ResticBroker.prepare(args: ["cat", "config"], environment: unsavedSlot)) == nil,
          "broker never reads a stored slot for a repository that isn't saved")
    ConfigStore.save(cfg)

    // Removing snapshots can't be undone (DECISIONS 38): out-of-the-ordinary removals are previewed and held.
    func wouldRemove(_ n: Int, of total: Int) {
        func snaps(_ r: Range<Int>) -> String {
            r.map { #"{"time":"2026-11-\#(String(format: "%02d", $0 % 28 + 1))T10:00:00Z","tree":"t","paths":["/a"],"hostname":"mbp","tags":["plan:x"],"id":"snap\#($0)","short_id":"snap\#($0)"}"# }.joined(separator: ",")
        }
        try? "[{\"tags\":null,\"keep\":[\(snaps(n..<total))],\"remove\":[\(snaps(0..<n))]}]".write(toFile: home + "/forget.json", atomically: true, encoding: .utf8)
    }
    func forgotten() -> [String] { ((try? String(contentsOfFile: home + "/forgot.txt", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    try? FileManager.default.removeItem(atPath: home + "/forgot.txt")
    var guarded = cfg
    let gid = StableID.new(), nid = StableID.new()
    var converted = Plan(id: gid, name: "Converted", repo: dest, paths: [home]); converted.legacyNames = ["was-a-name"]
    guarded.plans = [converted, Plan(id: nid, name: "New", repo: dest, paths: [home])]
    ConfigStore.save(guarded)
    // Inject failures at the actual SQLite boundary in the disposable fixture.
    func rejectEvent(_ type: String) {
        check(sqlite("CREATE TRIGGER refuse_event BEFORE INSERT ON events WHEN NEW.type = '\(type)' BEGIN SELECT RAISE(ABORT, 'fixture'); END") == SQLITE_OK,
              "install failure at \(type)")
    }
    func resumeWrites() { check(sqlite("DROP TRIGGER refuse_event") == SQLITE_OK, "restore history writes") }
    rejectEvent("attempt_started")
    let refused = await BackupRunner(planID: nid).run()
    resumeWrites()
    check(refused?.status == .couldntStart && History.events(type: "snapshot_saved", planID: nid).isEmpty,
          "a failed start commit prevents the copy")
    wouldRemove(1, of: 28)
    rejectEvent("cleanup")
    FileManager.default.createFile(atPath: home + "/incomplete", contents: nil)
    let suspended = await BackupRunner(planID: nid).run()
    try? FileManager.default.removeItem(atPath: home + "/incomplete")
    resumeWrites()
    check(suspended?.status == .success && suspended?.warnings?.isEmpty == false &&
          History.events(type: "snapshot_saved", planID: nid).isEmpty && forgotten().isEmpty,
          "failed partial suspension rolls back the snapshot event and skips deletion")
    let stopping = BackupRunner(planID: nid)
    let stopped = await stopping.run(onProgress: { progress in
        if progress.phase == .retention { stopping.requestStop() }
    })
    check(stopped?.status == .success && stopped?.parts.warnings.isEmpty == false && forgotten().isEmpty &&
          History.events(type: "snapshot_saved", planID: nid).count == 1,
          "stopping retention preserves the snapshot and never deletes anything")
    check(History.events(type: "attempt_finished", planID: nid).last?.payload.contains("cleanupCancelled") == true &&
          History.load().first { $0.id == stopped?.id }?.parts.warnings == stopped?.parts.warnings,
          "cleanup cancellation survives localized history replay")
    var isolated = guarded
    isolated.plans = [Plan(id: "lostFinish", repo: dest, paths: [home])]
    ConfigStore.save(isolated)
    wouldRemove(0, of: 28)
    rejectEvent("attempt_finished")
    let lostFinish = await BackupRunner(planID: "lostFinish").run()
    resumeWrites()
    ConfigStore.save(guarded)
    check(lostFinish?.status == .success && lostFinish?.parts.warnings.isEmpty == false &&
          History.events(type: "snapshot_saved", planID: "lostFinish").count == 1,
          "a lost finish reports a warning and preserves the committed snapshot")
    wouldRemove(1, of: 28)
    let g1 = await BackupRunner(planID: gid).run()
    History.observe(SnapshotObservation(planID: gid, repoKey: dest.ident, at: Date(), count: 28, newest: Date()))
    let hold1 = RetentionGuard.held(planID: gid)
    check(g1?.status == .success && forgotten().isEmpty && hold1?.reason == .regrouped && hold1?.remove.map(\.id) == ["snap0"] && hold1?.total == 28,
          "first removal after the id conversion: held, however small, with the backup a success")
    check(Status.health(ConfigStore.load().plans[0], StatusStore.load()).tone == .headsUp
          && Status.health(ConfigStore.load().plans[0], StatusStore.load()).text.contains("Retention changed: 1 snapshot would be removed — review")
          && HaltPolicy.consecutiveFailures(planID: gid, in: History.load()) == 0 && CleanupState.pending(History.cleanupEvents()).allSatisfy { $0.planID != gid },
          "held: a heads-up, no failure, nothing to retry")
    _ = await BackupRunner(planID: gid).run()
    check(History.events(type: "retention_preview", planID: gid).count == 1 && forgotten().isEmpty, "the same removal isn't recorded or asked about twice")
    // confirm: exactly the listed snapshots go, through cleanup
    History.recordRetentionDecision(hold1!, .confirm)
    let queued = History.queueConfirmed([History.events(type: "retention_decision", planID: gid).last!], config: ConfigStore.load())
    check(queued == [dest.ref], "confirming queues cleanup")
    wouldRemove(2, of: 29)
    _ = await BackupRunner.cleanup(repositoryRef: dest.ref, now: true) { _ in }
    let changed = RetentionGuard.held(planID: gid)
    History.observe(SnapshotObservation(planID: gid, repoKey: dest.ident, at: Date(), count: 29, newest: Date()))
    check(forgotten().isEmpty && changed?.reason == .changed, "even one extra snapshot needs fresh confirmation")
    if let changed { History.recordRetentionDecision(changed, .confirm) }
    _ = History.queueConfirmed([History.events(type: "retention_decision", planID: gid).last!], config: ConfigStore.load())
    _ = await BackupRunner.cleanup(repositoryRef: dest.ref, now: true) { _ in }
    check(forgotten() == ["forget --retry-lock 10m --prune -- snap0 snap1"] && RetentionGuard.held(planID: gid) == nil
          && Status.health(ConfigStore.load().plans[0], StatusStore.load()).tone == .ok, "confirmed: removed by id, the heads-up clears (\(forgotten()))")
    // ordinary ageing isn't held; a large removal is, for any plan
    wouldRemove(3, of: 10)
    History.cleanup(CleanupEvent(planID: nid, repoKey: dest.ident, at: Date(), kind: .pending))
    FileManager.default.createFile(atPath: home + "/incomplete", contents: nil)
    let partial = await BackupRunner(planID: nid).run()
    try? FileManager.default.removeItem(atPath: home + "/incomplete")
    _ = await BackupRunner.cleanup(repositoryRef: dest.ref, now: true) { _ in }
    check(partial?.message.contains("retention deferred") == true && forgotten().count == 1,
          "a partial backup suspends retention including already queued retries")
    _ = await BackupRunner(planID: nid).run()
    check(forgotten().count == 2 && RetentionGuard.held(planID: nid) == nil, "3 at once: an ordinary cleanup")
    wouldRemove(9, of: 40)
    _ = await BackupRunner(planID: nid).run()
    let hold2 = RetentionGuard.held(planID: nid)
    check(forgotten().count == 2 && hold2?.reason == .large && hold2?.remove.count == 9, "9 of 40: held")
    // the confirmation covers that list only: another big batch is held again
    History.recordRetentionDecision(hold2!, .confirm)
    _ = History.queueConfirmed([History.events(type: "retention_decision", planID: nid).last!], config: ConfigStore.load())
    wouldRemove(20, of: 40)
    _ = await BackupRunner.cleanup(repositoryRef: dest.ref, now: true) { _ in }
    check(forgotten().count == 2 && RetentionGuard.held(planID: nid)?.remove.count == 20, "a confirmation doesn't cover snapshots that weren't on the list")
    // keep all: retention pauses, and no forget runs at all
    var kept = ConfigStore.load()
    Commands(runner: "/nonexistent", home: nil).decideRetention(hold2!, .keep, in: &kept)
    check(!ConfigStore.load().plans[1].retentionPaused && RetentionGuard.held(planID: nid)?.remove.count == 20,
          "a stale Keep answer cannot pause retention or dismiss a newer review")
    Commands(runner: "/nonexistent", home: nil).decideRetention(RetentionGuard.held(planID: nid)!, .keep, in: &kept)
    let previews = History.events(type: "retention_preview").count
    _ = await BackupRunner(planID: nid).run()
    check(ConfigStore.load().plans[1].retentionPaused && forgotten().count == 2 && History.events(type: "retention_preview").count == previews
          && RetentionGuard.held(planID: nid) == nil && ConfigStore.load().plans[1].retentionSummary.hasPrefix("Paused"), "keep all: retention is paused, nothing is removed")
    // unreadable preview: nothing is removed
    try? "restic: something else".write(toFile: home + "/forget.json", atomically: true, encoding: .utf8)
    let g3 = await BackupRunner(planID: gid).run()
    check(forgotten().count == 2 && g3?.message.contains("nothing was removed") == true, "a dry run macrest can't read removes nothing")
    check(!RetentionGuard.isLarge(3, of: 5) && RetentionGuard.isLarge(4, of: 5) && !RetentionGuard.isLarge(20, of: 100) && RetentionGuard.isLarge(21, of: 100),
          "held above 3, or a fifth of the snapshots")
    check(RetentionGuard.isLarge(3, of: 3) && RetentionGuard.isLarge(1, of: 1) && !RetentionGuard.isLarge(0, of: 0), "removing every snapshot is held")
    do {
        func ev(_ type: String, _ payload: String, plan: String? = nil) -> History.Event {
            History.Event(at: Date(), planID: plan, repoKey: "", type: type, payload: payload)
        }
        let kept = History.Event.fromApp([ev("attempt_finished", #"{"kind":"backup","status":"ok"}"#),
                                          ev("attempt_finished", #"{"status":"ok"}"#),
                                          ev("attempt_finished", #"{"kind":"restore","status":"ok"}"#),
                                          ev("retention_applied", "{}"),
                                          ev("retention_decision", #"{"preview":999999,"decision":"confirm"}"#, plan: "nope")], held: [:])
        check(kept.count == 1 && kept[0].payload.contains("restore"), "record refuses backup attempts, unknown types and answers to no preview")
    }
    check((try? Restic.parseForget("null"))?.total == 0 && (try? Restic.parseForget("")) == nil, "no matching snapshots is fine; no answer isn't")
    try? FileManager.default.removeItem(atPath: home + "/forget.json")
    History.cleanup(CleanupEvent(planID: gid, repoKey: dest.ident, at: Date(), kind: .done))
    ConfigStore.save(cfg)

    // A legacy destination must be explicitly reviewed.
    let marks = home + "/hook-marks.txt"
    var hooks = cfg
    var hookedDest = dest; hookedDest.id = "hooked-repo"
    hookedDest.setupCommand = "echo setup:$MACREST_PLAN >> \(marks)"; hookedDest.teardownCommand = "echo teardown >> \(marks)"
    hooks.plans = [Plan(id: "hooked", repo: hookedDest, paths: [home]), Plan(id: "also-hooked", repo: hookedDest, paths: [home])]
    ConfigStore.save(hooks)
    try? FileManager.default.removeItem(atPath: home + "/restic-args.txt")
    let blocked = await BackupRunner(planID: "hooked").run()
    check(blocked?.status == .couldntStart && blocked?.message == Repo.reviewMessage, "legacy scripts block backup")
    check(!FileManager.default.fileExists(atPath: marks) && !FileManager.default.fileExists(atPath: home + "/restic-args.txt"),
          "legacy scripts and backup never run before review")
    let blockedTest = await BackupRunner.preflight(planID: "hooked") { _ in }
    check(blockedTest != 0 && !FileManager.default.fileExists(atPath: marks), "test cannot run legacy hooks")
    hookedDest.removeLegacyHooks()
    try? Commands(runner: fake, home: home).saveRepository(hookedDest, stored: StoredSecrets(), in: &hooks)
    let reviewed = ConfigStore.load().plans
    check(reviewed.count == 2 && reviewed.allSatisfy { !$0.repo.hasHooks }, "review clears legacy scripts for both linked backups")
    // Simulate a restic error containing credentials.
    let fileSecret = "pwfile-SECRET-8841", cmdSecret = "cmdsrc-SECRET-5512", urlSecret = "userinfo-SECRET-7731"
    try? fileSecret.write(toFile: home + "/scrub-pw", atomically: true, encoding: .utf8)
    var leaky = dest; leaky.id = "leaky-repo"
    leaky.password = .file(home + "/scrub-pw")
    leaky.env = ["AWS_SECRET_ACCESS_KEY": .command("echo \(cmdSecret)")]
    var leakCfg = hooks
    leakCfg.plans = [Plan(id: "leaky", repo: leaky, paths: [home])]
    ConfigStore.save(leakCfg)
    let leakRun = await BackupRunner(planID: "leaky").run()
    func leaks(_ text: String) -> [String] { [fileSecret, cmdSecret, urlSecret].filter { text.contains($0) } }
    let dbText = ["", "-wal"].compactMap { try? Data(contentsOf: URL(fileURLWithPath: AppPaths.history.path + $0)) }
        .map { String(decoding: $0, as: UTF8.self) }.joined()
    let runText = ((try? FileManager.default.contentsOfDirectory(atPath: AppPaths.runDir.path)) ?? [])
        .compactMap { try? String(contentsOfFile: AppPaths.runDir.appendingPathComponent($0).path, encoding: .utf8) }.joined()
    let cliText = History.events(after: 0).map(History.cliLine).joined(separator: "\n")
    let leakLog = leakRun.flatMap { History.log(for: $0.id) } ?? ""
    check(leakRun?.status == .failed && leakLog.contains("«redacted:RESTIC_PASSWORD»")
          && leakLog.contains("«redacted:AWS_SECRET_ACCESS_KEY»") && leakLog.contains("https://«redacted»@nas"),
          "restic printing secrets: the log keeps the line, with each secret redacted (\(leakLog.suffix(300)))")
    check(leakRun?.restic == "0.99.1 (\(home)/restic)" && History.load().first { $0.id == leakRun?.id }?.restic == leakRun?.restic
          && (History.log(for: leakRun!.id) ?? "").contains("restic:  "), "each run records which restic ran it (\(leakRun?.restic ?? "nil"))")
    check(leaks(leakRun?.message ?? "").isEmpty, "the record a run returns (toast, notification) is scrubbed too (\(leakRun?.message ?? ""))")
    check(leaks(dbText).isEmpty && leaks(runText).isEmpty && leaks(cliText).isEmpty,
          "no secret bytes in history.sqlite, run/ files or CLI output (\(leaks(dbText)) \(leaks(runText)) \(leaks(cliText)))")
    // Stop during the backup: restic and whatever it started (ssh, rclone) are all gone.
    var tree = hooks
    tree.plans = [Plan(id: "stoptree", repo: dest, paths: [home])]
    ConfigStore.save(tree)
    let treeRunner = BackupRunner(planID: "stoptree")
    let cadence = Task { @MainActor in
        for _ in 0..<100 {
            if survivors("sleep 32.6") { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let url = AppPaths.status("stoptree")
        let first = try? Data(contentsOf: url)
        try? await Task.sleep(for: .seconds(1.5))
        let unchanged = first != nil && first == (try? Data(contentsOf: url))
        treeRunner.requestStop()
        return unchanged
    }
    let treeRun = await treeRunner.run()
    let unchanged = await cadence.value
    check(unchanged, "quiet runs leave live status unchanged")
    try? await Task.sleep(nanoseconds: 1_000_000_000)
    check(treeRun?.status == .cancelled && !survivors("sleep 32.5") && !survivors("sleep 32.6"),
          "Stop during a backup leaves no restic process or child running (\(String(describing: treeRun?.status)))")
    ConfigStore.save(hooks)

    var pfOut: [String] = []
    let pfOK = await BackupRunner.preflight(planID: "hooked") { pfOut.append($0) }
    check(pfOK == 0 && pfOut.last == "Ready", "preflight passes after destination review")
    // The editor's test: preflight on an edited (unsaved) plan, linked to its saved repository.
    var editedPlan = hooks.plans[0]; editedPlan.id = ""; editedPlan.repo = Repo()
    pfOut = []
    let pfEdited = await BackupRunner.preflight(planID: "", edited: editedPlan) { pfOut.append($0) }
    check(pfEdited == 0 && pfOut.last == RunnerEvent.ready.line, "preflight runs on an unsaved plan from the editor (\(pfOut))")

    let shareMarks = home + "/share-marks.txt"
    var shared = dest; shared.id = "shared-repo"
    var share = cfg
    share.plans = [Plan(id: "shareslow", repo: shared, paths: [home]), Plan(id: "sharefast", repo: shared, paths: [home])]
    ConfigStore.save(share)
    async let slowRun = BackupRunner(planID: "shareslow").run()
    try? await Task.sleep(nanoseconds: 300_000_000)
    let fastRun = await BackupRunner(planID: "sharefast").run()
    let slowDone = await slowRun
    let shareLog = ((try? String(contentsOfFile: shareMarks, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    check(slowDone?.status == .success && fastRun?.status == .success && shareLog == ["backup", "backup"],
          "both shared backups complete")
    ConfigStore.save(cfg)

    // The cleanup agent: nothing pending → exits without reading a secret; pending → forget, then done.
    let ccounter = home + "/cleanup-secret-reads.txt"
    var cleanCfg = cfg
    let cleanRepo = Repo(id: "clean-repo", uri: home + "/repo", password: .command("echo read >> \(ccounter); echo hunter2"))
    cleanCfg.plans = [Plan(id: "cleanme", repo: cleanRepo, paths: [home])]
    ConfigStore.save(cleanCfg)
    var cl: [String] = []
    History.cleanup(CleanupEvent(planID: "cleanme", repoKey: "previous-repository", at: .distantPast, kind: .pending))
    let noop = await BackupRunner.cleanup(repositoryRef: "clean-repo") { cl.append($0) }
    check(noop == 0 && cl == ["Nothing to clean up"] && !FileManager.default.fileExists(atPath: ccounter),
          "cleanup tick with nothing pending: no secrets read, no restic (\(cl))")
    History.cleanup(CleanupEvent(planID: "cleanme", repoKey: cleanRepo.key, at: Date(), kind: .pending, reason: "locked"))
    cl = []
    _ = await BackupRunner.cleanup(repositoryRef: "clean-repo") { cl.append($0) }
    check(cl == ["Cleanup not due yet"] && !FileManager.default.fileExists(atPath: ccounter), "pending but not due: still nothing read")
    cl = []
    var sawCleanup = false
    let forced = await BackupRunner.cleanup(repositoryRef: "clean-repo", now: true) {
        sawCleanup = StatusStore.activeCleanups().contains(cleanRepo.key)
        cl.append($0)
    }
    check(sawCleanup && !StatusStore.activeCleanups().contains(cleanRepo.key), "cleanup is live until the writer releases the destination")
    check(forced == 0 && cl.contains("cleanme: cleaned up") && CleanupState.pending(History.cleanupEvents(repoKey: cleanRepo.key)).isEmpty,
          "Clean Up Now ignores the backoff and clears the pending cleanup (\(cl))")
    var broken = cleanRepo
    broken.env["TEST_TOKEN"] = .file(home + "/missing-secret")
    var failing = ConfigStore.load()
    failing.upsert(broken)
    ConfigStore.save(failing)
    History.cleanup(CleanupEvent(planID: "cleanme", repoKey: broken.ident, at: Date(), kind: .pending))
    let failedCleanup = await BackupRunner.cleanup(repositoryRef: broken.ref, now: true) { _ in }
    check(failedCleanup == 1 && CleanupState.pending(in: failing).first?.failedAttempts == 1,
          "cleanup counts a failure if credentials cannot be read")
    ConfigStore.save(cleanCfg)
    try? FileManager.default.removeItem(atPath: ccounter)
    var cleanupWriter = try? await RepoWriteLock.acquire(cleanRepo, planName: "cleanup")
    let waitingRun = Task { @MainActor in await BackupRunner(planID: "cleanme").run() }
    for _ in 0..<100 {
        if RunFiles.active().contains(where: { $0.progress?.phase == .waitingCleanup }) { break }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    check(cleanupWriter != nil && RunFiles.active().contains { $0.progress?.phase == .waitingCleanup }
          && !FileManager.default.fileExists(atPath: ccounter), "backup waits before preflight or credential reads")
    cleanupWriter = nil
    let resumed = await waitingRun.value
    check(resumed?.status == .success, "backup continues after cleanup releases its writer")
    // One writer per repository: a second writer waits, and gives up after its timeout.
    var w1 = try? await RepoWriteLock.acquire(cleanRepo, planName: "first")
    var waitedFor = ""
    let w2 = try? await RepoWriteLock.acquire(cleanRepo, planName: "second", timeout: 1.5) { waitedFor = $0 }
    check(w1 != nil && w2 == nil && waitedFor == "first", "a second writer waits for the first, then gives up (\(waitedFor))")
    w1 = nil
    ConfigStore.save(cfg)

    var gone = cfg; gone.plans = [Plan(id: "usb", repo: Repo(uri: "/Volumes/macrest-selfcheck-absent/repo", password: .none), paths: [home])]
    ConfigStore.save(gone)
    let usbRunner = BackupRunner(planID: "usb")
    let unmounted = await usbRunner.run()
    check(unmounted == nil && usbRunner.quietSkip?.contains("Waiting for") == true && !History.load().contains { $0.planID == "usb" },
          "missing volume waits before recording a failure")
    let due = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)
    gone.plans[0].scheduleStart = due.addingTimeInterval(-86400)
    ConfigStore.save(gone)
    var started = [[String]]()
    for day in 0...3 {
        Scheduler.tick(now: due.addingTimeInterval(Double(day * 86400)), runner: "") { _, args in started.append(args) }
    }
    let outstanding = History.intents(planID: "usb")
    let pending = Scheduler.obligation(gone.plans[0], intents: outstanding, history: [])
    check(started.isEmpty && outstanding.count == 1 && pending.dueSince == outstanding.first?.slot, "four disconnected days keep a single original request")
    let online = MountedVolumes(roots: ["/Volumes/macrest-selfcheck-absent": "drive"])
    let reconnect = due.addingTimeInterval(3 * 86400 + 300)
    Scheduler.tick(now: reconnect, runner: "", volumes: online) { _, args in started.append(args) }
    Scheduler.tick(now: reconnect, runner: "", volumes: online) { _, args in started.append(args) }
    check(started.count == 1 && History.intents(planID: "usb").count == 1, "overlapping ticks launch one outstanding backup on reconnect")
    var manualSuccess = OperationRecord(kind: .backup, planID: "usb", repoID: gone.plans[0].repo.ident, title: "manual")
    manualSuccess.start = reconnect
    History.append(manualSuccess)
    manualSuccess.status = .success
    manualSuccess.end = reconnect.addingTimeInterval(30)
    History.append(manualSuccess)
    Scheduler.tick(now: reconnect.addingTimeInterval(1800), runner: "", volumes: online) { _, args in started.append(args) }
    check(started.count == 1 && History.intents(planID: "usb").count == 1, "manual success clears missed days without catch-up")
    gone.plans[0].id = "connect"
    gone.plans[0].schedule = Schedule(kind: .connected)
    ConfigStore.save(gone)
    started = []
    let usb = gone.plans[0]
    let beforePause = History.projection().cursor
    check(History.setPaused(true, for: usb) && History.setPaused(true, for: usb) &&
          History.events(type: "plan_paused", planID: usb.id).count == 1, "pause is idempotent")
    Scheduler.tick(now: reconnect, runner: "", volumes: online) { _, args in started.append(args) }
    check(started.isEmpty && StatusStore.load().state(usb).schedulePaused, "reconnect cannot unpause a backup")
    check(History.setPaused(false, for: usb) && History.setPaused(false, for: usb) &&
          History.events(type: "plan_resumed", planID: usb.id).count == 1, "resume is idempotent")
    let stale = OperationRecord(kind: .backup, planID: usb.id, repoID: usb.repo.ident, title: "stale")
    check(!History.append(stale, scheduleCursor: beforePause) &&
          History.events(type: "attempt_started", planID: usb.id).isEmpty, "pause and resume invalidate an already dispatched worker")
    for offset in [0, 30, 60] {
        Scheduler.tick(now: reconnect.addingTimeInterval(Double(offset)), runner: "", volumes: online) { _, args in started.append(args) }
    }
    check(started.count == 1 && History.intents(planID: "connect").count == 1, "one connection creates one request")
    // Genuine configuration failures still halt, independent of volume availability.
    gone.plans = [Plan(id: "halt-test", repo: dest, paths: [home + "/absent-source"])]
    ConfigStore.save(gone)
    _ = await BackupRunner(planID: "halt-test").run()
    _ = await BackupRunner(planID: "halt-test").run()
    let third = BackupRunner(planID: "halt-test")
    let r3 = await third.run()
    check(r3?.status == .couldntStart && third.transition == .halted && !third.quiet, "third couldn't-start in a row halts the plan, loudly")
    let fourth = BackupRunner(planID: "halt-test")
    let r4 = await fourth.run()
    check(r4 == nil && fourth.quietSkip?.contains("halted") == true, "halted + still unavailable: tick skipped quietly, nothing recorded")
    check(HaltPolicy.consecutiveFailures(planID: "halt-test", in: History.load()) == 3, "quiet skips are not recorded as failures")
    let manualRun = BackupRunner(planID: "halt-test", manual: true)
    let r5 = await manualRun.run()
    check(r5?.status == .couldntStart && manualRun.manual && !manualRun.quiet, "Back Up Now ignores a halt and reports")
    ConfigStore.save(cfg)
    check(!RunLock.isHeld(AppPaths.lock("e2e")), "lock released after run")
    check(RunFiles.active().isEmpty, "live status removed after run")
    _ = sawProgress  // progress arrives via a main-actor hop; not asserted

    let guardLock = RunLock.tryAcquire(AppPaths.lock("e2e"))
    let overlap = await BackupRunner(planID: "e2e").run()
    check(overlap == nil, "overlapping run is refused")
    _ = guardLock

    let bad = await BackupRunner(planID: "orphan").run()
    check(bad?.status == .failed && bad?.message.contains("no repository") == true, "missing repo fails cleanly")
}
await endToEnd()

// MARK: demo fixture
let demoHome = home + "-demo"
DemoSeed.write(to: demoHome, liveRun: false)
let demoRuns = History.load(limit: 1000)
check(demoRuns.count == 127, "demo history seeded (\(demoRuns.count) rows)")
check(Set(demoRuns.map(\.status)) == [.success, .failed, .couldntStart, .cancelled, .skipped],
      "demo covers success, failure, couldn't start, skipped and cancelled")
check(!ConfigStore.load().plans.contains { $0.repo.hasHooks }, "demo uses no scripts")
check(ConfigStore.load().repositories.contains { r in !ConfigStore.load().plans.contains { $0.repositoryID == r.ref } },
      "demo config includes a repository no backup uses")
// The app and `macrest-run status --json` show the same thing for a fixture store (DECISIONS 35): the app's inputs,
// assembled as AppState does, give the overview the CLI prints, and the CLI's JSON reads back to it exactly.
let fixedNow = Date()
let cliInputs = StatusStore.load(now: fixedNow)
let appInputs = StatusInputs(config: ConfigStore.load(), history: History.load(), observations: History.latestObservations(),
                             cleanup: Dictionary(CleanupState.pending(History.cleanupEvents()).map { ($0.planID, $0) }, uniquingKeysWith: { a, _ in a }),
                             live: StatusStore.liveRuns(), hosts: HostIdentity.current().all,
                             grants: Privacy.grants(History.events(type: "privacy")), intents: History.intents(),
                             historyAvailable: History.available, now: fixedNow)
let appView = Status.overview(appInputs, scheduler: .on), cliView = Status.overview(cliInputs, scheduler: .on)
let cliJSON = try! Status.jsonEncoder.encode(cliView)
let readBack = try? Status.jsonDecoder.decode(Status.Overview.self, from: cliJSON)
check(appView == cliView && readBack.map { o in
          // dates go through ISO 8601 (whole seconds): compare everything else, and dates to the second
          o.plans.map(\.id) == appView.plans.map(\.id) && o.plans.map(\.text) == appView.plans.map(\.text)
              && o.plans.map(\.tone) == appView.plans.map(\.tone) && o.repositories == appView.repositories
              && zip(o.plans, appView.plans).allSatisfy { abs(($0.nextRun ?? .distantPast).timeIntervalSince($1.nextRun ?? .distantPast)) < 1 }
      } == true, "the app's model and status --json agree for the demo store")
check(appView.plans.count == ConfigStore.load().plans.count && Set(appView.plans.map(\.tone)).isSuperset(of: [.ok, .headsUp, .scheduled]),
      "the demo overview covers every plan, in more than one state")
check(Status.text(appView).contains("demo-") && Status.text(appView).contains("Repositories"), "status as text lists plans and repositories")
let localDemo = demoHome + "/local"
DemoSeed.write(to: localDemo, liveRun: false, localOnly: true)
let sample = ConfigStore.load()
check(sample.plans.count == 7 && sample.plans.allSatisfy { plan in
    plan.excludeFiles.isEmpty && plan.paths.allSatisfy { $0.hasPrefix(localDemo + "/Samples/") || $0 == localDemo + "/Samples" }
}, "interactive demo sources stay in the temporary folder")
check(sample.repositories.count == 9 && sample.repositories.allSatisfy {
    $0.uri.hasPrefix(localDemo + "/repos/") && $0.env.isEmpty && $0.password == .file(localDemo + "/password")
}, "interactive demo uses only local destinations and a temporary password file")
setenv("MACREST_HOME", home, 1)
try? FileManager.default.removeItem(atPath: demoHome)

// The app is a renderer (DECISIONS 35): its sources never touch the database, the run files, processes, the Keychain
// or restic directly; MacrestCore's Status and Commands do.
let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../macrest")
let forbidden = ["import SQLite3", "sqlite3_", "RunFiles", "AppPaths.runDir", "AppPaths.status", "AppPaths.lock",
                 "Process()", "posix_spawn", "SpawnedProcess", "Keychain.", "SecItem", "Restic(", "Restic.locate",
                 "ResticEnv", ".resolving(", "launchctl"]
let appSources = ((try? FileManager.default.contentsOfDirectory(atPath: appDir.path)) ?? []).filter { $0.hasSuffix(".swift") }
let offences = appSources.flatMap { f -> [String] in
    let text = (try? String(contentsOf: appDir.appendingPathComponent(f), encoding: .utf8)) ?? ""
    return forbidden.filter { text.contains($0) }.map { "\(f): \($0)" }
}
check(!appSources.isEmpty && offences.isEmpty, "the app target only renders and calls Commands (\(offences))")

print(failures == 0 ? "OK — \(total) checks passed" : "\(failures) of \(total) checks FAILED")
try? FileManager.default.removeItem(atPath: home)
exit(failures == 0 ? 0 : 1)
