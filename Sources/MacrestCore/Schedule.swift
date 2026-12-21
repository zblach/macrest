import Foundation

/// A schedule that maps 1:1 onto launchd's StartCalendarInterval. Every kind, "Every N hours" included, is a set of
/// wall-clock slots: launchd documents that calendar slots missed in sleep fire once on wake, and the cadence stays
/// pinned to the clock. StartInterval documents neither (its timer is believed to pause in sleep, so the cadence drifts).
public struct Schedule: Codable, Equatable, Hashable {
    public enum Kind: String, Codable, CaseIterable, Identifiable {
        case manual, hourly, daily, weekly, monthly, interval, connected
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .manual: return "Manual"
            case .weekly: return "Weekly"
            case .connected: return "When connected"
            case .hourly: return "Hourly"
            case .daily: return "Daily"
            case .monthly: return "Monthly"
            case .interval: return "Every N hours"
            }
        }
    }

    public var kind: Kind
    public var minimumHours: Int?
    public var isCalendar: Bool { kind != .manual && kind != .connected }
    public var hour: Int
    public var minute: Int
    /// 0 = Sunday … 6 = Saturday (launchd's Weekday).
    public var weekdays: Set<Int>
    /// 1…28 (days 29-31 would silently skip short months in launchd).
    public var day: Int
    public var intervalHours: Int

    public init(kind: Kind = .daily, hour: Int = 3, minute: Int = 30,
                weekdays: Set<Int> = [0, 1, 2, 3, 4, 5, 6], day: Int = 1, intervalHours: Int = 4) {
        self.kind = kind; self.hour = hour; self.minute = minute
        self.weekdays = weekdays; self.day = day; self.intervalHours = intervalHours
    }

    /// Divisors of 24, so slots fall at the same clock times every day.
    public static let intervalChoices = [2, 3, 4, 6, 8, 12]

    public var isValid: Bool {
        (0..<60).contains(minute) && (0..<24).contains(hour) && (1...28).contains(day)
            && (kind != .interval || Self.intervalChoices.contains(intervalHours))
            && (![.weekly, .daily].contains(kind) || !weekdays.isEmpty)
    }

    /// Hourly jobs run at a fixed minute within ±8 of the hour, chosen once per plan, so machines
    /// (and a user's own plans) don't all hit the network at :00.
    public static func jitteredMinute() -> Int { (Int.random(in: -8...8) + 60) % 60 }

    /// How often this schedule fires, for detecting runs that outlast it. Nil when it has no fixed period.
    public var periodSeconds: TimeInterval? {
        switch kind {
        case .hourly: return 3600
        case .daily: return 24 * 3600
        case .interval: return Double(intervalHours) * 3600
        case .manual, .connected, .weekly, .monthly: return nil
        }
    }

    public var runsEveryDay: Bool { weekdays.count == 7 }

    /// Entries for launchd's StartCalendarInterval (empty for `.interval`).
    public var calendarIntervals: [[String: Int]] {
        switch kind {
        case .manual, .connected: return []
        case .hourly: return [["Minute": minute]]
        case .daily, .weekly:
            return runsEveryDay ? [["Hour": hour, "Minute": minute]]
                : weekdays.sorted().map { ["Weekday": $0, "Hour": hour, "Minute": minute] }
        case .monthly: return [["Day": day, "Hour": hour, "Minute": minute]]
        case .interval:
            let n = max(1, intervalHours)
            return stride(from: hour % n, to: 24, by: n).map { ["Hour": $0, "Minute": minute] }
        }
    }

    /// Next fire time after `date` (for display; launchd is the source of truth).
    public func next(after date: Date, calendar: Calendar = .current) -> Date? {
        return calendarIntervals.compactMap { d -> Date? in
            var c = DateComponents()
            if let v = d["Minute"] { c.minute = v }
            if let v = d["Hour"] { c.hour = v }
            if let v = d["Day"] { c.day = v }
            if let v = d["Weekday"] { c.weekday = v + 1 }
            return calendar.nextDate(after: date, matching: c, matchingPolicy: .nextTime)
        }.min()
    }

    public static let dayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

    public var summary: String {
        let t = String(format: "%02d:%02d", hour, minute)
        switch kind {
        case .manual: return "Manual"
        case .connected: return "When connected"
        case .hourly: return "Every hour"
        case .daily, .weekly:
            if runsEveryDay { return "Every day at \(t)" }
            return weekdays.sorted().map { Self.dayNames[$0 % 7] }.joined(separator: ", ") + " at \(t)"
        case .monthly: return "Monthly on day \(day) at \(t)"
        case .interval: return "Every \(intervalHours) hours from \(t)"
        }
    }
}

extension Schedule {
    /// How long without a snapshot is reasonable before a backup on this schedule counts as overdue.
    public var expectedWindowHours: Double {
        switch kind {
        case .manual, .connected: return 0
        case .hourly: return 3
        case .daily, .weekly:
            // Longest gap between selected days, plus slack.
            let days = weekdays.sorted()
            guard days.count > 1 else { return 8 * 24 }
            let gaps = zip(days, Array(days.dropFirst()) + [days[0] + 7]).map { $1 - $0 }
            return Double(gaps.max() ?? 1) * 24 + 2
        case .monthly: return 32 * 24
        case .interval: return Double(intervalHours) * 2 + 1
        }
    }
}
