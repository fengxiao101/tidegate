import XCTest
@testable import TidegateCore

/// The program rules (R3–R6), case by case: what a person uses keeps
/// working, and the things the gate exists to stop are stopped. A failing
/// "keeps working" test is a visible breakage, which the product forbids.
/// Local plumbing, trusted networks, name lookups and incoming connections
/// are pf's, and tested against the real rules in PfRulesetTests.
final class GateTests: XCTestCase {
    // MARK: cast

    private let safari = Signer.apple(identifier: "com.apple.Safari")
    private let terminal = Signer.apple(identifier: "com.apple.Terminal")
    private let zoom = Signer.developer(team: "BJ4HAAB9B3", identifier: "us.zoom.xos")
    private let dropbox = Signer.developer(team: "G7HH3F8CAK", identifier: "com.getdropbox.dropbox")
    private let dropboxHelper = Signer.developer(team: "G7HH3F8CAK", identifier: "com.dropbox.DropboxMacUpdate")
    private let curl = Signer.apple(identifier: "com.apple.curl")
    private let xcodeDebugBuild = Signer.unvouched(identifier: "com.example.MyApp")
    private let malware = Signer.unvouched(identifier: "com.apple.Safari")  // a borrowed name
    private let softwareUpdate = Signer.apple(identifier: "com.apple.softwareupdated")

    private func knownApps(_ signers: Signer...) -> Set<String> {
        var known: Set<String> = []
        for signer in signers { Gate.remember(signer, in: &known) }
        return known
    }

    private func decide(
        app: Signer,
        process: Signer? = nil,
        startedByUser: Bool = false,
        systemService: Bool = false,
        to destination: Destination = .internet,
        present: Bool = true,
        frontmost: Signer? = nil,
        known: Set<String> = [],
        strict: Bool = false
    ) -> GateVerdict {
        let flow = Flow(app: Program(signer: app, startedByUser: startedByUser, isSystemService: systemService),
                        process: process.map { Program(signer: $0, isSystemService: systemService) },
                        destination: destination)
        let context = GateContext(
            presence: present ? .present : .away,
            frontmost: frontmost,
            knownApps: known,
            strictAway: strict
        )
        return Gate.decide(flow, context)
    }

    // MARK: keeps working (§5)

    func testBrowsingInTheAppYouAreUsing() {
        XCTAssertEqual(decide(app: safari, frontmost: safari).reason, .inUse)
        XCTAssertTrue(decide(app: safari, process: .apple(identifier: "com.apple.WebKit.Networking"),
                             frontmost: safari).allowed,
                      "WebKit fetching for Safari is Safari")
    }

    // MARK: Apple's network (G14)

    private let imagent = Signer.apple(identifier: "com.apple.imagent")   // Messages

    func testMacOSServicesReachApplesNetworkWhileAway() {
        XCTAssertEqual(decide(app: imagent, systemService: true, to: .appleNetwork, present: false).reason,
                       .appleService, "Messages and iCloud keep syncing while you are away")
    }

    func testOnlyMacOSServicesReachApplesNetwork() {
        XCTAssertFalse(decide(app: curl, to: .appleNetwork, present: false).allowed,
                       "curl is Apple-signed but a general tool: an iCloud upload by malware")
        XCTAssertFalse(decide(app: malware, systemService: true, to: .appleNetwork, present: false).allowed,
                       "an unsigned program is never a system service, whatever it claims")
        XCTAssertFalse(decide(app: imagent, systemService: true, to: .internet, present: false).allowed,
                       "a system service gets Apple's network, not the internet")
    }

    func testASystemServiceIsAppleSignedAndInTheSealedFolders() {
        let apple = Signer.apple(identifier: "com.apple.imagent")
        XCTAssertTrue(ProcessAttribution.isSystemService(
            apple, path: "/System/Library/PrivateFrameworks/IMCore.framework/imagent.app/Contents/MacOS/imagent"))
        XCTAssertTrue(ProcessAttribution.isSystemService(apple, path: "/usr/libexec/rapportd"))
        XCTAssertFalse(ProcessAttribution.isSystemService(curl, path: "/usr/bin/curl"))
        XCTAssertFalse(ProcessAttribution.isSystemService(
            zoom, path: "/System/Library/Fake/zoom"), "a path is only a claim without Apple's signature")
        XCTAssertFalse(ProcessAttribution.isSystemService(apple, path: nil), "process gone")
    }

    func testACallOrVideoInFront() {
        XCTAssertTrue(decide(app: zoom, frontmost: zoom).allowed)
    }

    func testMessagesAndSyncArriveWhileAway() {
        let known = knownApps(dropbox)
        XCTAssertEqual(decide(app: dropbox, present: false, known: known).reason, .knownApp)
        XCTAssertTrue(decide(app: dropboxHelper, present: false, known: known).allowed,
                      "an app's helper shares its signing team")
    }

    func testAppleEssentialsWhileAway() {
        XCTAssertEqual(decide(app: softwareUpdate, present: false).reason, .systemEssential)
        XCTAssertEqual(decide(app: .apple(identifier: "com.apple.apsd"), present: false).reason,
                       .systemEssential, "push is how messages and Find My reach a Mac")
    }

    func testABuildOrDownloadYouStartedKeepsGoingWhileYouAreAway() {
        XCTAssertEqual(decide(app: curl, startedByUser: true, present: false).reason, .userStarted)
    }

    func testOnlyTheAppInFrontIsInUseNotEverySignedApp() {
        // Strict, present, Safari in front: a signed app you have never used,
        // running behind it, gets nothing (a breakage check found no test
        // pinned this, 2026-12-15).
        let stranger = Signer.developer(team: "ZZZZZ99999", identifier: "com.example.never-opened")
        XCTAssertEqual(decide(app: stranger, frontmost: safari).reason, .unknownProgram)
        XCTAssertEqual(decide(app: safari, frontmost: safari).reason, .inUse)
    }

    func testUnsignedCodeInFrontWorksOnlyIfYouStartedIt() {
        // Any program can make itself frontmost for an instant, windowless.
        XCTAssertEqual(decide(app: xcodeDebugBuild, frontmost: xcodeDebugBuild).reason, .unknownProgram,
                       "being in front is not enough for unsigned code")
        XCTAssertEqual(decide(app: xcodeDebugBuild, startedByUser: true, frontmost: xcodeDebugBuild).reason,
                       .userStarted, "a build you ran from Xcode or Terminal still works")
    }

    func testUnknownProgramsNeverConnect() {
        XCTAssertEqual(decide(app: malware, frontmost: safari).reason, .unknownProgram,
                       "borrowing Safari's name does not make it Safari")
        XCTAssertEqual(decide(app: malware, present: false).reason, .unknownProgram)
    }

    func testGeneralToolsAreNotEssentialsJustBecauseAppleSignedThem() {
        XCTAssertEqual(decide(app: curl, present: false).reason, .unknownProgram,
                       "curl run by a LaunchAgent is how malware lives off the land")
    }

    func testUnsignedCodeIsNeverRememberedForBackgroundUse() {
        let known = knownApps(xcodeDebugBuild)
        XCTAssertTrue(known.isEmpty)
        XCTAssertFalse(decide(app: xcodeDebugBuild, present: true, frontmost: safari, known: known).allowed,
                       "in front it works; behind, unvouched code gets nothing")
    }

    func testTheFrontmostRuleNeedsYouToBeThere() {
        XCTAssertFalse(decide(app: .apple(identifier: "com.apple.Notes"), present: false,
                              frontmost: .apple(identifier: "com.apple.Notes")).allowed,
                       "an app left in front is not 'in use' once you have walked away")
    }

    func testStrictAwayHoldsBackKnownApps() {
        XCTAssertEqual(decide(app: dropbox, present: false, known: knownApps(dropbox), strict: true).reason,
                       .awayStrict)
    }
}

// MARK: - Well-known developers (docs/08 §6.6)

extension GateTests {
    func testAWellKnownDevelopersHelperSyncsWhileAwayBeforeItsAppIsOpened() {
        let googleUpdater = Signer.developer(team: "EQHXZ8M8AV", identifier: "com.google.GoogleUpdater")
        XCTAssertEqual(decide(app: googleUpdater, present: false).reason, .knownApp)
        XCTAssertEqual(decide(app: dropboxHelper, present: false).reason, .unknownProgram,
                       "any other developer still needs one of its apps opened first")
        XCTAssertEqual(decide(app: googleUpdater, present: false, strict: true).reason, .awayStrict,
                       "Strict-away holds them back like any app you use")
    }

    func testAWellKnownTeamCannotBeClaimedWithoutItsSignature() {
        // Unvouched code names itself; only a developer signature carries a team.
        XCTAssertEqual(decide(app: .unvouched(identifier: "EQHXZ8M8AV"), present: false).reason, .unknownProgram)
    }
}
