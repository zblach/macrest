import Foundation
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
check((try? JSONDecoder().decode(Schedule.self, from: Data(#"{"kind":"weekly","hour":9,"minute":0,"weekdays":[1],"day":1,"intervalHours":4}"#.utf8)))?.kind == .daily, "legacy weekly decodes as daily")
check((0..<200).allSatisfy { _ in let m = Schedule.jitteredMinute(); return m <= 8 || m >= 52 }, "hourly jitter stays within ±8 minutes of the hour")
check(Schedule(kind: .daily, weekdays: [1, 3, 5]).expectedWindowHours == 74, "overdue window covers the longest gap between chosen days")
check(!Schedule(kind: .monthly, day: 31).isValid, "day 31 invalid")
check(Schedule().isValid, "default valid")
check(Schedule(kind: .hourly).periodSeconds == 3600 && Schedule(kind: .interval, intervalHours: 6).periodSeconds == 21600 && Schedule(kind: .monthly).periodSeconds == nil, "schedule periods for overrun detection")

// MARK: LaunchAgent
let plan = Plan(id: "docs", repo: Repo(uri: "/r"), paths: ["/tmp"], schedule: Schedule(kind: .daily, hour: 1, minute: 5))
let runner = "/Applications/macrest.app/Contents/MacOS/macrest-run"
let pl = LaunchAgent.plist(for: plan, runnerPath: runner)
check(pl["Label"] as? String == "io.github.zblach.macrest.plan.docs", "label")
check(pl["ProgramArguments"] as? [String] == [runner, "run", "docs"], "launchd runs the headless runner directly")
check((pl["StartCalendarInterval"] as? [[String: Int]])?.first?["Hour"] == 1, "calendar interval")
check(pl["StartInterval"] == nil, "no StartInterval for calendar plans")
check(pl["AssociatedBundleIdentifiers"] as? [String] == ["io.github.zblach.macrest"], "associated with the app")
check((try? PropertyListSerialization.data(fromPropertyList: pl, format: .xml, options: 0)) != nil, "plist serializes")
var off = plan; off.enabled = false
let offPl = LaunchAgent.plist(for: off, runnerPath: runner)
check(offPl["StartCalendarInterval"] == nil && offPl["StartInterval"] == nil, "disabled plan has no schedule")
check(LaunchAgent.isValidID("home-docs_2"), "id ok")
check(LaunchAgent.installProblem(bundlePath: "/Applications/macrest.app", home: "/Users/u") == nil, "/Applications is fine")
check(LaunchAgent.installProblem(bundlePath: "/Users/u/Applications/macrest.app", home: "/Users/u") == nil, "~/Applications is fine")
check(LaunchAgent.installProblem(bundlePath: "/private/var/folders/x/AppTranslocation/ABC/d/macrest.app", home: "/Users/u") != nil, "translocated copy refused")
check(LaunchAgent.installProblem(bundlePath: "/Users/u/src/macrest/build/macrest.app", home: "/Users/u") != nil, "build dir refused")
check(!LaunchAgent.isValidID("bad id") && !LaunchAgent.isValidID("a/b") && !LaunchAgent.isValidID(""), "bad ids rejected")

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
var a = OperationRecord(kind: .backup, planID: "p", repoID: "r", title: "p")
a.pid = getpid()
History.append(a)
a.status = .success; a.message = "done"; a.end = Date()
History.append(a, log: "full log text")
History.append(a)   // a later write without a log must not erase it
var crashed = OperationRecord(kind: .backup, planID: "c", repoID: "r", title: "c")
crashed.pid = 999_999
History.append(crashed)
let loaded = History.load()
check(loaded.filter { $0.id == a.id }.count == 1, "history upserts by id")
check(loaded.first { $0.id == a.id }?.status == .success, "last write wins")
check(loaded.first { $0.id == a.id }?.message == "done" && loaded.first { $0.id == a.id }?.end != nil, "fields round-trip")
check(History.log(for: a.id) == "full log text", "run log stored with the row and kept across later writes")
check(loaded.first { $0.id == crashed.id }?.status == .failed, "dead running record reported as interrupted")

// pruning: old rows go, but the latest success and latest failure per plan always stay
func old(_ days: Double, _ s: OperationRecord.Status) -> OperationRecord {
    var r = OperationRecord(kind: .backup, planID: "old", repoID: "r", title: "old")
    r.start = Date().addingTimeInterval(-days * 86400); r.end = r.start; r.status = s
    return r
}
for d in [200.0, 190, 180] { History.append(old(d, .success)) }
for d in [170.0, 160] { History.append(old(d, .failed)) }
History.append(a)   // finished write triggers pruning
let oldRows = History.load().filter { $0.planID == "old" }
check(oldRows.count == 2 && Set(oldRows.map(\.status)) == [.success, .failed], "pruning keeps the latest success and failure of a plan")
check(oldRows.first { $0.status == .success }.map { abs($0.start.timeIntervalSinceNow + 180 * 86400) < 60 } == true, "the kept success is the newest one")
check(History.load().contains { $0.id == a.id }, "recent rows survive pruning")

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
check(Plan(id: "a").matchTags == ["plan:a"] && Plan(id: "a", extraTags: ["laptop"]).matchTags == ["laptop"], "match tags: own tag, or adopted tags")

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
let seen = SnapshotObservation(planID: "lp", repoKey: "", at: t10, count: 5, newest: t10)
check(FreshnessCheck.newestKnown(logPlan, observation: seen, history: []) == t10, "newest snapshot from the latest observation")
check(FreshnessCheck.newestKnown(logPlan, observation: seen, history: [okRun]) == t10.addingTimeInterval(7200), "a later successful run counts as a newer snapshot")
check(FreshnessCheck.newestKnown(logPlan, observation: nil, history: []) == nil, "nothing recorded: unknown, not overdue")
check(FreshnessCheck.evaluate(logPlan, newest: t10, now: t10.addingTimeInterval(27 * 3600)) != .missing
      && !FreshnessCheck.evaluate(logPlan, newest: t10, now: t10.addingTimeInterval(27 * 3600)).isOK, "an old recorded snapshot is overdue")

// MARK: privacy (DECISIONS 28)
let h = "/Users/zak"
check(Privacy.isProtected("/Users/zak/Downloads/x", home: h) && Privacy.isProtected("/Users/zak/Documents", home: h)
      && Privacy.isProtected("~/Desktop".replacingOccurrences(of: "~", with: h), home: h), "Desktop, Documents, Downloads are guarded")
check(Privacy.isProtected("/Users/zak", home: h) && Privacy.isProtected("/Users", home: h) && Privacy.isProtected("/", home: h),
      "a folder that contains a guarded one is guarded")
check(Privacy.isProtected("/Volumes/USB/photos", home: h) && Privacy.isProtected("/Users/zak/Library/Mobile Documents", home: h),
      "external volumes and iCloud Drive are guarded")
check(!Privacy.isProtected("/Users/zak/src", home: h) && !Privacy.isProtected("/opt/data", home: h) && !Privacy.isProtected("/Users/zak/Downloadsx", home: h),
      "ordinary folders are not")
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
    let r = try? await Restic(binary: URL(fileURLWithPath: script), env: [:]).run([], repo: Repo(uri: "/r")) { _ in count.with { $0 += 1 } }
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
    check(p.scanFinished == true && p.currentFile == "/Users/z/a.mov", "seconds_remaining: scan finished; current file kept")
} else { check(false, "status with eta parses") }
if case .file(let a, let item, let b) = line(#"{"message_type":"verbose_status","action":"modified","item":"/x/b1","duration":0.01,"data_size":2000000,"data_size_in_repo":2000214}"#) {
    check(a == "modified" && item == "/x/b1" && b == 2000214, "verbose_status: action, item, bytes added to the repository")
} else { check(false, "verbose_status parses") }
if case .error(let item, let m) = line(#"{"message_type":"error","error":{"message":"open /x/secret: permission denied"},"during":"archival","item":"/x/secret"}"#) {
    check(item == "/x/secret" && m.contains("permission denied"), "error lines are recognised")
} else { check(false, "error parses") }
var clockT = Date(timeIntervalSince1970: 1000)
let tracker = ActivityTracker(parent: "s2 · Mac · 19 Dec", expectedTotalBytes: 230_000_000_000, expectedNewBytes: 1_000_000_000, clock: { clockT })
check(tracker.snapshot.phase == "Loading the repository index", "before any output: loading the index")
_ = tracker.feed(line(#"{"message_type":"status","percent_done":0.1,"total_files":500,"files_done":0,"total_bytes":5000000,"bytes_done":500000}"#))
check(tracker.snapshot.phase == "Scanning" && ProgressText.fraction(tracker.snapshot) == nil && ProgressText.headline(tracker.snapshot).hasPrefix("Scanning · 500 files"),
      "scanning: no percentage, 'Scanning · N files, X found' (\(ProgressText.headline(tracker.snapshot)))")
clockT += 2
_ = tracker.feed(line(#"{"message_type":"status","percent_done":0.5,"total_files":1000,"files_done":500,"total_bytes":10000000,"bytes_done":5000000,"seconds_remaining":30}"#))
for i in 0..<30 { _ = tracker.feed(line(#"{"message_type":"verbose_status","action":"unchanged","item":"/x/f\#(i)","data_size":0,"data_size_in_repo":0}"#)) }
check(tracker.snapshot.phase == "Checking unchanged files" && ProgressText.headline(tracker.snapshot).hasPrefix("Checking"),
      "after the scan, unchanged files: 'Checking … against the repository'")
clockT += 2
_ = tracker.feed(line(#"{"message_type":"verbose_status","action":"new","item":"/x/new.bin","data_size":3000000,"data_size_in_repo":2500000}"#))
check(tracker.snapshot.phase == "Uploading new data" && tracker.snapshot.uploadedBytes == 2_500_000 && tracker.snapshot.recent?.last?.hasPrefix("+ /x/new.bin") == true,
      "new data: uploading, bytes added counted, shown in recent lines")
_ = tracker.feed(line(#"{"message_type":"status","percent_done":0.4,"total_files":1000,"files_done":400,"total_bytes":10000000,"bytes_done":4000000,"seconds_remaining":30}"#))
check(ProgressText.fraction(tracker.snapshot) == 0.5, "the bar never goes backwards")
clockT += 10
_ = tracker.feed(line(#"{"message_type":"status","percent_done":0.7,"total_files":1000,"files_done":700,"total_bytes":10000000,"bytes_done":7000000,"seconds_remaining":10}"#))
check(tracker.snapshot.phase == "Checking unchanged files" && tracker.snapshot.readBytesPerSec != nil, "no upload for a while: back to checking; read rate known")
for i in 0..<25 { _ = tracker.feed(line(#"{"message_type":"error","error":{"message":"denied"},"item":"/x/e\#(i)"}"#)) }
check(tracker.snapshot.errors == 25 && tracker.snapshot.recent?.count == 20, "errors counted; recent lines capped at 20")
_ = tracker.feed(line(#"{"message_type":"summary","files_new":1,"data_added":2500000,"total_bytes_processed":10000000,"total_duration":12.5}"#))
check(tracker.snapshot.phase == "Saving the snapshot", "summary: saving the snapshot")
let snapsP = try! Restic.decoder.decode([Snapshot].self, from: Data(#"""
[{"time":"2026-12-18T10:00:00Z","tree":"t","paths":["/Users/zak"],"hostname":"Mac","id":"old","short_id":"old"},
 {"time":"2026-12-19T10:00:00Z","tree":"t","paths":["/Users/zak/"],"hostname":"Mac","id":"newer","short_id":"newer"},
 {"time":"2026-12-20T10:00:00Z","tree":"t","paths":["/Users/zak","/opt"],"hostname":"M5","id":"otherpaths","short_id":"otherpaths"},
 {"time":"2026-12-20T11:00:00Z","tree":"t","paths":["/Users/zak"],"hostname":"stranger","id":"foreign","short_id":"foreign"}]
"""#.utf8))
let zak = Plan(id: "z", repo: Repo(uri: "/r"), paths: ["/Users/zak"])
check(ParentSelection.choose(zak, snapshots: snapsP, hosts: ["M5", "Mac"])?.id == "newer", "parent: newest of this install's names with exactly the plan's paths")
check(ParentSelection.choose(zak, snapshots: snapsP, hosts: ["M5"]) == nil, "parent: nothing from this install's names → none (restic decides)")
check(ParentSelection.choose(Plan(id: "y", repo: Repo(uri: "/r"), paths: ["/Users/zak", "/opt"]), snapshots: snapsP, hosts: ["M5"])?.id == "otherpaths",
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

// MARK: change estimate from FSEvents (DECISIONS 31)
func churnCheck() async {
    let dir = NSHomeDirectory() + "/Library/Caches/macrest-churn-\(UUID().uuidString)"
    try? FileManager.default.createDirectory(atPath: dir + "/a", withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: dir + "/b", withIntermediateDirectories: true)
    try? Data(count: 10_000).write(to: URL(fileURLWithPath: dir + "/b/old.bin"))
    try? await Task.sleep(nanoseconds: 2_000_000_000)
    let plan = Plan(id: "c", repo: Repo(uri: "/r"), paths: [dir])
    let mark = Churn.mark(plan.paths)
    check(mark.volumes[dir] != nil, "a local volume has an FSEvents journal")
    try? await Task.sleep(nanoseconds: 1_100_000_000)
    try? Data(repeating: 7, count: 300_000).write(to: URL(fileURLWithPath: dir + "/a/new.bin"))
    try? Data(repeating: 8, count: 200_000).write(to: URL(fileURLWithPath: dir + "/a/second.bin"))
    try? await Task.sleep(nanoseconds: 3_000_000_000)  // let the journal catch up
    let est = Churn.estimate(plan, since: mark)
    check(est?.files == 2 && (est?.bytes ?? 0) >= 500_000 && (est?.bytes ?? 0) < 700_000,
          "changes since the mark: the two new files, not the old one (\(String(describing: est)))")
    let moved = Churn.Mark(eventID: mark.eventID, at: mark.at, volumes: [dir: "00000000-0000-0000-0000-000000000000"])
    check(Churn.estimate(plan, since: moved) == nil, "a different volume UUID (journal reset, disk replaced): no estimate, use history")
    check(!Churn.usable(mark, paths: [dir, "/Volumes/nfs-share"]), "a source with no journal (network, FUSE): no estimate")
    try? FileManager.default.removeItem(atPath: dir)
}
await churnCheck()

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

for u in ["/Volumes/DEMO/restic", "sftp:zak@nas.lan:/tank/restic", "sftp:nas:/tank", "rest:https://u:p@h.example:8000/r",
          "s3:s3.amazonaws.com/bucket/sub/dir", "b2:bucket:path/x", "rclone:remote:path", "azure:c:/p"] {
    check(RepoLocation(uri: u).uri == u, "location round-trips through the editor fields: \(u)")
}
let sl = RepoLocation(uri: "sftp:zak@nas.lan:/tank/restic")
check(sl.backend == .sftp && sl.user == "zak" && sl.host == "nas.lan" && sl.path == "/tank/restic", "sftp fields")
check(RepoLocation(uri: "s3:http://minio.lan:9000/b/p").host == "http://minio.lan:9000"
      && RepoLocation(uri: "s3:http://minio.lan:9000/b/p").uri == "s3:http://minio.lan:9000/b/p", "s3 endpoint keeps its scheme")

let kcItems: [(service: String, account: String)] = [("restic-b2", "zak"), ("nas", "zak"), ("nas", "backup")]
check(KeychainLabel.label(service: "restic-b2", account: "zak", among: kcItems) == "restic-b2", "unique service: account hidden")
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
                               base: [:], stored: StoredSecrets(password: "typed", env: ["A": "ay"])) {
    check(e["RESTIC_PASSWORD"] == "typed" && e["A"] == "ay" && e["B"] == "bee" && e["C"] == "filepw", "stored overrides + env sources resolve")
} else { check(false, "stored env") }
check((try? ResticEnv.make(repo: Repo(uri: "/no-such-repo-\(UUID().uuidString)", password: .stored), base: [:])) == nil,
      "missing stored password is an error, not an empty password")

let spec = EnvSpec.parse("""
# comment
B2_ACCOUNT_ID=$keychain(restic-b2-keyid, restic)
CMD=$cmd(op read op://V/i/f)
F=$file(~/k.txt)
PLAIN=abc=def
""")
check(spec.sources["B2_ACCOUNT_ID"] == .keychain(service: "restic-b2-keyid", account: "restic"), "env keychain ref parses")
check(spec.sources["CMD"] == .command("op read op://V/i/f") && spec.sources["F"] == .file("~/k.txt"), "env cmd/file parse")
check(spec.sources["PLAIN"] == .stored && spec.stored["PLAIN"] == "abc=def", "plain env value is stored, '=' preserved")
check(EnvSpec.parse(EnvSpec.format(sources: spec.sources, stored: spec.stored)).sources == spec.sources, "env text round-trips")

// MARK: freshness
let snaps = try! Restic.decoder.decode([Snapshot].self, from: Data("""
[{"time":"2026-12-18T10:00:00Z","tree":"t","paths":["/a"],"hostname":"m5","tags":["laptop"],"id":"a1","short_id":"a1"},
 {"time":"2026-12-17T09:00:00Z","tree":"t","paths":["/a"],"hostname":"m5","tags":["laptop"],"id":"a0","short_id":"a0"},
 {"time":"2026-12-18T11:00:00Z","tree":"t","paths":["/b"],"hostname":"other","tags":["models"],"id":"b1","short_id":"b1"}]
""".utf8))
let t0 = ResticDate.parse("2026-12-18T10:00:00Z")!
let lap = Plan(id: "laptop", paths: ["/a"], schedule: Schedule(kind: .daily), extraTags: ["laptop"])
check(FreshnessCheck.evaluate(lap, snapshots: snaps, now: t0.addingTimeInterval(3600), hosts: ["m5"]) == .fresh(snapshot: t0, deadline: t0.addingTimeInterval(26 * 3600)), "fresh within window")
check(!FreshnessCheck.evaluate(lap, snapshots: snaps, now: t0.addingTimeInterval(27 * 3600), hosts: ["m5"]).isOK, "stale after window")
check(FreshnessCheck.evaluate(Plan(id: "x", extraTags: ["nope"]), snapshots: snaps) == .missing, "no matching tag is missing")
check(FreshnessCheck.evaluate(lap, snapshots: snaps, hosts: ["ghost"]) == .missing, "snapshots from another host don't count")
check(FreshnessCheck.latest(for: Plan(id: "m", extraTags: ["models"]), in: snaps, hosts: nil)?.id == "b1", "tag filter picks the matching snapshot")
check(FreshnessCheck.evaluate(Plan(id: "own"), snapshots: snaps) == .missing, "plan without adopted tags only counts its own plan: tag")
check(FreshnessCheck.evaluate(lap, snapshots: [], now: t0) == .missing, "empty repo is missing")
check(!localHostname().isEmpty, "local hostname available")
check(FreshnessCheck.evaluate(lap, snapshots: snaps, now: t0, hosts: ["new-name", "m5"]).isOK, "snapshots under a known older host name still count")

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
check(legacy?.plans.first { $0.id == "cloud" }?.enabled == false && legacy?.plans.first { $0.id == "zfs-a" }?.paths == ["/a"],
      "old config: plan settings kept")
// Old restore-only plans become just their repository.
let roJSON = #"""
{"plans":[{"id":"archive","repo":{"uri":"b2:old:archive","password":{"keychain":{"service":"b2pw","account":"zak"}}},"enabled":false,"restoreOnly":true},
          {"id":"live","repo":{"uri":"/Volumes/x/r"},"paths":["/a"]}]}
"""#
let ro = try? JSONDecoder().decode(Config.self, from: Data(roJSON.utf8))
check(ro?.plans.map(\.id) == ["live"] && ro?.repositories.contains { $0.uri == "b2:old:archive" && $0.password == .keychain(service: "b2pw", account: "zak") } == true,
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

check(Endpoint.of("sftp:user@nas.example:/tank/restic") == .init(host: "nas.example", port: 22), "sftp short form")
check(Endpoint.of("sftp:nas:/tank") == .init(host: "nas", port: 22), "sftp without user")
check(Endpoint.of("sftp://user@nas.example:2222//tank") == .init(host: "nas.example", port: 2222), "sftp URL with port")
check(Endpoint.of("rest:https://user:pw@backup.example/repo") == .init(host: "backup.example", port: 443), "rest https")
check(Endpoint.of("rest:http://10.0.0.5:8000/") == .init(host: "10.0.0.5", port: 8000), "rest http with port")
check(Endpoint.of("s3:s3.amazonaws.com/bucket") == .init(host: "s3.amazonaws.com", port: 443), "s3 without scheme")
check(Endpoint.of("s3:http://minio.local:9000/bucket") == .init(host: "minio.local", port: 9000), "s3 with scheme and port")
check(Endpoint.of("b2:bucket:path") == nil && Endpoint.of("/Volumes/x/restic") == nil && Endpoint.of("rclone:r:p") == nil,
      "no endpoint for b2, local paths or rclone")
let sshCfg = home + "/ssh_config"
try? "Host nas\n  HostName 10.0.0.5\n  Port 2222\nHost hop\n  HostName 10.0.0.6\n  ProxyJump bastion\n".write(toFile: sshCfg, atomically: true, encoding: .utf8)
check(Endpoint.target(for: Repo(uri: "sftp:user@nas:/tank"), sshConfig: sshCfg) == .init(host: "10.0.0.5", port: 2222),
      "sftp alias resolved through ssh config")
check(Endpoint.target(for: Repo(uri: "sftp:hop:/tank"), sshConfig: sshCfg) == nil, "proxied sftp host is left to restic")
check(Endpoint.target(for: Repo(uri: "sftp:nas:/tank", flags: ["-o", "sftp.command=ssh nas -s sftp"]), sshConfig: sshCfg) == nil,
      "custom sftp flags are left to restic")
check(Endpoint.target(for: Repo(uri: "sftp://nas:2200//tank"), sshConfig: sshCfg) == .init(host: "10.0.0.5", port: 2200),
      "an explicit port in the URI wins over ssh config")
check(Endpoint.parseSSHConfig("hostname h\nport 22\nproxyjump none\nproxycommand none\n")! == ("h", 22, false), "ssh -G parse")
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
func hookChecks() async {
    let ok = await Hook.run("true", timeout: 5)
    check(ok == .ok, "hook exit 0 is ok")
    let bad = await Hook.run("echo nope >&2; exit 3", timeout: 5)
    check(bad == .failed(3, "nope"), "hook failure keeps exit code and output")
    let t0 = Date()
    if case .timedOut = await Hook.run("sleep 30", timeout: 0.5) {} else { check(false, "hook times out") }
    check(Date().timeIntervalSince(t0) < 5, "hook timeout is enforced")
    let t1 = Date()
    let bg = await Hook.run("sleep 30 & echo started", timeout: 10)
    check(bg == .ok && Date().timeIntervalSince(t1) < 5, "a hook that leaves a background process returns at once")
    let envd = await Hook.run("test \"$MACREST_PLAN\" = p1", timeout: 5, env: ["MACREST_PLAN": "p1"])
    check(envd == .ok, "hook gets plan env")
    // Stop takes the whole tree: the command and anything it started.
    let stopJob = ResticJob()
    Task { try? await Task.sleep(nanoseconds: 300_000_000); stopJob.cancel() }
    let stoppedHook = await Hook.run("sleep 31.7 & sleep 31.8", timeout: 20, job: stopJob)
    try? await Task.sleep(nanoseconds: 3_000_000_000)  // background children ignore SIGINT; SIGTERM follows after 2 s
    check(stoppedHook == .cancelled && !survivors("sleep 31.7") && !survivors("sleep 31.8"),
          "stopping a setup command leaves none of its processes running")
}
await hookChecks()

// MARK: pre-start prompt (transport needs a run loop; only the no-answer path is checked here)
@MainActor func promptTimeout() async -> PreStartPrompt.Answer { await PreStartPrompt.ask(planID: "p", timeout: 0.2) }
let promptAnswer = await promptTimeout()
check(promptAnswer == .run, "no answer to the pre-start prompt means run")

// MARK: host identity
let seeded = HostIdentity.make(seed: "zaks-mbp", machineHostname: "zaks-mbp.lan.example")
check(seeded.name == "zaks-mbp" && seeded.knownHosts == ["zaks-mbp.lan.example"], "identity seeds from LocalHostName, remembers machine hostname")
check(HostIdentity.make(seed: "box.local", machineHostname: "box").knownHosts.isEmpty, "domain lopped off the seed; no duplicate known host")
check(HostIdentity.make(seed: nil, machineHostname: "h").name.hasPrefix("mac-"), "random name when LocalHostName is unset")
let idA = HostIdentity.current(), idB = HostIdentity.current()
check(idA == idB && !idA.name.isEmpty, "identity is created once and then stable")
let renamed = try? HostIdentity.rename(to: "renamed-box")
check(renamed?.name == "renamed-box" && renamed?.knownHosts.first == idA.name, "rename keeps the old name as a known host")
check(HostIdentity.current().name == "renamed-box", "rename persists")
check((try? HostIdentity.rename(to: "bad name")) == nil, "invalid rename rejected")
let fa = Restic.forgetArgs(plan: Plan(id: "p"), hosts: ["a", "b"]).joined(separator: " ")
check(fa.contains("--host a --host b") && fa.contains("--group-by tags") && fa.contains("--tag plan:p"), "forget scoped to install hosts, grouped by tags")

// MARK: end-to-end runner against a fake restic
@MainActor
func endToEnd() async {
    let fake = home + "/restic"
    let script = """
    #!/bin/bash
    case "$1" in
      backup)
        case "$*" in *plan:share*) echo "backup" >> "$MACREST_HOME/share-marks.txt" ;; esac
        case "$*" in *plan:shareslow*) sleep 1 ;; esac
        case "$*" in *plan:stoptree*) sleep 32.5 & sleep 32.6 ;; esac
        env > "$MACREST_HOME/restic-env.txt"
        echo "$@" > "$MACREST_HOME/restic-args.txt"
        echo '{"message_type":"status","percent_done":0.5,"total_files":2,"files_done":1,"total_bytes":100,"bytes_done":50}'
        echo '{"message_type":"summary","files_new":2,"files_changed":0,"data_added":100,"snapshot_id":"deadbeef"}'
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
    let typed = try! ResticBroker.request(repo: Repo(uri: "/r", password: .stored), stored: StoredSecrets(password: "typed"), base: [:])
    check((try? ResticBroker.prepare(args: [], environment: typed))?.env["RESTIC_PASSWORD"] == "typed", "values typed in the editor reach restic via the broker")
    check((try? ResticBroker.prepare(args: ["-o", "sftp.command=x"], environment: req)) == nil
          && (try? ResticBroker.prepare(args: ["--password-command=cat"], environment: req)) == nil,
          "broker refuses option, repository and password arguments")
    let unsavedSlot = try! ResticBroker.request(repo: Repo(uri: home + "/elsewhere", password: .stored), stored: nil, base: [:])
    check((try? ResticBroker.prepare(args: ["cat", "config"], environment: unsavedSlot)) == nil,
          "broker never reads a stored slot for a repository that isn't saved")
    ConfigStore.save(cfg)

    // Setup and teardown around a run; restic only starts once setup succeeded.
    let marks = home + "/hook-marks.txt"
    var hooks = cfg
    var hookedDest = dest; hookedDest.id = "hooked-repo"
    hookedDest.setupCommand = "echo setup:$MACREST_PLAN >> \(marks)"; hookedDest.teardownCommand = "echo teardown >> \(marks)"
    var failingDest = dest; failingDest.id = "failing-repo"
    failingDest.setupCommand = "echo pool missing >&2; exit 1"; failingDest.teardownCommand = "echo teardown-after-fail >> \(marks)"
    hooks.plans = [Plan(id: "hooked", repo: hookedDest, paths: [home]), Plan(id: "nosetup", repo: failingDest, paths: [home])]
    ConfigStore.save(hooks)
    let okHooked = await BackupRunner(planID: "hooked").run()
    let marked = (try? String(contentsOfFile: marks, encoding: .utf8)) ?? ""
    check(okHooked?.status == .success && marked == "setup:hooked\nteardown\n", "setup runs before the backup, teardown after (\(marked))")
    try? FileManager.default.removeItem(atPath: home + "/restic-args.txt")
    let noStart = await BackupRunner(planID: "nosetup").run()
    check(noStart?.status == .couldntStart && noStart?.message.contains("Setup failed (exit 1): pool missing") == true,
          "failed setup: couldn't start, with the command's reason (\(noStart?.message ?? ""))")
    check(!FileManager.default.fileExists(atPath: home + "/restic-args.txt"), "restic never runs after a failed setup")
    check(((try? String(contentsOfFile: marks, encoding: .utf8)) ?? "").contains("teardown-after-fail"), "teardown runs after a failed setup too")
    // Stop while setup runs (a slow microVM boot): cancelled, promptly, and teardown still runs.
    let stopMark = home + "/stop-mark.txt"
    var slow = hooks
    var slowDest = dest; slowDest.id = "slow-repo"; slowDest.setupCommand = "sleep 30"; slowDest.teardownCommand = "touch \(stopMark)"
    slow.plans = [Plan(id: "slow", repo: slowDest, paths: [home])]
    ConfigStore.save(slow)
    let slowRunner = BackupRunner(planID: "slow")
    Task { @MainActor in
        try? await Task.sleep(nanoseconds: 300_000_000)
        slowRunner.requestStop()
    }
    let stopT0 = Date()
    let stopped = await slowRunner.run()
    check(stopped?.status == .cancelled && Date().timeIntervalSince(stopT0) < 5, "Stop during setup cancels promptly (\(String(describing: stopped?.status)))")
    check(FileManager.default.fileExists(atPath: stopMark), "teardown runs after a stop during setup")
    ConfigStore.save(hooks)

    // Stop during the backup: restic and whatever it started (ssh, rclone) are all gone.
    var tree = hooks
    tree.plans = [Plan(id: "stoptree", repo: dest, paths: [home])]
    ConfigStore.save(tree)
    let treeRunner = BackupRunner(planID: "stoptree")
    Task { @MainActor in
        try? await Task.sleep(nanoseconds: 3_500_000_000)
        treeRunner.requestStop()
    }
    // Meanwhile: the live file keeps being rewritten at least once a second (heartbeat), even while restic is quiet.
    let cadence = Task { @MainActor () -> [Date] in
        var seen: [Date] = []
        for _ in 0..<3 {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            if let u = RunFiles.active().first(where: { $0.planID == "stoptree" })?.updatedAt { seen.append(u) }
        }
        return seen
    }
    let treeRun = await treeRunner.run()
    let beats = await cadence.value
    check(Set(beats).count >= 2, "the live status is rewritten every second while a run is active (\(beats.count) reads, \(Set(beats).count) distinct)")
    try? await Task.sleep(nanoseconds: 1_000_000_000)
    check(treeRun?.status == .cancelled && !survivors("sleep 32.5") && !survivors("sleep 32.6"),
          "Stop during a backup leaves no restic process or child running (\(String(describing: treeRun?.status)))")
    ConfigStore.save(hooks)

    var pfOut: [String] = []
    let pfOK = await BackupRunner.preflight(planID: "hooked") { pfOut.append($0) }
    check(pfOK == 0 && pfOut.last == "Ready" && pfOut.contains(Preflight.Step.setup.label), "preflight subcommand passes (\(pfOut))")
    pfOut = []
    let pfBad = await BackupRunner.preflight(planID: "nosetup") { pfOut.append($0) }
    check(pfBad == 1 && pfOut.last?.hasPrefix("Couldn’t start · Setup failed") == true, "preflight subcommand reports couldn't start (\(pfOut))")
    check(HaltPolicy.consecutiveFailures(planID: "nosetup", in: History.load()) == 1, "preflight subcommand records nothing")
    // The editor's test: preflight on an edited (unsaved) plan, linked to its saved repository.
    var editedPlan = hooks.plans[0]; editedPlan.id = ""; editedPlan.repo = Repo()
    pfOut = []
    let pfEdited = await BackupRunner.preflight(planID: "", edited: editedPlan) { pfOut.append($0) }
    check(pfEdited == 0 && pfOut.last == "Ready", "preflight runs on an unsaved plan from the editor (\(pfOut))")

    // Two plans share one repository with hooks: one setup before both, one teardown after both (DECISIONS 25).
    let shareMarks = home + "/share-marks.txt"
    var shared = dest; shared.id = "shared-repo"
    shared.setupCommand = "echo setup >> \(shareMarks)"; shared.teardownCommand = "echo teardown >> \(shareMarks)"
    var share = cfg
    share.plans = [Plan(id: "shareslow", repo: shared, paths: [home]), Plan(id: "sharefast", repo: shared, paths: [home])]
    ConfigStore.save(share)
    async let slowRun = BackupRunner(planID: "shareslow").run()
    try? await Task.sleep(nanoseconds: 300_000_000)
    let fastRun = await BackupRunner(planID: "sharefast").run()
    let slowDone = await slowRun
    let shareLog = ((try? String(contentsOfFile: shareMarks, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    check(slowDone?.status == .success && fastRun?.status == .success && shareLog == ["setup", "backup", "backup", "teardown"],
          "shared repository: setup once, teardown once after both runs (\(shareLog))")
    // Someone else still holds the repository: leaving doesn't tear it down.
    try? FileManager.default.removeItem(atPath: shareMarks)
    let other = open(RepoUse.path(shared, "users"), O_CREAT | O_RDWR, 0o600)
    flock(other, LOCK_SH)
    _ = await BackupRunner(planID: "sharefast").run()
    let heldLog = ((try? String(contentsOfFile: shareMarks, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    check(heldLog == ["backup"], "no setup or teardown while another user holds the repository (\(heldLog))")
    close(other)
    ConfigStore.save(cfg)

    var gone = cfg; gone.plans = [Plan(id: "usb", repo: Repo(uri: "/Volumes/macrest-selfcheck-absent/repo", password: .none), paths: [home])]
    ConfigStore.save(gone)
    let unmounted = await BackupRunner(planID: "usb").run()
    check(unmounted?.status == .couldntStart && unmounted?.message.contains("Is /Volumes/macrest-selfcheck-absent mounted") == true,
          "unmounted /Volumes destination: couldn't start, before restic (\(unmounted?.message ?? ""))")
    _ = await BackupRunner(planID: "usb").run()
    let third = BackupRunner(planID: "usb")
    let r3 = await third.run()
    check(r3?.status == .couldntStart && third.transition == .halted && !third.quiet, "third couldn't-start in a row halts the plan, loudly")
    let fourth = BackupRunner(planID: "usb")
    let r4 = await fourth.run()
    check(r4 == nil && fourth.quietSkip?.contains("halted") == true, "halted + still unavailable: tick skipped quietly, nothing recorded")
    check(HaltPolicy.consecutiveFailures(planID: "usb", in: History.load()) == 3, "quiet skips are not recorded as failures")
    ManualRun.request("usb")
    let manualRun = BackupRunner(planID: "usb")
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
check(ConfigStore.load().plans.contains { $0.repo.hasHooks }, "demo config includes a repository with a setup command")
check(ConfigStore.load().repositories.contains { r in !ConfigStore.load().plans.contains { $0.repositoryID == r.ref } },
      "demo config includes a repository no backup uses")
setenv("MACREST_HOME", home, 1)
try? FileManager.default.removeItem(atPath: demoHome)

print(failures == 0 ? "OK — \(total) checks passed" : "\(failures) of \(total) checks FAILED")
try? FileManager.default.removeItem(atPath: home)
exit(failures == 0 ? 0 : 1)
