import XCTest
@testable import TidegateCore

final class StoppedProgramsTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let helper = Signer.developer(team: "G7HH3F8CAK", identifier: "com.dropbox.DropboxMacUpdate")
    private let agent = Signer.unvouched(identifier: "com.example.updater")

    private func outcome(_ signer: Signer, allowed: Bool, port: Int = 443) -> AwayOpener.Outcome {
        AwayOpener.Outcome(
            attempt: BlockedAttempt(transport: .tcp, localAddress: "192.168.1.5", localPort: 50000,
                                    remoteAddress: "203.0.113.5", remotePort: port),
            verdict: GateVerdict(allowed: allowed, reason: allowed ? .knownApp : .unknownProgram),
            parties: Parties(Program(signer: signer)), pid: 42
        )
    }

    private let path: (pid_t) -> String? = { _ in "/Applications/Dropbox.app/Contents/MacOS/Dropbox Helper" }

    func testApplesProgramsSayWhetherTheyAreGeneralToolsOrPartOfMacOS() {
        let geod = Signer.apple(identifier: "com.apple.geod")
        let curl = Signer.apple(identifier: "com.apple.curl")
        let list = StoppedPrograms(path: nil)
        list.note([outcome(geod, allowed: false)], wouldHave: false, now: start,
                  pathOf: { _ in "/usr/libexec/geod" })
        list.note([outcome(curl, allowed: false, port: 80)], wouldHave: false, now: start,
                  pathOf: { _ in "/usr/bin/curl" })
        XCTAssertEqual(list.entry(family: geod.family)?.generalTool, false, "one of macOS's services")
        XCTAssertEqual(list.entry(family: curl.family)?.generalTool, true, "a tool any script can run")
        // Its file unknown: neither claim is made.
        let unknown = StoppedPrograms(path: nil)
        unknown.note([outcome(geod, allowed: false)], wouldHave: false, now: start, pathOf: { _ in nil })
        XCTAssertNil(unknown.entry(family: geod.family)?.generalTool)
    }

    func testOnlyRefusalsAreListedOncePerProgram() {
        let list = StoppedPrograms(path: nil)
        list.note([outcome(helper, allowed: false), outcome(helper, allowed: false, port: 80),
                   outcome(agent, allowed: true)], wouldHave: false, now: start, pathOf: path)
        XCTAssertEqual(list.list.map(\.family), [helper.family])
        XCTAssertEqual(list.list.first?.count, 2)
        XCTAssertEqual(list.list.first?.lastServer, "203.0.113.5:80")
        XCTAssertEqual(list.list.first?.name, "Dropbox", "named as a person would")
        XCTAssertEqual(list.list.first?.allowable, true)
    }

    func testARealRefusalOutranksAWatchNote() {
        let list = StoppedPrograms(path: nil)
        list.note([outcome(agent, allowed: false)], wouldHave: true, now: start, pathOf: path)
        XCTAssertEqual(list.list.first?.wouldHave, true)
        list.note([outcome(agent, allowed: false)], wouldHave: false, now: start, pathOf: path)
        XCTAssertEqual(list.list.first?.wouldHave, false, "it was stopped for real now")
        XCTAssertEqual(list.list.first?.allowable, false)
    }

    func testOnlyDevelopersProgramsCanBeAllowed() {
        let list = StoppedPrograms(path: nil)
        let curl = Signer.apple(identifier: "com.apple.curl")
        list.note([outcome(curl, allowed: false), outcome(helper, allowed: false)], wouldHave: false,
                  now: start, pathOf: path)
        XCTAssertEqual(list.entry(family: curl.family)?.allowable, false, "Apple's general tools: how scripts live off the land")
        XCTAssertEqual(list.entry(family: helper.family)?.allowable, true)
    }

    func testTheListIsCappedAndForgetsTheStale() {
        let list = StoppedPrograms(path: nil)
        let many = (0..<(StoppedPrograms.maximum + 5)).map {
            outcome(.unvouched(identifier: "flood-\($0)"), allowed: false)
        }
        list.note(many, wouldHave: false, now: start, pathOf: path)
        XCTAssertEqual(list.list.count, StoppedPrograms.maximum, "a flood of unsigned programs cannot grow it")
        list.note([outcome(helper, allowed: false)], wouldHave: false,
                  now: start.addingTimeInterval(StoppedPrograms.forgetAfterSeconds + 1), pathOf: path)
        XCTAssertEqual(list.list.map(\.family), [helper.family], "the old ones were forgotten")
    }

    func testTheListSurvivesARestart() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("stopped-\(UUID()).json").path
        defer { try? FileManager.default.removeItem(atPath: file) }
        StoppedPrograms(path: file).note([outcome(helper, allowed: false)], wouldHave: true, now: start, pathOf: path)
        XCTAssertEqual(StoppedPrograms(path: file).list.map(\.family), [helper.family])
    }
}
