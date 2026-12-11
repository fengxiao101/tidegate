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
}
