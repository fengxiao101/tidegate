// DaemonTick — when the scheduler loop should wake up next.
//
// A fixed interval is the obvious answer and the wrong one. At 30 seconds,
// every window starts up to 30 seconds late: half a minute of browsing at the
// top of every block, every day. It is also the kind of hole nobody notices,
// because it closes itself.
//
// So the loop waits for whichever comes first: the next interval, or the next
// mode change. The interval still matters on its own — each tick re-enables pf
// and repairs a de-referenced anchor, which has nothing to do with the
// schedule.

import Foundation

public enum DaemonTick {
    /// Floor between ticks woken by notifications. 1 s: a click still feels
    /// instant, and a flood of wake-ups cannot run pfctl in a tight loop.
    public static let minimumSpacingSeconds = 1.0

    /// How long to pause after a notification woke the loop: what is left
    /// of the spacing since the last decision. Never more than the spacing:
    /// a clock set back an hour once meant an hour's sleep, and more than 71
    /// minutes overflowed usleep's argument and crashed (docs/09 G19).
    public static func pauseBeforeTick(decidedAt: Date, now: Date) -> TimeInterval {
        let sinceDecision = max(0, now.timeIntervalSince(decidedAt))
        return max(0, minimumSpacingSeconds - sinceDecision)
    }

    public static func secondsUntilNextWake(
        now: Date,
        minutesUntilChange: Int?,
        intervalSeconds: Int
    ) -> Int {
        guard let minutes = minutesUntilChange else { return intervalSeconds }
        // The scan reports the first whole minute at which the mode differs,
        // so the change itself falls at the START of that minute, which can be
        // much sooner than `minutes` away. Truncating to the minute recovers
        // the real boundary: without it, a boundary 90 seconds off would be
        // slept through for 120.
        let candidate = now.timeIntervalSince1970 + Double(minutes * 60)
        let boundary = (candidate / 60).rounded(.down) * 60
        // Plus one second, to land just after the boundary rather than a hair
        // before it — waking early would apply the old mode and then wait a
        // whole interval to notice.
        let wait = Int((boundary - now.timeIntervalSince1970).rounded(.up)) + 1
        return max(1, min(intervalSeconds, wait))
    }

    /// Seconds to sleep after a tick, counted from `now` (when the tick's
    /// work finished) but reasoned from `decidedAt` (when the mode was
    /// decided). Mixing the two instants let a boundary that fell during a
    /// slow tick be skipped for a whole interval.
    ///
    /// `deadlines`: moments the decision changes by itself, such as a timed
    /// pause or an unlock running out. One that passed during the tick
    /// returns 0: decide again at once rather than sleep on stale rules.
    public static func secondsToSleep(
        decidedAt: Date,
        now: Date,
        minutesUntilChange: Int?,
        deadlines: [Date],
        intervalSeconds: Int
    ) -> Int {
        let fromDecision = secondsUntilNextWake(
            now: decidedAt,
            minutesUntilChange: minutesUntilChange,
            intervalSeconds: intervalSeconds
        )
        // A clock set back is no time passed: never a longer sleep than the
        // interval itself (docs/09 G19).
        let elapsed = Int(max(0, now.timeIntervalSince(decidedAt)).rounded(.down))
        var seconds = max(0, fromDecision - elapsed)
        for deadline in deadlines where deadline > decidedAt {
            let untilDeadline = deadline.timeIntervalSince(now)
            // +0 s past a future deadline would wake a hair early and decide
            // the old mode again; ceil lands just after it.
            seconds = min(seconds, max(0, Int(untilDeadline.rounded(.up))))
        }
        return seconds
    }
}
