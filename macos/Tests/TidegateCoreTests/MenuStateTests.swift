import Foundation
import XCTest
@testable import TidegateCore

final class MenuStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func status(
        _ phase: ServiceStatus.Phase,
        requestID: UUID? = nil,
        age: TimeInterval = 1
    ) -> ServiceStatus {
        ServiceStatus(
            phase: phase,
            effectiveMode: phase == .available ? .allow : .blockAll,
            quickPauseActive: phase == .quickPause,
            quickPauseEndsAt: nil,
            requestID: requestID,
            verified: phase != .problem,
            detail: "detail from the service",
            updatedAt: now.addingTimeInterval(-age)
        )
    }

    private func derive(
        _ status: ServiceStatus?,
        pending: UnconfirmedRequest? = nil,
        at instant: Date? = nil
    ) -> MenuState {
        MenuState.derive(status: status, pending: pending, now: instant ?? now)
    }

    func testNoStatusFileMeansSetup() {
        XCTAssertEqual(derive(nil), .needsSetup)
    }

    /// An install without a status file (0.1.0, or a dead service) must not
    /// offer Set Up, which would replace its policy.
    func testAnInstalledButSilentServiceIsNotASetupPrompt() {
        guard case .notResponding = MenuState.derive(
            status: nil, installed: true, pending: nil, now: now
        ) else { return XCTFail("Set Up would overwrite an existing install") }
    }

    func testAnUnreadableStatusIsAProblemNotSetup() {
        guard case .problem = MenuState.derive(
            status: nil, readError: "corrupt", installed: true, pending: nil, now: now
        ) else { return XCTFail("a corrupt status must not read as 'not set up'") }
    }

    func testAStatusFromTheFutureIsNotTrusted() {
        guard case .notResponding = derive(status(.quickPause, age: -3600)) else {
            return XCTFail("a clock set back must not freeze the menu on 'paused'")
        }
    }

    func testPhasesMapOneToOne() {
        XCTAssertEqual(derive(status(.available)), .available)
        XCTAssertEqual(derive(status(.quickPause)), .quickPause(endsAt: nil))
        XCTAssertEqual(derive(status(.scheduledOrLocked)), .scheduledOrLocked)
        XCTAssertEqual(derive(status(.problem)), .problem("detail from the service"))
    }

    func testAnUnconfirmedRequestShowsProgressThenStopsPretending() {
        let pending = UnconfirmedRequest(id: UUID(), pausing: true, sentAt: now)
        let before = status(.available, requestID: UUID())

        XCTAssertEqual(derive(before, pending: pending, at: now.addingTimeInterval(9)),
                       .pausing)
        guard case .notResponding = derive(
            before, pending: pending, at: now.addingTimeInterval(11)
        ) else {
            return XCTFail("Pausing… must not spin forever")
        }
    }

    func testAConfirmedRequestShowsWhatTheServiceReports() {
        let pending = UnconfirmedRequest(id: UUID(), pausing: true, sentAt: now)
        // Confirmed, but the service found a problem: show the problem, not
        // the paused state the user asked for.
        let confirmed = status(.problem, requestID: pending.id)
        XCTAssertEqual(derive(confirmed, pending: pending),
                       .problem("detail from the service"))
    }

    func testAResumeIsLabelledAsOne() {
        let pending = UnconfirmedRequest(id: UUID(), pausing: false, sentAt: now)
        XCTAssertEqual(derive(status(.quickPause), pending: pending), .resuming)
    }

    func testASilentServiceIsNotTrusted() {
        guard case .notResponding = derive(status(.quickPause, age: 91)) else {
            return XCTFail("a stale 'paused' must not be shown as paused")
        }
        XCTAssertEqual(derive(status(.quickPause, age: 89)), .quickPause(endsAt: nil))
    }
}
