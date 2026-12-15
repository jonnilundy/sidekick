import Foundation

/// The session resets once a day at a set hour (5 AM by default), so each day starts clean.
public enum DailyReset {
    /// True when the reset hour has passed since `start`. A session started at 4:59 resets at 5:00;
    /// one started at 5:01 lasts until 5:00 the next day.
    public static func isDue(sessionStart start: Date, now: Date = Date(), hour: Int = 5, calendar: Calendar = .current) -> Bool {
        guard let boundary = nextBoundary(after: start, hour: hour, calendar: calendar) else { return false }
        return now >= boundary
    }

    /// The first moment at `hour`:00 strictly after `date`.
    public static func nextBoundary(after date: Date, hour: Int = 5, calendar: Calendar = .current) -> Date? {
        calendar.nextDate(after: date, matching: DateComponents(hour: hour, minute: 0, second: 0), matchingPolicy: .nextTime)
    }
}

/// When a session ends on its own and the next question starts fresh. Stored by raw value.
public enum SessionExpiry: String, CaseIterable, Sendable {
    case daily
    case idle15m = "15m"
    case idle1h = "1h"
    case idle4h = "4h"
    case never

    public var label: String {
        switch self {
        case .daily: "Every day at 5 AM"
        case .idle15m: "After 15 minutes idle"
        case .idle1h: "After 1 hour idle"
        case .idle4h: "After 4 hours idle"
        case .never: "Never"
        }
    }

    /// How long a quiet session lasts, for the idle cases.
    public var idleLimit: TimeInterval? {
        switch self {
        case .idle15m: 15 * 60
        case .idle1h: 60 * 60
        case .idle4h: 4 * 60 * 60
        case .daily, .never: nil
        }
    }

    /// True when a session that started at `start` and last saw activity at `lastActivity` should end.
    public func isDue(sessionStart start: Date, lastActivity: Date?, now: Date = Date(), hour: Int = 5, calendar: Calendar = .current) -> Bool {
        switch self {
        case .never: return false
        case .daily: return DailyReset.isDue(sessionStart: start, now: now, hour: hour, calendar: calendar)
        default: return now.timeIntervalSince(lastActivity ?? start) >= idleLimit!
        }
    }
}
