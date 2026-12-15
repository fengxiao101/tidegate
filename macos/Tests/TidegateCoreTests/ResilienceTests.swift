// Tests for the parts that decide whether enforcement keeps happening:
// when the daemon wakes up, how far away the next window boundary really is,
// and what counts as a leak.
//
// The DST cases are the ones worth reading. They pass with wall-clock
// arithmetic and are an hour wrong, and the same cases exist in
// box/tests/test_schedule.py — the two layers have to agree.

import XCTest
@testable import TidegateCore

private func policy(
    timezone: String = "UTC",
    windows: [[String: Any]] = []
) throws -> Policy {
    try Policy.parse([
        "version": 1,
        "timezone": timezone,
        "clients": ["laptop": ["label": "MacBook", "mac": "11:22:33:44:55:66"]],
        "windows": windows,
    ])
}

/// A function, not a global: Swift 6 will not let a `[String: Any]` be a
/// shared global, and it is fresh per test anyway.
private func mondayNineToTwelve() -> [String: Any] {
    [
        "name": "monday morning", "mode": "block_all", "days": ["mon"],
        "start": "09:00", "end": "12:00", "clients": ["laptop"],
    ]
}

// MARK: - When to wake up

final class DaemonTickTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_633_910)  // Mon 08:58:30Z

    func testASlowTickDoesNotSleepThroughABoundary() {
        // Decided at 08:59:59.5 with the 09:00 boundary half a second away;
        // the tick's pfctl calls end at 09:00:01. Reasoning from the finish
        // time used to find the NEXT change and sleep a whole interval.
        let decidedAt = Date(timeIntervalSince1970: 1_796_634_000 - 0.5)
        let finished = decidedAt.addingTimeInterval(1.5)
        // At most the usual one-second pad past the boundary, never 30.
        XCTAssertLessThanOrEqual(
            DaemonTick.secondsToSleep(
                decidedAt: decidedAt, now: finished,
                minutesUntilChange: 1, deadlines: [], intervalSeconds: 30
            ),
            1
        )
    }

    func testAClockSetBackNeverMeansALongerSleep() {
        // G19: a clock set back an hour once meant sleeping an hour.
        XCTAssertLessThanOrEqual(
            DaemonTick.secondsToSleep(
                decidedAt: now, now: now.addingTimeInterval(-3600),
                minutesUntilChange: nil, deadlines: [], intervalSeconds: 30
            ),
            30
        )
    }

    func testAClockSetBackNeverMeansALongerPause() {
        XCTAssertEqual(DaemonTick.pauseBeforeTick(decidedAt: now, now: now.addingTimeInterval(-7200)),
                       DaemonTick.minimumSpacingSeconds, "two hours back: one second, not a crash")
        XCTAssertEqual(DaemonTick.pauseBeforeTick(decidedAt: now, now: now.addingTimeInterval(0.25)), 0.75)
        XCTAssertEqual(DaemonTick.pauseBeforeTick(decidedAt: now, now: now.addingTimeInterval(5)), 0)
    }

    func testADeadlineThatPassedDuringTheTickMeansDecideAgainNow() {
        let pauseEnds = now.addingTimeInterval(0.2)
        XCTAssertEqual(
            DaemonTick.secondsToSleep(
                decidedAt: now, now: now.addingTimeInterval(0.6),
                minutesUntilChange: nil, deadlines: [pauseEnds], intervalSeconds: 30
            ),
            0,
            "an expired pause must not linger for a whole interval"
        )
    }

    func testAFutureDeadlineWakesJustAfterIt() {
        XCTAssertEqual(
            DaemonTick.secondsToSleep(
                decidedAt: now, now: now,
                minutesUntilChange: nil, deadlines: [now.addingTimeInterval(12.3)],
                intervalSeconds: 30
            ),
            13
        )
    }

    func testADeadlineAlreadyPastAtDecisionTimeIsIgnored() {
        // Decided after it ran out, so this tick already applied its end;
        // counting it again would spin.
        XCTAssertEqual(
            DaemonTick.secondsToSleep(
                decidedAt: now, now: now,
                minutesUntilChange: nil, deadlines: [now.addingTimeInterval(-5)],
                intervalSeconds: 30
            ),
            30
        )
    }

    func testNoChangeComingMeansTheOrdinaryInterval() {
        XCTAssertEqual(
            DaemonTick.secondsUntilNextWake(
                now: now, minutesUntilChange: nil, intervalSeconds: 30
            ),
            30
        )
    }

    func testItLandsJustAfterTheBoundaryNotAWholeMinuteLate() {
        // 08:58:30 with a 09:00 boundary: the scan reports 2 (the first whole
        // minute at which the mode differs), but the boundary itself is 90
        // seconds away. Sleeping 2 minutes would apply the block 30 seconds
        // late, every single day.
        XCTAssertEqual(
            DaemonTick.secondsUntilNextWake(
                now: now, minutesUntilChange: 2, intervalSeconds: 300
            ),
            91
        )
    }

    func testABoundaryBeyondTheIntervalDoesNotExtendTheInterval() {
        // The interval is not only about the schedule: each tick also
        // re-enables pf and repairs the anchor.
        XCTAssertEqual(
            DaemonTick.secondsUntilNextWake(
                now: now, minutesUntilChange: 600, intervalSeconds: 30
            ),
            30
        )
    }

    func testItNeverReturnsZero() {
        // A zero wait is a spin loop holding a pfctl lock.
        for minutes in 1...5 {
            XCTAssertGreaterThanOrEqual(
                DaemonTick.secondsUntilNextWake(
                    now: now, minutesUntilChange: minutes, intervalSeconds: 1
                ),
                1
            )
        }
    }
}

// MARK: - How far away the next change is

final class NextModeChangeTests: XCTestCase {
    func testItFindsTheStartOfAWindow() throws {
        let subject = try policy(windows: [mondayNineToTwelve()])
        // Mon 08:58:30Z: the first differing whole minute is +2 (09:00:30).
        let answer = try subject.minutesUntilModeChange(
            for: "laptop", at: Date(timeIntervalSince1970: 1_796_633_910)
        )
        XCTAssertEqual(answer, 2)
    }

    func testItFindsTheEndOfAWindow() throws {
        let subject = try policy(windows: [mondayNineToTwelve()])
        // Mon 10:00Z, window ends at 12:00. Half-open, so 12:00 is already out.
        let answer = try subject.minutesUntilModeChange(
            for: "laptop", at: Date(timeIntervalSince1970: 1_796_637_600)
        )
        XCTAssertEqual(answer, 120)
    }

    func testNothingWithinTheHorizonIsNil() throws {
        let subject = try policy(windows: [mondayNineToTwelve()])
        // Tuesday 10:00Z. The next Monday is six days off, past the two-day
        // horizon, and nil must mean "nothing scheduled", not "right now".
        let answer = try subject.minutesUntilModeChange(
            for: "laptop", at: Date(timeIntervalSince1970: 1_796_724_000)
        )
        XCTAssertNil(answer)
    }

    func testAnEmptyPolicyNeverChanges() throws {
        XCTAssertNil(
            try policy().minutesUntilModeChange(for: "laptop", at: Date())
        )
    }

    // MARK: DST

    /// Sunday 2027-03-14 00:00 in New York. That Sunday is 23 hours long:
    /// 02:00 becomes 03:00.
    private let sundayBeforeSpringForward = Date(timeIntervalSince1970: 1_805_000_400)

    func testTheFixtureReallyStraddlesTheGap() throws {
        // Guards the test below: if this stopped crossing a DST change it
        // would still pass and prove nothing.
        let subject = try policy(timezone: "America/New_York")
        let sunday = try subject.localMoment(at: sundayBeforeSpringForward)
        XCTAssertEqual(sunday.weekday, 6, "expected Sunday")
        XCTAssertEqual(sunday.minutesSinceMidnight, 0)
        // 32 hours later is Monday 09:00 local, not 33.
        let monday = try subject.localMoment(
            at: sundayBeforeSpringForward.addingTimeInterval(32 * 3600)
        )
        XCTAssertEqual(monday.weekday, 0)
        XCTAssertEqual(monday.minutesSinceMidnight, 9 * 60)
    }

    func testTheCountdownIsRealMinutesNotClockFaceMinutes() throws {
        let subject = try policy(
            timezone: "America/New_York", windows: [mondayNineToTwelve()]
        )
        // 32 hours, not the 33 the wall clock shows. The box's
        // minutes_until_mode_change must say the same.
        XCTAssertEqual(
            try subject.minutesUntilModeChange(
                for: "laptop", at: sundayBeforeSpringForward
            ),
            32 * 60
        )
    }
}

// MARK: - What counts as a leak

final class LeakJudgementTests: XCTestCase {
    private let target = ProbeTarget(host: "1.1.1.1", port: 443, label: "Cloudflare")

    func testNothingReachableIsNoLeak() {
        XCTAssertTrue(
            SelfTest.leaks(
                during: [(target, false)],
                other: .unreachable(exitCode: 7),
                established: .silent
            ).isEmpty
        )
    }

    func testAnAlreadyOpenConnectionThatStillWorksIsALeak() {
        // The one a fresh-connection probe cannot see, and the first thing
        // anyone tries: keep the tab open.
        let leaks = SelfTest.leaks(
            during: [(target, false)],
            other: .unreachable(exitCode: 7),
            established: .responded(bytes: 120)
        )
        XCTAssertEqual(leaks, ["a connection opened before the block"])
    }

    func testAConnectionTheFarEndClosedIsNotEvidenceEitherWay() {
        // `block drop` discards silently, so blocking looks like silence.
        // A close means the peer hung up, which proves nothing — counting it
        // as a pass would be the quiet overstatement this project forbids.
        XCTAssertTrue(
            SelfTest.leaks(
                during: [(target, false)],
                other: .unreachable(exitCode: 7),
                established: .closed
            ).isEmpty
        )
    }

    func testEverySourceIsNamedSeparately() {
        let leaks = SelfTest.leaks(
            during: [(target, true)],
            other: .reachable,
            established: .responded(bytes: 1)
        )
        XCTAssertEqual(leaks.count, 3, "each failure mode has its own fix")
        XCTAssertTrue(leaks.contains("Cloudflare"))
        XCTAssertTrue(leaks.contains("another process (curl)"))
    }

    func testAnUnavailableExternalProbeIsNotCountedAsBlocked() {
        // "We could not check" and "it was blocked" are different claims.
        let leaks = SelfTest.leaks(
            during: [(target, false)],
            other: .unavailable("curl missing"),
            established: .failed("could not open")
        )
        XCTAssertTrue(leaks.isEmpty, "not a leak")
    }
}

// MARK: - Reading launchd's answer

final class LaunchdOutputTests: XCTestCase {
    func testAJobWithAPidIsRunning() {
        XCTAssertTrue(Launchctl.reportsPid(in: """
        system/tidegate.daemon = {
            active count = 1
            pid = 4812
            state = running
        }
        """))
    }

    func testAJobLaunchdIsHoldingButNotStartingIsNotRunning() {
        // What a Login Items switch looks like: loaded, never started.
        XCTAssertFalse(Launchctl.reportsPid(in: """
        system/tidegate.daemon = {
            active count = 0
            state = not running
            last exit code = 0
        }
        """))
    }
}

// MARK: - Noticing a moved clock

final class ClockWatchTests: XCTestCase {
    private func readings(
        wallSeconds: Double, realSeconds: Double
    ) -> (ClockWatch.Reading, ClockWatch.Reading) {
        let start = Date(timeIntervalSince1970: 1_796_633_910)
        let earlier = ClockWatch.Reading(wall: start, continuousNanoseconds: 1_000_000_000)
        let later = ClockWatch.Reading(
            wall: start.addingTimeInterval(wallSeconds),
            continuousNanoseconds: 1_000_000_000 + UInt64(realSeconds * 1_000_000_000)
        )
        return (earlier, later)
    }

    func testAnOrdinaryTickRaisesNothing() {
        let (earlier, later) = readings(wallSeconds: 30, realSeconds: 30)
        XCTAssertNil(ClockWatch.complaint(from: earlier, to: later))
    }

    func testSleepingForHoursIsNotAMovedClock() {
        // The clock we compare against keeps counting through sleep, so a
        // closed lid must not look like tampering. This is the whole reason
        // for using CLOCK_MONOTONIC_RAW over CLOCK_UPTIME_RAW.
        let (earlier, later) = readings(wallSeconds: 8 * 3600, realSeconds: 8 * 3600)
        XCTAssertNil(ClockWatch.complaint(from: earlier, to: later))
    }

    func testNtpSizedCorrectionsAreIgnored() {
        let (earlier, later) = readings(wallSeconds: 31, realSeconds: 30)
        XCTAssertNil(ClockWatch.complaint(from: earlier, to: later))
    }

    func testWindingTheClockPastAWindowIsReported() {
        // Two hours of wall clock in thirty seconds of real time: exactly how
        // you would skip a 09:00 window at 08:59.
        let (earlier, later) = readings(wallSeconds: 7230, realSeconds: 30)
        let complaint = ClockWatch.complaint(from: earlier, to: later)
        XCTAssertNotNil(complaint)
        XCTAssertTrue(complaint!.contains("forward"))
        XCTAssertTrue(complaint!.contains("120 min"))
    }

    func testWindingItBackwardsIsReportedToo() {
        // Backwards repeats a window rather than skipping one, which is the
        // safe direction — but it is still someone setting the clock.
        let (earlier, later) = readings(wallSeconds: -3600, realSeconds: 30)
        let complaint = ClockWatch.complaint(from: earlier, to: later)
        XCTAssertNotNil(complaint)
        XCTAssertTrue(complaint!.contains("backward"))
    }

    func testTheRealClockActuallyAdvances() {
        // Guards the reading itself: a constant would make every test above
        // pass while the daemon watched nothing.
        let first = ClockWatch.reading()
        var spin = 0
        for index in 0..<2_000_000 { spin = spin &+ index }
        XCTAssertGreaterThan(spin, 0)
        let second = ClockWatch.reading()
        XCTAssertGreaterThan(second.continuousNanoseconds, first.continuousNanoseconds)
    }
}
