// ClockWatch — noticing that someone moved the clock.
//
// The schedule is wall-clock by definition: "block from 09:00" means whatever
// this Mac thinks 09:00 is. So turning off network time and winding the clock
// past a window skips it, and no amount of pf can prevent that. What we can do
// is make it visible, which is this project's answer for everything it cannot
// prevent (docs/02, the box's audit ledger).
//
// CLOCK_MONOTONIC_RAW is the second opinion: it counts since boot, keeps
// counting through sleep (unlike CLOCK_UPTIME_RAW — verified in
// clock_gettime(3) on this machine, docs/01 §clocks), and cannot be set. If
// the wall clock moves further than it did, the difference was not time
// passing.
//
// GOTCHA: that man page says this clock "should not be compared to other
// system time sources", because frequency adjustments make the rates differ
// slightly. Over one tick that is microseconds, which is why the tolerance
// below is minutes — we are looking for someone winding the clock, not
// measuring drift.

import Darwin
import Foundation

public enum ClockWatch {
    public struct Reading: Sendable, Equatable {
        public let wall: Date
        /// Nanoseconds since boot, sleep included. Not settable.
        public let continuousNanoseconds: UInt64
    }

    /// Two minutes. NTP corrects in milliseconds, so anything this large was
    /// someone or something setting the clock — but a first boot with a dead
    /// battery legitimately jumps years, which is why this logs rather than
    /// changes what we enforce.
    public static let toleranceSeconds = 120.0

    public static func reading(now: Date = Date()) -> Reading {
        Reading(
            wall: now,
            continuousNanoseconds: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        )
    }

    /// Seconds the wall clock moved that real elapsed time does not account
    /// for. Positive means the clock jumped forward.
    public static func unexplainedSeconds(from earlier: Reading, to later: Reading) -> Double {
        let wallSeconds = later.wall.timeIntervalSince(earlier.wall)
        let realSeconds =
            Double(later.continuousNanoseconds &- earlier.continuousNanoseconds) / 1_000_000_000
        return wallSeconds - realSeconds
    }

    /// A line for the log, or nil when the two clocks agree.
    public static func complaint(from earlier: Reading, to later: Reading) -> String? {
        let drift = unexplainedSeconds(from: earlier, to: later)
        guard abs(drift) > toleranceSeconds else { return nil }
        let minutes = Int((abs(drift) / 60).rounded())
        let direction = drift > 0 ? "forward" : "backward"
        return "the clock moved \(direction) by about \(minutes) min more than "
            + "time actually passed. The schedule follows this clock, so a jump "
            + "\(direction) \(drift > 0 ? "skips part of a window" : "repeats one"). "
            + "Check that automatic time is on: "
            + "sudo systemsetup -getusingnetworktime"
    }
}

public extension Date {
    /// Seconds since `earlier`, for a timer that expires or refreshes
    /// something: a cache, a held rule, a slow read, a back-off. A clock set
    /// back reads as long ago, so the work is due now instead of frozen for
    /// the length of the step (docs/09 G19).
    ///
    /// WATCH OUT: never for a wait that EARNS something (an app learned after
    /// five seconds in front): there a clock set back must not count as time
    /// served, and plain `timeIntervalSince` already reads it as negative.
    func secondsForExpiry(since earlier: Date) -> TimeInterval {
        let elapsed = timeIntervalSince(earlier)
        return elapsed < 0 ? .infinity : elapsed
    }
}
