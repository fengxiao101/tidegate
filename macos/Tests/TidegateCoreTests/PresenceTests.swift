import XCTest
@testable import TidegateCore

/// The cases come from a real `pmset -g assertions` on this Mac (2026-12-14):
/// Chrome's "Video Wake Lock", coreaudiod's audio-out, an Electron app's
/// all-day "Electron" sleep assertion.
final class PresenceTests: XCTestCase {
    private let chrome = Signer.developer(team: "EQHXZ8M8AV", identifier: "com.google.Chrome")
    private let electron = Signer.developer(team: "Q6L2SF6YDW", identifier: "com.anthropic.claudefordesktop")
    private let coreaudiod = Signer.apple(identifier: "com.apple.audio.coreaudiod")

    func testInputWithinTheTimeoutIsPresent() {
        XCTAssertEqual(PresenceRule.presence(idleSeconds: 299, attention: false, screenLocked: false), .present)
        XCTAssertEqual(PresenceRule.presence(idleSeconds: 301, attention: false, screenLocked: false), .away)
    }

    func testWatchingAVideoWithoutTouchingAnythingIsPresent() {
        let video = [Assertion(type: "NoDisplaySleepAssertion", holder: chrome)]
        XCTAssertTrue(PresenceRule.attention(video))
        XCTAssertEqual(PresenceRule.presence(idleSeconds: 3600, attention: true, screenLocked: false), .present,
                       "closing on someone mid-film is the breakage the product forbids")
    }

    func testListeningToMusicIsPresent() {
        let audio = [Assertion(type: "PreventUserIdleSystemSleep", holder: coreaudiod,
                               resources: ["audio-out", "BuiltInHeadphoneOutputDevice"])]
        XCTAssertTrue(PresenceRule.attention(audio))
    }

    func testAnAppKeepingTheSystemAwakeIsNotAttention() {
        // Held all day by an idle Electron app: counting it would keep a
        // Mac nobody is using open.
        XCTAssertFalse(PresenceRule.attention([Assertion(type: "NoIdleSleepAssertion", holder: electron)]))
    }

    func testCaffeinateAndUnsignedHoldersDoNotKeepTheGateOpen() {
        XCTAssertFalse(PresenceRule.attention([
            Assertion(type: "PreventUserIdleDisplaySleep", holder: .apple(identifier: "com.apple.caffeinate")),
            Assertion(type: "PreventUserIdleDisplaySleep", holder: .unvouched(identifier: "evil")),
            Assertion(type: "PreventUserIdleDisplaySleep", holder: nil),
        ]))
    }

    func testALockedScreenIsAwayWhateverElseIsGoingOn() {
        XCTAssertEqual(PresenceRule.presence(idleSeconds: 0, attention: true, screenLocked: true), .away)
    }
}
