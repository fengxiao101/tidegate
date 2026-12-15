import Foundation
import XCTest
@testable import TidegateCore

final class QuickPauseTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidegate-quick-pause-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRequestRoundTripsAndExpires() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let path = directory.appendingPathComponent("request.json").path
        let request = QuickPauseRequest(
            paused: true,
            endsAt: now.addingTimeInterval(60),
            now: now
        )

        try request.write(to: path)
        let loaded = try XCTUnwrap(QuickPauseRequest.read(from: path))

        XCTAssertEqual(loaded, request)
        XCTAssertTrue(loaded.isActive(at: now.addingTimeInterval(59)))
        XCTAssertFalse(loaded.isActive(at: now.addingTimeInterval(60)))
    }

    func testResumeRequestIsNeverActive() throws {
        let request = QuickPauseRequest(paused: false)
        XCTAssertFalse(request.isActive)
    }

    func testMissingRequestMeansNoQuickPause() throws {
        XCTAssertNil(try QuickPauseRequest.read(
            from: directory.appendingPathComponent("missing.json").path
        ))
    }

    func testMalformedAndOversizedRequestsAreRefused() throws {
        let malformed = directory.appendingPathComponent("malformed.json")
        try Data("not json".utf8).write(to: malformed)
        XCTAssertThrowsError(try QuickPauseRequest.read(from: malformed.path))

        let oversized = directory.appendingPathComponent("oversized.json")
        try Data(repeating: 0, count: 16_385).write(to: oversized)
        XCTAssertThrowsError(try QuickPauseRequest.read(from: oversized.path)) { error in
            XCTAssertTrue("\(error)".contains("16 KiB"))
        }
    }

    /// A named pipe would block an ordinary read forever, freezing the root
    /// daemon so a scheduled block never starts. Run off the test thread so a
    /// regression fails by timeout instead of hanging the suite.
    func testANamedPipeIsRefusedWithoutHanging() throws {
        let path = directory.appendingPathComponent("quick-pause.json").path
        XCTAssertEqual(mkfifo(path, 0o600), 0)

        let refused = expectation(description: "read returned")
        DispatchQueue.global().async {
            let result = Result { try QuickPauseRequest.read(from: path) }
            if case .success = result { XCTFail("a named pipe was accepted") }
            refused.fulfill()
        }
        wait(for: [refused], timeout: Fixtures.asyncDeadline)
    }

    func testLinksAreRefusedSoRootCannotBePointedElsewhere() throws {
        let real = directory.appendingPathComponent("real.json")
        try QuickPauseRequest(paused: true).write(to: real.path)

        let symlink = directory.appendingPathComponent("symlink.json")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: real)
        XCTAssertThrowsError(try QuickPauseRequest.read(from: symlink.path))

        let hardLink = directory.appendingPathComponent("hardlink.json")
        try FileManager.default.linkItem(at: real, to: hardLink)
        XCTAssertThrowsError(try QuickPauseRequest.read(from: hardLink.path)) { error in
            XCTAssertTrue("\(error)".contains("not a plain file"))
        }
    }

    /// The daemon sleeps on a semaphore with no run loop. A listener that
    /// needs one (CFNotificationCenter did) never fires there, and every click
    /// waits for the next 30 s tick.
    func testTheAppsNotificationWakesAListenerWithoutARunLoop() throws {
        let woke = DispatchSemaphore(value: 0)
        let listener = try XCTUnwrap(QuickPauseRequest.listen { woke.signal() })
        defer { listener.cancel() }

        QuickPauseRequest.notifyService()
        // Block this thread like the daemon does: no run loop turns here.
        XCTAssertEqual(woke.wait(timeout: .now() + Fixtures.asyncDeadline), .success)
    }

    // MARK: what a daemon tick reports to the menu

    private func applied(
        _ mode: Mode,
        committed: Bool = true,
        notEnforcing: String? = nil,
        byQuickPause: Bool = false
    ) -> Applied {
        Applied(mode: mode, ruleset: "", committed: committed, notEnforcing: notEnforcing,
                quickPauseApplied: byQuickPause)
    }

    func testAnEnforcedQuickPauseIsReportedAsVerified() {
        let request = QuickPauseRequest(paused: true)
        let status = ServiceStatus.after(
            tick: applied(.blockAll, byQuickPause: true), tickSummary: "block_all",
            request: request, requestError: nil
        )
        XCTAssertEqual(status.phase, .quickPause)
        XCTAssertTrue(status.verified)
        XCTAssertEqual(status.requestID, request.id,
                       "the app matches this id to stop showing Pausing…")
    }

    func testADryRunIsNeverVerified() {
        let status = ServiceStatus.after(
            tick: applied(.blockAll, committed: false), tickSummary: "block_all",
            request: QuickPauseRequest(paused: true), requestError: nil
        )
        XCTAssertEqual(status.phase, .problem)
        XCTAssertFalse(status.verified)
        XCTAssertTrue(status.detail.contains("Dry run"))
    }

    func testRulesThatPfIsNotFilteringAreAProblem() {
        let status = ServiceStatus.after(
            tick: applied(.blockAll, notEnforcing: "pf is disabled"),
            tickSummary: "block_all — NOT ENFORCING",
            request: QuickPauseRequest(paused: true), requestError: nil
        )
        XCTAssertEqual(status.phase, .problem)
        XCTAssertFalse(status.verified)
    }

    /// Paused at 8:55, then a block_all window starts at 9:00: the stricter
    /// schedule rules are loaded and Resume cannot lift them, so the menu
    /// must stop offering it.
    func testAScheduleThatStartsDuringAPauseTakesOverTheMenu() {
        let status = ServiceStatus.after(
            tick: applied(.blockAll, byQuickPause: false), tickSummary: "block_all",
            request: QuickPauseRequest(paused: true), requestError: nil
        )
        XCTAssertEqual(status.phase, .scheduledOrLocked)
    }

    func testAScheduledBlockIsNotMistakenForAQuickPause() {
        let resumed = QuickPauseRequest(paused: false)
        let status = ServiceStatus.after(
            tick: applied(.blockAll), tickSummary: "block_all",
            request: resumed, requestError: nil
        )
        XCTAssertEqual(status.phase, .scheduledOrLocked,
                       "the menu must not offer Resume for a block it cannot lift")
    }

    func testAnUnreadableRequestOrNoTickIsAProblem() {
        let badRequest = ServiceStatus.after(
            tick: applied(.allow), tickSummary: "allow",
            request: nil, requestError: "not a plain file"
        )
        XCTAssertEqual(badRequest.phase, .problem)
        XCTAssertTrue(badRequest.detail.contains("not a plain file"))

        let failedClosed = ServiceStatus.after(
            tick: nil, tickSummary: "FAILED CLOSED",
            request: nil, requestError: nil
        )
        XCTAssertEqual(failedClosed.phase, .problem)
    }

    func testServiceStatusRoundTripsForTheMenuApp() throws {
        let path = directory.appendingPathComponent("status.json").path
        let id = UUID()
        let status = ServiceStatus(
            phase: .quickPause,
            effectiveMode: .blockAll,
            quickPauseActive: true,
            quickPauseEndsAt: Date(timeIntervalSince1970: 1_800_000_100),
            requestID: id,
            verified: true,
            detail: "verified",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )

        try status.write(to: path)
        XCTAssertEqual(try ServiceStatus.read(from: path), status)
    }
}
