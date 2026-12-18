import Foundation
import XCTest
@testable import TidegateCore

/// "Check Tidegate…": what it says, and that it says it in plain words.
final class DiagnosticsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func status(_ phase: ServiceStatus.Phase, age: TimeInterval = 5, verified: Bool = true,
                        trusted: Bool = false) -> ServiceStatus {
        ServiceStatus(phase: phase, effectiveMode: phase == .available ? .allow : .blockAll,
                      quickPauseActive: phase == .quickPause, quickPauseEndsAt: nil, requestID: nil,
                      verified: verified, detail: "pf said no", updatedAt: now.addingTimeInterval(-age),
                      gate: phase == .gate ? .init(open: true, trustedNetwork: trusted) : nil)
    }

    private func checks(installed: Bool = true, _ status: ServiceStatus?, settings: GateSettings = GateSettings(),
                        pairing: Bool = false, login: Diagnostics.LoginItem = .on) -> [DiagnosticCheck] {
        Diagnostics.checks(.init(installed: installed, status: status, settings: settings,
                                 needsPairing: pairing, loginItem: login, now: now))
    }

    private func results(_ list: [DiagnosticCheck]) -> [String: DiagnosticCheck.Result] {
        Dictionary(uniqueKeysWithValues: list.map { ($0.title, $0.result) })
    }

    func testNotificationsTurnedOffAreNamedWithWhereToTurnThemOn() {
        let off = Diagnostics.checks(.init(installed: true, status: status(.gate), settings: GateSettings(),
                                           loginItem: .on, notifications: .off, now: now))
        let line = off.first { $0.title == "Notifications" }
        XCTAssertEqual(line?.result, .note)
        XCTAssertTrue(line?.detail.contains("System Settings, Notifications") == true)
        let on = Diagnostics.checks(.init(installed: true, status: status(.gate), settings: GateSettings(),
                                          loginItem: .on, notifications: .on, now: now))
        XCTAssertEqual(results(on)["Notifications"], .good)
        XCTAssertNil(results(checks(status(.gate)))["Notifications"], "not asked about: no line")
    }

    func testAHealthyGateIsAllGood() {
        let list = checks(status(.gate))
        XCTAssertTrue(list.allSatisfy { $0.result == .good }, "\(list)")
        XCTAssertEqual(list.map(\.title), ["Set up", "Background service", "Protection", "This network", "Open at login"])
    }

    func testNotSetUpSaysSoAndNothingElse() {
        let list = checks(installed: false, nil)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.result, .problem)
        XCTAssertTrue(list.first?.detail.contains("Set Up Tidegate") == true, "says what to do")
    }

    func testASilentServiceStopsTheListThere() {
        // Nothing the status file says can be believed once it is stale.
        for silent in [status(.gate, age: MenuState.staleAfter + 60), status(.gate, age: -3600)] {
            let list = checks(silent)
            XCTAssertEqual(results(list)["Background service"], .problem)
            XCTAssertNil(results(list)["Protection"], "a stale or future report proves nothing")
        }
        XCTAssertEqual(results(checks(nil))["Background service"], .problem, "never checked in")
    }

    func testAnUnverifiedGateIsAProblemNotGood() {
        XCTAssertEqual(results(checks(status(.gate, verified: false)))["Protection"], .problem)
        XCTAssertEqual(results(checks(status(.problem)))["Protection"], .problem)
    }

    func testWhatChangesProtectionIsANote() {
        var settings = GateSettings(enabled: true, strictWhilePresent: true)
        settings.remoteAccess = true
        settings.watchUntil = now.addingTimeInterval(86_400)
        settings.watchStarted = now.addingTimeInterval(-86_400)
        let found = results(checks(status(.gate), settings: settings, login: .off))
        XCTAssertEqual(found["Strict mode"], .note)
        XCTAssertEqual(found["Remote access"], .note)
        XCTAssertEqual(found["First week"], .note)
        XCTAssertEqual(found["Open at login"], .note)
        XCTAssertEqual(results(checks(status(.available)))["Protection"], .note, "off is a choice, not a fault")
    }

    func testAnUnpairedAppIsAProblem() {
        XCTAssertEqual(results(checks(status(.gate), pairing: true))["This copy of the app"], .problem)
    }

    func testNoJargon() {
        // For someone who has never heard of a firewall.
        let jargon = ["pf", "pfctl", "daemon", "XPC", "anchor", "launchd", "plist", "socket", "DNS", "SMAppService"]
        var settings = GateSettings(enabled: true, strictWhilePresent: true)
        settings.remoteAccess = true
        let everything = checks(status(.gate, verified: false), settings: settings, pairing: true, login: .needsApproval)
            + checks(nil) + checks(installed: false, nil) + checks(status(.quickPause))
        for check in everything {
            // The service's own detail is passed through, labelled for helpers.
            let plain = check.detail.components(separatedBy: " (For someone helping you:").first ?? ""
            let plainWords = Set((check.title + " " + plain).components(separatedBy: .alphanumerics.inverted))
            let found = jargon.filter { plainWords.contains($0) }
            XCTAssertEqual(found, [], "\(check.title): \(check.detail)")
        }
    }

    func testTheCopiedTextNamesEachResultInWords() {
        let text = Diagnostics.text(checks(status(.gate, verified: false)), at: now)
        XCTAssertTrue(text.contains("[Problem] Protection:"), text)
        XCTAssertTrue(text.contains("[OK] Set up:"), text)
    }

    // MARK: the end of a timed pause

    func testOnlyATimedPauseEndingByItselfIsAnnounced() {
        let timed = MenuState.quickPause(endsAt: now)
        let protected = MenuState.protected(open: true, trustedNetwork: false, blockedUnknown: 0)
        XCTAssertTrue(MenuState.pauseEndedOnItsOwn(from: timed, to: protected))
        XCTAssertTrue(MenuState.pauseEndedOnItsOwn(from: timed, to: .available))
        XCTAssertFalse(MenuState.pauseEndedOnItsOwn(from: timed, to: .resuming), "you lifted it yourself")
        XCTAssertFalse(MenuState.pauseEndedOnItsOwn(from: .quickPause(endsAt: nil), to: .available),
                       "an open-ended pause ends only when you resume")
        XCTAssertFalse(MenuState.pauseEndedOnItsOwn(from: timed, to: .notResponding("gone")),
                       "a silent service is not the pause ending")
        XCTAssertFalse(MenuState.pauseEndedOnItsOwn(from: protected, to: .available))
    }
}
