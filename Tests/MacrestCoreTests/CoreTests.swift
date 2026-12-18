import Foundation
import Testing
@testable import MacrestCore

struct CoreTests {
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

    @Test func launchAgentPlist() throws {
        let p = Plan(id: "docs", repo: Repo(uri: "/r"), paths: ["/tmp"], schedule: Schedule(kind: .daily, hour: 1, minute: 5))
        let d = LaunchAgent.plist(for: p, runnerPath: "/Applications/macrest.app/Contents/MacOS/macrest-run")
        #expect(d["Label"] as? String == "io.github.zblach.macrest.plan.docs")
        #expect(d["ProgramArguments"] as? [String]
                == ["/Applications/macrest.app/Contents/MacOS/macrest-run", "run", "docs"])
        #expect((d["StartCalendarInterval"] as? [[String: Int]])?.first?["Hour"] == 1)
        #expect(d["StartInterval"] == nil)
        _ = try PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0)
    }

    @Test func idValidation() {
        #expect(LaunchAgent.isValidID("home-docs_2"))
        #expect(!LaunchAgent.isValidID("bad id"))
        #expect(!LaunchAgent.isValidID("a/b"))
        #expect(!LaunchAgent.isValidID(""))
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
