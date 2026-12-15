// Schedule — "is this client blocked right now?"
//
// All wall-clock arithmetic lives here and nowhere else, mirroring
// tidegate/schedule.py. The two files are held to the same answers by
// shared/conformance/schedule-cases.json.
//
// WATCH OUT: a window like 22:30-06:30 crosses midnight. Its evening half
// belongs to the day it started on; its morning half belongs to the next
// calendar day, which may also be in a different week. Getting this wrong is
// the classic scheduler bug.

import Foundation

/// A instant already reduced to the two things a window cares about. Built
/// once per evaluation rather than per window, so Foundation's calendar is
/// consulted once and the 1=Sunday conversion happens in one place.
public struct LocalMoment: Equatable, Sendable {
    public let instant: Date
    /// 0...1439.
    public let minutesSinceMidnight: Int
    /// 0 = Monday, matching the policy files. See Weekday.swift.
    public let weekday: Int
}

public extension Policy {
    /// The calendar this policy's times are read in. Built on demand rather
    /// than per instant: `minutesUntilModeChange` converts up to 2880 of them
    /// in a row.
    func localCalendar() throws -> Calendar {
        guard let zone = TimeZone(identifier: timezone) else {
            throw PolicyError("timezone: unknown zone '\(timezone)'")
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    /// `instant` in this policy's timezone. Defaults to now.
    func localMoment(at instant: Date = Date()) throws -> LocalMoment {
        try localMoment(at: instant, using: try localCalendar())
    }

    func localMoment(at instant: Date, using calendar: Calendar) throws -> LocalMoment {
        let parts = calendar.dateComponents([.hour, .minute, .weekday], from: instant)
        guard let hour = parts.hour,
              let minute = parts.minute,
              let weekday = parts.weekday
        else {
            throw PolicyError("timezone: could not resolve \(instant) in '\(timezone)'")
        }
        return LocalMoment(
            instant: instant,
            minutesSinceMidnight: hour * 60 + minute,
            weekday: Weekday.index(fromFoundationWeekday: weekday)
        )
    }

    /// Windows covering `moment`, ignoring which clients they name.
    func activeWindows(at moment: LocalMoment) -> [Window] {
        windows.filter { $0.isActive(at: moment) }
    }

    /// The strictest active window wins. `Mode` is ordered least to most
    /// restrictive, so this is `max()` — overlapping windows can never
    /// accidentally unblock, and there is no precedence table to maintain.
    func effectiveMode(for clientKey: String, at moment: LocalMoment) -> Mode {
        activeWindows(at: moment)
            .filter { $0.applies(to: clientKey) }
            .map(\.mode)
            .max() ?? .allow
    }

    /// Clients the schedule blocks or soft-blocks at `instant`: everything an
    /// unlock would lift. The lock counts a wait only while its scope meets
    /// this set. Mirrors the box's `restricted_now`. A policy whose timezone
    /// cannot be read was refused at load; if it still fails here, every
    /// client counts as blocked, which is how the lock behaved before.
    func restrictedClients(at instant: Date) -> Set<String> {
        guard let moment = try? localMoment(at: instant) else { return Set(clients.keys) }
        return Set(clients.keys.filter { effectiveMode(for: $0, at: moment) != .allow })
    }

    /// "changes in 2h 15m". Word for word the box's `format_countdown`: the
    /// two are compared as strings by shared/conformance/parity_sweep.py, so
    /// a difference in either the arithmetic or the wording is a failure.
    static func describeCountdown(_ minutes: Int?) -> String {
        guard let minutes else { return "no change scheduled" }
        let hours = minutes / 60
        let remainder = minutes % 60
        if hours > 0 && remainder > 0 { return "changes in \(hours)h \(remainder)m" }
        if hours > 0 { return "changes in \(hours)h" }
        return "changes in \(remainder)m"
    }

    /// Minutes until this client's mode changes, or nil if it does not within
    /// `horizonMinutes`.
    ///
    /// Brute force, one minute at a time, and deliberately the same shape as
    /// the box's `minutes_until_mode_change` — the two have to agree, and a
    /// cleverer scan over window edges would be a second algorithm to keep in
    /// step. Stepping real instants rather than doing minute arithmetic is
    /// what makes it right across a DST change, where a local day is 23 or 25
    /// hours long.
    ///
    /// The horizon matches the box's: two days. Past that the answer stops
    /// being useful and the cost stops being free.
    func minutesUntilModeChange(
        for clientKey: String,
        at instant: Date = Date(),
        horizonMinutes: Int = 2 * TimeOfDay.minutesPerDay
    ) throws -> Int? {
        let calendar = try localCalendar()
        let current = effectiveMode(
            for: clientKey, at: try localMoment(at: instant, using: calendar)
        )
        for offset in 1...horizonMinutes {
            let later = instant.addingTimeInterval(Double(offset) * 60)
            let mode = effectiveMode(
                for: clientKey, at: try localMoment(at: later, using: calendar)
            )
            if mode != current { return offset }
        }
        return nil
    }
}

public extension Window {
    /// Half-open: start included, end not, so back-to-back windows never both
    /// match the boundary minute.
    func isActive(at moment: LocalMoment) -> Bool {
        let minute = moment.minutesSinceMidnight
        let today = moment.weekday

        if !crossesMidnight {
            return days.contains(today) && startMinute <= minute && minute < endMinute
        }

        // Crossing midnight. Either we are in the evening half of a window that
        // started today, or the morning half of one that started yesterday.
        let startedToday = days.contains(today) && minute >= startMinute
        // The week wraps: Monday's "yesterday" is Sunday, not day -1.
        let yesterday = (today + 6) % 7
        let startedYesterday = days.contains(yesterday) && minute < endMinute
        return startedToday || startedYesterday
    }
}
