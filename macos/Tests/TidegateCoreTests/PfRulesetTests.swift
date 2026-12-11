// pf ruleset tests, validated by the real pfctl.
//
// `pfctl -n -f -` parse-checks without root, so unlike the Linux layer's
// nftables output these rules are not merely "written against the docs" —
// pf itself accepts them. That is the strongest claim available without a
// second machine to be blocked.
//
// What this still does NOT prove: that packets stop. Only a client-side probe
// with the rules loaded can show that, and loading needs root.

import XCTest
@testable import TidegateCore

private func policy(exempt: [String] = []) throws -> Policy {
    try Policy.parse([
        "version": 1,
        "timezone": "UTC",
        "clients": ["laptop": ["label": "MacBook", "mac": "11:22:33:44:55:66"]],
        "windows": [],
        "exempt_destinations": exempt,
    ])
}

/// The actual rules, as production defines them. Assertions about behaviour
/// belong here, not in the raw text — the headers talk *about* blocking, so a
/// naive `contains("block")` matches the prose.
private func ruleLines(_ text: String) -> [String] { PfRuleset.ruleLines(text) }

final class PfRulesetTests: XCTestCase {
    private var pfctl: Pfctl { Pfctl() }

    override func setUpWithError() throws {
        try XCTSkipUnless(pfctl.isAvailable, "pfctl not present")
    }

    // MARK: - The negative control, first

    func testPfctlActuallyRejectsBadRules() throws {
        // Without this, every test below could be passing because the check
        // silently never fails. Learned the hard way elsewhere in this repo.
        XCTAssertThrowsError(try pfctl.check("blork drop out quick\n")) { error in
            XCTAssertTrue(
                "\(error)".contains("syntax error"),
                "expected a syntax complaint, got \(error)"
            )
        }
        XCTAssertThrowsError(
            try pfctl.check("block drop out quick from any to 999.1.1.1\n")
        )
    }

    func testPfctlWarningOnStderrIsNotTreatedAsFailure() throws {
        // pfctl prints the -f warning even on success. If we keyed on stderr
        // instead of the exit code, this would throw.
        XCTAssertNoThrow(try pfctl.check("block drop out quick all\n"))
    }

    // MARK: - Every generated ruleset is accepted by pf

    func testEveryModeParses() throws {
        let subject = try policy()
        for mode in Mode.allCases {
            let text = PfRuleset.build(policy: subject, mode: mode)
            XCTAssertNoThrow(
                try pfctl.check(text),
                "pf rejected the ruleset for mode \(mode.rawValue):\n\(text)"
            )
        }
    }

    func testPanicRulesetParses() throws {
        XCTAssertNoThrow(try pfctl.check(PfRuleset.buildPanic()))
    }

    func testExemptionsParseForBothFamilies() throws {
        let subject = try policy(exempt: [
            "192.168.1.0/24", "10.0.0.0/8", "2001:db8::/32", "203.0.113.7",
        ])
        let text = PfRuleset.build(policy: subject, mode: .blockAll)
        XCTAssertNoThrow(try pfctl.check(text), text)
        XCTAssertTrue(text.contains("inet from any to 192.168.1.0/24"))
        XCTAssertTrue(text.contains("inet6 from any to 2001:db8::/32"))
    }

    // MARK: - What the rules have to say

    func testBlockAllBlocksOutboundAndKeepsLoopback() throws {
        let text = PfRuleset.build(policy: try policy(), mode: .blockAll)
        XCTAssertTrue(text.contains("block drop out quick all"))
        // Blocking loopback breaks apps unrelated to the internet, so this
        // rail is load-bearing, not a nicety.
        XCTAssertTrue(text.contains("pass out quick on lo0 all"))
    }

    func testTheBlockIsQuickAndIsTheLastRule() throws {
        // Both halves matter. Not quick, and a `pass` in an anchor evaluated
        // after ours is the last match and the packet leaves. Quick but not
        // last, and our own rails never get read.
        let lines = ruleLines(PfRuleset.build(policy: try policy(), mode: .blockAll))
        XCTAssertEqual(lines.last, "block drop out quick all")
        XCTAssertEqual(
            lines.filter { $0.hasPrefix("block") }.count, 1,
            "one block rule, and it is the final word"
        )
        XCTAssertTrue(
            lines.dropLast().allSatisfy { $0.hasPrefix("pass out quick") },
            "every rule before the block must be a quick exception: \(lines)"
        )
    }

    func testExemptionsAreReachedBeforeTheBlock() throws {
        let lines = ruleLines(
            PfRuleset.build(policy: try policy(exempt: ["203.0.113.7"]), mode: .blockAll)
        )
        let exemption = try XCTUnwrap(lines.firstIndex { $0.contains("203.0.113.7") })
        let block = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("block") })
        XCTAssertLessThan(exemption, block, "an exemption after the block is dead text")
    }

    func testAllowEmitsNoRulesAtAll() throws {
        let text = PfRuleset.build(policy: try policy(), mode: .allow)
        XCTAssertEqual(ruleLines(text), [], "allow must emit no rules")
        XCTAssertNoThrow(try pfctl.check(text))
    }

    func testSoftModeSaysItIsNotEnforcedRatherThanPretending() throws {
        let text = PfRuleset.build(policy: try policy(), mode: .soft)
        XCTAssertTrue(text.contains("NOT ENFORCED"))
        XCTAssertEqual(ruleLines(text), [], "soft cannot be expressed in pf")
    }

    func testPanicIgnoresPolicyExemptions() throws {
        // Fail-closed must not inherit holes from a policy we have just
        // admitted we cannot interpret.
        let text = PfRuleset.buildPanic()
        XCTAssertEqual(
            ruleLines(text),
            ["pass out quick on lo0 all", "block drop out quick all"],
            "fail-closed must be exactly block-everything-but-loopback"
        )
    }

    func testOutputIsDeterministic() throws {
        // `did the ruleset change?` is a text comparison, so unstable
        // ordering would make every tick look like a change and spam the
        // ledger.
        let subject = try policy(exempt: ["10.0.0.0/8", "192.168.1.0/24"])
        let first = PfRuleset.build(policy: subject, mode: .blockAll)
        let second = PfRuleset.build(policy: subject, mode: .blockAll)
        XCTAssertEqual(first, second)
    }

    func testRecoveryCommandIsInTheFile() throws {
        // If this ever strands the machine, the way out should be readable
        // from the rules themselves.
        let text = PfRuleset.build(policy: try policy(), mode: .blockAll)
        XCTAssertTrue(text.contains("pfctl -a tidegate -F rules"))
    }
}

final class PfAnchorReferenceTests: XCTestCase {
    /// The silent-unblock trap: rules in an unreferenced anchor are loaded and
    /// never evaluated. These test the detection, not pf itself.
    private func writeConfig(_ body: String) throws -> String {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pf.conf.\(UUID().uuidString)")
        try body.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    func testReferencePresentIsDetected() throws {
        let path = try writeConfig("""
        anchor "com.apple/*"
        anchor "tidegate"
        """)
        XCTAssertTrue(try Pfctl().configReferencesAnchor(path: path))
    }

    func testReferenceAbsentIsDetected() throws {
        let path = try writeConfig("""
        anchor "com.apple/*"
        """)
        XCTAssertFalse(try Pfctl().configReferencesAnchor(path: path))
    }

    func testCommentedOutReferenceDoesNotCount() throws {
        // The exact state an OS update or a careless edit leaves behind, and
        // the one that looks fine at a glance.
        let path = try writeConfig("""
        anchor "com.apple/*"
        # anchor "tidegate"
        """)
        XCTAssertFalse(try Pfctl().configReferencesAnchor(path: path))
    }

    func testThisMacsRealPfConfIsReadable() throws {
        // The reader against a real file. Says nothing about whether we are
        // installed here, which is why it asserts only that it can read it.
        guard FileManager.default.fileExists(atPath: InstallPaths.pfConf) else {
            throw XCTSkip("no /etc/pf.conf")
        }
        XCTAssertNoThrow(try Pfctl().configReferencesAnchor())
    }
}
