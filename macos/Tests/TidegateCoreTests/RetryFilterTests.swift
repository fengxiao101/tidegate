import XCTest
@testable import TidegateCore

final class RetryFilterTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func refused(port: Int = 50000, named: Bool = true) -> AwayOpener.Outcome {
        AwayOpener.Outcome(
            attempt: BlockedAttempt(transport: .tcp, localAddress: "192.168.1.5", localPort: port,
                                    remoteAddress: "203.0.113.5", remotePort: 443),
            verdict: named ? GateVerdict(allowed: false, reason: .unknownProgram) : nil
        )
    }

    func testARetryOfTheSameConnectionIsNotCountedAgain() {
        let filter = RetryFilter()
        XCTAssertEqual(filter.firstTries([refused()], now: start).count, 1)
        XCTAssertEqual(filter.firstTries([refused()], now: start.addingTimeInterval(3)).count, 0)
        // A new connection from the same program is a new try.
        XCTAssertEqual(filter.firstTries([refused(port: 50001)], now: start.addingTimeInterval(4)).count, 1)
    }

    func testTheSameConnectionCountsAgainOnceForgotten() {
        let filter = RetryFilter()
        _ = filter.firstTries([refused()], now: start)
        let later = start.addingTimeInterval(RetryFilter.rememberSeconds + 1)
        XCTAssertEqual(filter.firstTries([refused()], now: later).count, 1)
    }

    func testAnUnnamedTryIsPassedOnAndDoesNotHideALaterNamedOne() {
        let filter = RetryFilter()
        XCTAssertEqual(filter.firstTries([refused(named: false)], now: start).count, 1)
        XCTAssertEqual(filter.firstTries([refused()], now: start.addingTimeInterval(1)).count, 1)
    }
}
