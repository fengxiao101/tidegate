// The /etc/pf.conf edit is the riskiest change the installer makes. These pin
// the property the uninstaller promises: what it removes is exactly what the
// installer added, byte for byte.
import XCTest
@testable import TidegateCore

final class PfConfTests: XCTestCase {
    private let anchorFile = "/etc/pf.anchors/tidegate"

    func testTheRealPfConfOnThisMacRoundTripsExactly() throws {
        // Apple's own file, whatever this macOS version ships. If it already
        // has our lines (this Mac was installed on), strip them first.
        let real = PfConf.removing(from: try String(contentsOfFile: "/etc/pf.conf", encoding: .utf8))
        let added = PfConf.adding(to: real, anchorFile: anchorFile)
        XCTAssertNotEqual(added, real, "premise: something was added")
        XCTAssertEqual(PfConf.removing(from: added), real)
    }

    func testBothLinesAreAddedAndActive() {
        let added = PfConf.adding(to: "scrub-anchor \"com.apple/*\"\n", anchorFile: anchorFile)
        XCTAssertTrue(added.contains("\nanchor \"tidegate\"\n"))
        XCTAssertTrue(added.contains("\nload anchor \"tidegate\" from \"\(anchorFile)\"\n"))
    }

    func testAddingTwiceAddsNothingTheSecondTime() {
        let once = PfConf.adding(to: "x\n", anchorFile: anchorFile)
        XCTAssertEqual(PfConf.adding(to: once, anchorFile: anchorFile), once)
    }

    func testACommentedOutLineDoesNotCountAsPresent() {
        // The half-install a careless edit leaves: it looks right and
        // references nothing.
        let text = "# anchor \"tidegate\"\n# load anchor \"tidegate\" from \"/x\"\n"
        let added = PfConf.adding(to: text, anchorFile: anchorFile)
        XCTAssertTrue(added.contains("\nanchor \"tidegate\"\n"))
        XCTAssertEqual(PfConf.removing(from: added), text, "the user's comments are theirs")
    }

    func testOnlyTheMissingLineIsAdded() {
        let text = "anchor \"tidegate\"\n"
        let added = PfConf.adding(to: text, anchorFile: anchorFile)
        XCTAssertEqual(added.components(separatedBy: "anchor \"tidegate\"\n").count - 1, 1,
                       "the existing reference must not be duplicated")
        XCTAssertTrue(added.contains("load anchor"))
    }

    func testAFileWithoutAFinalNewlineIsNotGluedOnto() {
        let added = PfConf.adding(to: "pass all", anchorFile: anchorFile)
        XCTAssertTrue(added.hasPrefix("pass all\n"), "our marker must not join the last line")
        // The one documented asymmetry: the newline we had to add stays.
        XCTAssertEqual(PfConf.removing(from: added), "pass all\n")
    }

    func testOnlyALineThatStartsWithOurLoadLineCounts() {
        // Doctor read this as "reloaded at boot" while the installer read it
        // as missing. It loads nothing: the text is in a comment.
        let text = "anchor \"com.apple/*\" # load anchor \"tidegate\" from \"/etc/pf.anchors/tidegate\"\n"
        XCTAssertFalse(PfConf.loadsAnchorFile(text))
        XCTAssertFalse(PfConf.referencesAnchor(text))
        let added = PfConf.adding(to: text, anchorFile: "/etc/pf.anchors/tidegate")
        XCTAssertTrue(PfConf.loadsAnchorFile(added))
        XCTAssertTrue(PfConf.referencesAnchor(added))
    }

    func testAnUnrelatedBlankLineIsLeftAlone() {
        let text = "a\n\nb\n"
        XCTAssertEqual(PfConf.removing(from: text), text)
    }
}

/// The uninstaller once went ahead, unrecorded, after a flush emptied the
/// live anchor. Found by the second adversarial review.
final class BlockInForceTests: XCTestCase {
    let block = "block drop out quick all"

    func testAFlushedLiveAnchorDoesNotHideThePersistedBlock() {
        XCTAssertEqual(PfRuleset.blockInForce(persisted: block, live: ""), true)
    }

    func testEitherSourceBlockingIsABlock() {
        XCTAssertEqual(PfRuleset.blockInForce(persisted: nil, live: block), true)
        XCTAssertEqual(PfRuleset.blockInForce(persisted: block, live: nil), true)
    }

    func testNeitherBlockingIsNoBlock() {
        XCTAssertEqual(PfRuleset.blockInForce(persisted: "pass out quick all", live: ""), false)
    }

    func testUnreadableLiveRulesAndNoPersistedBlockIsUnknown() {
        XCTAssertNil(PfRuleset.blockInForce(persisted: nil, live: nil))
    }
}

/// Third adversarial review: the schedule, when it can be asked, outranks a
/// stale persisted file; the live rules still count either way.
final class BlockInForceAsksTheScheduleTests: XCTestCase {
    let block = "block drop out quick all"

    func testAStaleFileDoesNotBlockAnUninstallOutsideAWindow() {
        XCTAssertEqual(PfRuleset.blockInForce(persisted: block, live: "", decided: false), false)
    }

    func testTheScheduleSaysBlockEvenWithEverythingFlushed() {
        XCTAssertEqual(PfRuleset.blockInForce(persisted: "", live: "", decided: true), true)
    }

    func testLiveRulesBlockingIsABlockWhateverTheSchedule() {
        XCTAssertEqual(PfRuleset.blockInForce(persisted: nil, live: block, decided: false), true)
    }
}
