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
check(SecretResolver.keychainCommand(service: "restic-b2-pass", account: "restic")
      == "/usr/bin/security find-generic-password -s 'restic-b2-pass' -a 'restic' -w", "keychain command")
check((try? Shell.capture("printf 'secret\\n\\n'")) == "secret", "capture trims trailing newlines")
check((try? Shell.capture("exit 3")) == nil, "failing command throws")
check((try? Shell.capture("sleep 5", timeout: 0.5)) == nil, "slow command times out")

let secretFile = home + "/pw.txt"
try? "filepw\n".write(toFile: secretFile, atomically: true, encoding: .utf8)
let base = ["RESTIC_PASSWORD": "leak", "RESTIC_REPOSITORY": "leak", "HOME": "/h", "PATH": "/usr/bin"]
if let e = try? ResticEnv.make(repo: Repo(uri: "/r", password: .command("echo pw")), base: base) {
    check(e["RESTIC_PASSWORD_COMMAND"] == "echo pw" && e["RESTIC_PASSWORD"] == nil, "command password via restic, inherited RESTIC_PASSWORD scrubbed")
    check(e["RESTIC_REPOSITORY"] == "/r" && e["HOME"] == "/h", "repository set, base env kept")
    check(e["PATH"]?.hasPrefix("/opt/homebrew/bin:") == true, "PATH extended")
} else { check(false, "command password env") }
if let e = try? ResticEnv.make(repo: Repo(uri: "/r", password: .file(secretFile)), base: [:]) {
    check(e["RESTIC_PASSWORD_FILE"] == secretFile && e["RESTIC_PASSWORD"] == nil, "file password via restic")
} else { check(false, "file password env") }
if let e = try? ResticEnv.make(repo: Repo(uri: "/r", password: .keychain(service: "s", account: "a")), base: [:]) {
    check(e["RESTIC_PASSWORD_COMMAND"]?.contains("find-generic-password") == true && e["RESTIC_PASSWORD"] == nil, "keychain password via security, not env")
} else { check(false, "keychain password env") }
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
let hooked = Plan(id: "h", paths: ["/x"], setupCommand: "mount-it", setupTimeout: 45, teardownCommand: "unmount-it")
let hookedJSON = try! JSONEncoder().encode(hooked)
check((try? JSONDecoder().decode(Plan.self, from: hookedJSON)) == hooked, "setup, timeout and teardown survive save and load")
let oldPlan = try? JSONDecoder().decode(Plan.self, from: Data(#"{"id":"old"}"#.utf8))
check(oldPlan?.setupCommand == "" && oldPlan?.setupTimeout == Plan.defaultSetupTimeout && oldPlan?.teardownCommand == "",
      "plans saved before hooks load with none")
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
        env > "$MACREST_HOME/restic-env.txt"
        echo "$@" > "$MACREST_HOME/restic-args.txt"
        echo '{"message_type":"status","percent_done":0.5,"total_files":2,"files_done":1,"total_bytes":100,"bytes_done":50}'
        echo '{"message_type":"summary","files_new":2,"files_changed":0,"data_added":100,"snapshot_id":"deadbeef"}'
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

    var sawStart = false, sawProgress = false
    let rec = await BackupRunner(planID: "e2e").run(onStart: { _ in sawStart = true }, onProgress: { _ in sawProgress = true })
    check(rec?.status == .success, "runner succeeds with fake restic (got \(String(describing: rec?.status)): \(rec?.message ?? ""))")
    check(sawStart, "onStart fired")
    check(rec?.message.contains("added") == true, "summary recorded")
    check(History.load().first { $0.id == rec?.id }?.status == .success, "finish record in history")
    check(rec.map { History.log(for: $0.id)?.contains("macrest backup") == true } == true, "run log recorded for the backup")
    let seen = (try? String(contentsOfFile: home + "/restic-env.txt", encoding: .utf8)) ?? ""
    check(seen.contains("RESTIC_PASSWORD_COMMAND=echo hunter2") && !seen.contains("RESTIC_PASSWORD="), "runner hands restic the password command, not the password")
    check(seen.contains("B2_ACCOUNT_ID=kid"), "runner resolves env sources for restic")
    let argv = (try? String(contentsOfFile: home + "/restic-args.txt", encoding: .utf8)) ?? ""
    check(argv.contains("plan:e2e") && argv.contains("laptop"), "extra tags are passed to restic backup")
    check(argv.contains("--host \(HostIdentity.current().name)"), "backup pins --host to the install identity")
    check(argv.contains("--exclude-caches") && !argv.contains("--one-file-system"), "exclude-caches on, one-file-system off by default")

    // Setup and teardown around a run; restic only starts once setup succeeded.
    let marks = home + "/hook-marks.txt"
    var hooks = cfg
    hooks.plans = [Plan(id: "hooked", repo: dest, paths: [home],
                        setupCommand: "echo setup:$MACREST_PLAN >> \(marks)", teardownCommand: "echo teardown >> \(marks)"),
                   Plan(id: "nosetup", repo: dest, paths: [home],
                        setupCommand: "echo pool missing >&2; exit 1", teardownCommand: "echo teardown-after-fail >> \(marks)")]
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
    slow.plans = [Plan(id: "slow", repo: dest, paths: [home], setupCommand: "sleep 30", teardownCommand: "touch \(stopMark)")]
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

    var pfOut: [String] = []
    let pfOK = await BackupRunner.preflight(planID: "hooked") { pfOut.append($0) }
    check(pfOK == 0 && pfOut.last == "Ready" && pfOut.contains(Preflight.Step.setup.label), "preflight subcommand passes (\(pfOut))")
    pfOut = []
    let pfBad = await BackupRunner.preflight(planID: "nosetup") { pfOut.append($0) }
    check(pfBad == 1 && pfOut.last?.hasPrefix("Couldn’t start · Setup failed") == true, "preflight subcommand reports couldn't start (\(pfOut))")
    check(HaltPolicy.consecutiveFailures(planID: "nosetup", in: History.load()) == 1, "preflight subcommand records nothing")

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
check(ConfigStore.load().plans.contains { !$0.setupCommand.isEmpty }, "demo config includes a plan with a setup command")
check(ConfigStore.load().plans.contains { $0.restoreOnly }, "demo config includes a restore-only plan")
setenv("MACREST_HOME", home, 1)
try? FileManager.default.removeItem(atPath: demoHome)

print(failures == 0 ? "OK — \(total) checks passed" : "\(failures) of \(total) checks FAILED")
try? FileManager.default.removeItem(atPath: home)
exit(failures == 0 ? 0 : 1)
