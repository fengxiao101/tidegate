import XCTest
@testable import TidegateCore

private final class FakeSensors: GateSensors, @unchecked Sendable {
    var idle: Double? = 0
    var watching = false
    var routerAddress: String? = "80:02:9c:66:9e:ee"
    var current = GateSettings(enabled: true, trustedNetworks: [NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK")])
    var attentionReads = 0
    var resolverList = ["192.168.1.1"]
    var report: UserState?
    var locked = false
    func systemScreenLocked() -> Bool { locked }

    func resolvers() -> [String] { resolverList }
    func userState() -> UserState? { report }
    func idleSeconds() -> Double? { idle }
    func attention() -> Bool { attentionReads += 1; return watching }
    func network() -> NetworkFingerprint? { routerAddress.map { NetworkFingerprint(router: $0, security: "WPA2_PSK") } }
    func settings() -> GateSettings { current }
}

private final class FakeGate: GateSwitch, @unchecked Sendable {
    var open: Bool?
    var trusted: Bool?
    var writes = 0
    var fail = false

    func setGate(open: Bool) throws {
        if fail { throw PfctlError("pfctl: busy") }
        self.open = open; writes += 1
    }
    func setLocalNetwork(trusted: Bool) throws { self.trusted = trusted }
    var resolvers: [String]?
    func setResolvers(_ addresses: [String]) throws { resolvers = addresses }
}

final class GateControllerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func make() -> (GateController, FakeSensors, FakeGate) {
        let sensors = FakeSensors(), gate = FakeGate()
        return (GateController(sensors: sensors, gate: gate), sensors, gate)
    }

    func testAClockSetBackStillRereadsTheSettings() {
        // G19: the slow reads (settings, network) were frozen for as long
        // as the clock had been set back, so turning the gate off or
        // trusting a network did nothing for that long.
        let (controller, sensors, gate) = make()
        controller.step(now: start)
        XCTAssertEqual(gate.trusted, true)
        sensors.routerAddress = "de:ad:be:ef:00:01"
        controller.step(now: start.addingTimeInterval(-3600))
        XCTAssertEqual(gate.trusted, false, "the new network is read at once")
    }

    func testOpenWhileYouAreHereClosedWhenYouLeave() {
        let (controller, sensors, gate) = make()
        controller.step(now: start)
        XCTAssertEqual(gate.open, true)
        sensors.idle = PresenceRule.idleTimeoutSeconds + 1
        controller.step(now: start.addingTimeInterval(3))
        XCTAssertEqual(gate.open, false)
    }

    func testALockedScreenTheSystemReportsClosesTheGateWithoutTheMenuApp() {
        // Malware running as the user can stop the menu app; root reads the
        // lock itself (review, 2026-12-15).
        let (controller, sensors, gate) = make()
        sensors.watching = true
        sensors.locked = true
        controller.step(now: start)
        XCTAssertEqual(gate.open, false)
        XCTAssertEqual(controller.state.presence, .away)
    }

    func testTheGateRemembersWhenYouLeft() {
        let (controller, sensors, _) = make()
        controller.step(now: start)
        XCTAssertNil(controller.state.awaySince)
        sensors.idle = PresenceRule.idleTimeoutSeconds + 1
        controller.step(now: start.addingTimeInterval(3))
        let left = controller.state.awaySince
        XCTAssertNotNil(left)
        controller.step(now: start.addingTimeInterval(9))
        XCTAssertEqual(controller.state.awaySince, left, "when you left, not the latest step")
        sensors.idle = 0
        controller.step(now: start.addingTimeInterval(12))
        XCTAssertNil(controller.state.awaySince)
    }

    func testStrictStaysClosedWhileYouAreHere() {
        let (controller, sensors, gate) = make()
        sensors.current.strictWhilePresent = true
        controller.step(now: start)
        XCTAssertEqual(gate.open, false, "servers open one by one instead (AwayOpener)")
        XCTAssertEqual(controller.state.presence, .present)
        XCTAssertTrue(controller.state.strict)
        sensors.current.strictWhilePresent = false
        controller.step(now: start.addingTimeInterval(GateController.slowReadSeconds))
        XCTAssertEqual(gate.open, true, "turning strict off opens within a slow read")
    }

    func testTheFirstKeyPressOpensOnTheVeryNextStep() {
        // The click that follows a hand moving must find the gate open.
        let (controller, sensors, gate) = make()
        sensors.idle = 3600
        controller.step(now: start)
        XCTAssertEqual(gate.open, false)
        sensors.idle = 0.05
        controller.step(now: start.addingTimeInterval(GateController.pollSeconds))
        XCTAssertEqual(gate.open, true, "opening must not wait for the slow 2 s reads")
    }

    func testWatchingAFilmKeepsItOpen() {
        let (controller, sensors, gate) = make()
        sensors.idle = 3600
        sensors.watching = true
        controller.step(now: start)
        XCTAssertEqual(gate.open, true)
    }

    func testAFilmNeverBlinksClosedWhenIdleTimeCrossesTheTimeout() {
        let (controller, sensors, gate) = make()
        sensors.watching = true
        sensors.idle = PresenceRule.idleTimeoutSeconds - 0.05
        controller.step(now: start)
        // 0.1 s later, between slow reads, idle time crosses the timeout.
        sensors.idle = PresenceRule.idleTimeoutSeconds + 0.05
        controller.step(now: start.addingTimeInterval(0.1))
        XCTAssertEqual(gate.open, true, "the next video segment would stall")
        XCTAssertEqual(gate.writes, 1, "and it never closed in between")
    }

    func testLockingTheScreenClosesAtOnce() {
        let (controller, sensors, gate) = make()
        controller.step(now: start)
        XCTAssertEqual(gate.open, true)
        sensors.report = UserState(screenLocked: true, reportedAt: start)
        controller.step(now: start.addingTimeInterval(0.1))
        XCTAssertEqual(gate.open, false, "not five minutes later")
    }

    func testACallWithoutADisplayAssertionStillCounts() {
        let (controller, sensors, gate) = make()
        sensors.idle = 3600
        sensors.report = UserState(microphoneOrCamera: true, reportedAt: start)
        controller.step(now: start)
        XCTAssertEqual(gate.open, true)
    }

    func testAStaleReportIsIgnored() {
        // The app quit with the screen "locked": idle time decides again.
        let (controller, sensors, gate) = make()
        sensors.report = UserState(screenLocked: true, reportedAt: start)
        controller.step(now: start.addingTimeInterval(UserState.staleAfterSeconds + 1))
        XCTAssertEqual(gate.open, true)
    }

    func testNameLookupsGoOnlyToTheSystemsResolvers() {
        let (controller, _, gate) = make()
        controller.step(now: start)
        XCTAssertEqual(gate.resolvers, ["192.168.1.1"])
    }

    func testUnknownResolversAllowLookupsAnywhereRatherThanBreakEveryName() {
        let (controller, sensors, gate) = make()
        sensors.resolverList = []
        controller.step(now: start)
        XCTAssertEqual(gate.resolvers, PfRuleset.gateOpenAddresses)
        XCTAssertTrue(controller.state.resolversUnknown, "and it says so")
    }

    func testTheAwayTestSwitchOnlyClosesAndExpiresByItself() {
        let (controller, sensors, gate) = make()
        sensors.current.forceAwayUntil = start.addingTimeInterval(60)
        controller.step(now: start)
        XCTAssertEqual(gate.open, false, "away while it lasts, though you are typing")
        controller.step(now: start.addingTimeInterval(61))
        XCTAssertEqual(gate.open, true, "and it ends on its own")
    }

    func testUnknownIdleTimeFailsClosed() {
        let (controller, sensors, gate) = make()
        sensors.idle = nil
        controller.step(now: start)
        XCTAssertEqual(gate.open, false)
    }

    func testTheLocalNetworkOpensOnlyOnATrustedRouter() {
        let (controller, sensors, gate) = make()
        controller.step(now: start)
        XCTAssertEqual(gate.trusted, true)
        sensors.routerAddress = "de:ad:be:ef:00:01"  // a café
        controller.step(now: start.addingTimeInterval(3))
        XCTAssertEqual(gate.trusted, false)
    }

    func testTurnedOffLeavesPfAlone() {
        // Off loads no gate rules, so the tables do not exist; writing to
        // them would fail ten times a second.
        let (controller, sensors, gate) = make()
        sensors.current.enabled = false
        controller.step(now: start)
        XCTAssertEqual(gate.writes, 0)
        sensors.current.enabled = true
        controller.step(now: start.addingTimeInterval(3))
        XCTAssertEqual(gate.open, true, "on again: written afresh")
    }

    func testPfIsTouchedOnlyOnChangeOrAfterAReload() {
        let (controller, _, gate) = make()
        controller.step(now: start)
        controller.step(now: start.addingTimeInterval(0.1))
        controller.step(now: start.addingTimeInterval(0.2))
        XCTAssertEqual(gate.writes, 1, "ten pfctl runs a second would be waste")
        controller.anchorWasReloaded()
        controller.step(now: start.addingTimeInterval(0.3))
        XCTAssertEqual(gate.writes, 2, "a reload may have emptied the table")
    }

    func testAFailedWriteIsRetriedAfterABackOff() {
        let (controller, _, gate) = make()
        gate.fail = true
        XCTAssertNotNil(controller.step(now: start))
        XCTAssertNil(controller.step(now: start.addingTimeInterval(0.1)), "not ten pfctl runs a second")
        gate.fail = false
        controller.step(now: start.addingTimeInterval(GateController.retrySeconds + 0.1))
        XCTAssertEqual(gate.open, true)
    }

    func testAttentionIsNotReadWhileYouAreTyping() {
        let (controller, sensors, _) = make()
        for i in 0..<50 { controller.step(now: start.addingTimeInterval(Double(i) * 0.1)) }
        XCTAssertEqual(sensors.attentionReads, 0, "signature checks every 0.1 s would cost real CPU")
    }
}
