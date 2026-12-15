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
        XCTAssertTrue(ruleLines(text).contains("pass out quick on lo0 all no state"))
    }

    /// A bare `pass` is `flags S/SA keep state`: it matches only a
    /// connection's opening packet, so a local server's replies (which also
    /// leave on lo0) hit the block. The VM measured exactly that: localhost
    /// unreachable during a quick pause. Every always-allowed rule must pass
    /// all packets, in every ruleset that blocks.
    func testLocalRulesPassEveryPacketNotJustConnectionOpeners() throws {
        let rulesets = [
            PfRuleset.build(policy: try policy(), mode: .blockAll),
            PfRuleset.buildQuickPause(policy: try policy()),
            PfRuleset.buildPanic(),
        ]
        for text in rulesets {
            let passes = ruleLines(text).filter { $0.hasPrefix("pass") }
            XCTAssertFalse(passes.isEmpty)
            for rule in passes {
                XCTAssertTrue(rule.hasSuffix(" no state"), "replies would be dropped: \(rule)")
            }
            XCTAssertNoThrow(try pfctl.check(text), text)
        }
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

    func testQuickPauseKeepsLocalNetworksAndBlocksPublicTraffic() throws {
        let text = PfRuleset.buildQuickPause(policy: try policy())
        let lines = ruleLines(text)
        XCTAssertTrue(lines.contains("pass out quick inet from any to 192.168.0.0/16 no state"))
        XCTAssertTrue(lines.contains("pass out quick inet6 from any to fc00::/7 no state"))
        XCTAssertEqual(lines.last, "block drop out quick all")
    }

    // MARK: - The on-demand gate

    func testTheGateParsesWithTheRealPfctl() throws {
        XCTAssertNoThrow(try pfctl.check(PfRuleset.buildGate(policy: try policy())))
        XCTAssertNoThrow(try pfctl.check(PfRuleset.buildGate(policy: try policy(exempt: ["203.0.113.7"]))))
    }

    func testTheGateBlocksBothWaysAndOpensOnlyThroughItsTable() throws {
        let lines = ruleLines(PfRuleset.buildGate(policy: try policy()))
        XCTAssertEqual(Array(lines.suffix(3)), [
            "pass out log quick from any to <tidegate_open> keep state",
            "block drop out log quick all",
            "block drop in log quick all",
        ], "logged, so the daemon hears who asked; and nothing starts from outside")
        XCTAssertTrue(lines.contains("anchor \"tidegate_away\""),
                      "single connections let through while closed, one rule each")
        XCTAssertFalse(lines.contains { $0.contains("<tidegate_away>") },
                       "no table of addresses: an address was open to every program")
        XCTAssertTrue(lines.contains("pass quick on lo0 all no state"),
                      "localhost in BOTH directions: inbound is blocked here")
        XCTAssertTrue(lines.contains("pass quick on { awdl0, llw0 } all no state"),
                      "AirDrop's own links, both ways, whoever is away")
        XCTAssertTrue(lines.contains("pass out quick to <tidegate_lan> no state"))
        XCTAssertTrue(lines.contains("pass in quick from <tidegate_lan> no state"))
        XCTAssertFalse(lines.contains { $0.contains("192.168.0.0/16") && !$0.contains("port 67") },
                       "the local network is open only through the trusted-network table")
    }

    func testEveryRuleHasADirectionUnlessItIsBoundToThisMacsOwnLinks() throws {
        // Review, 2026-12-15: "pass quick from <lan> to any" with no
        // direction matched the Mac's OWN packets (its address is local),
        // so a trusted network was open both ways, to everything.
        for line in ruleLines(PfRuleset.buildGate(policy: try policy())) where !line.hasPrefix("table") {
            let directed = line.contains(" out ") || line.contains(" in ")
            let ownLinks = line.contains(" on lo0 ") || line.contains(" on { awdl0, llw0 } ")
            let multicastOrICMP = line.contains("port 5353") || line.contains("ipv6-icmp")
            // The connection rules' sub-ruleset: each rule in it says "out".
            let subRuleset = line == "anchor \"\(PfRuleset.awayAnchor)\""
            XCTAssertTrue(directed || ownLinks || multicastOrICMP || subRuleset, "no direction: \(line)")
            XCTAssertFalse(line.contains("from <tidegate_lan>") && !line.contains(" in "),
                           "a source of <lan> matches this Mac's own packets: \(line)")
        }
    }

    func testDhcpCannotBeATunnelToTheInternet() throws {
        let dhcp = ruleLines(PfRuleset.buildGate(policy: try policy())).filter {
            $0.contains("port 67") || $0.contains("port 68") || $0.contains("port 546") || $0.contains("port 547")
        }
        XCTAssertFalse(dhcp.contains { $0.contains("to any port 67") || $0.contains("from any port 67") },
                       "a DHCP server anywhere is a UDP channel for any program on port 68: \(dhcp)")
        XCTAssertTrue(dhcp.allSatisfy { $0.contains(" out ") || $0.contains(" in ") })
    }

    func testLinkLocalNeighboursCannotStartConnectionsIn() throws {
        let lines = ruleLines(PfRuleset.buildGate(policy: try policy()))
        XCTAssertFalse(lines.contains { $0.contains("from fe80::/10 to any") || $0.contains("from 169.254.0.0/16 to any") },
                       "on café Wi-Fi a neighbour could reach every listening service")
        XCTAssertTrue(lines.contains("pass out quick inet6 to fe80::/10 keep state"))
    }

    func testNameLookupsGoOnlyToTheSystemResolversEvenWhileOpen() throws {
        let lines = ruleLines(PfRuleset.buildGate(policy: try policy()))
        let resolvers = try XCTUnwrap(lines.firstIndex(
            of: "pass out log quick proto { tcp, udp } from any to <tidegate_dns> port 53 keep state"))
        let elsewhere = try XCTUnwrap(lines.firstIndex(
            of: "block drop out log quick proto { tcp, udp } from any to any port 53"))
        let open = try XCTUnwrap(lines.firstIndex { $0.contains("<tidegate_open>") && $0.hasPrefix("pass") })
        XCTAssertLessThan(resolvers, elsewhere)
        XCTAssertLessThan(elsewhere, open,
                          "a resolver the attacker runs is a tunnel out, so the open table must not reach it")
        XCTAssertFalse(lines.contains { $0.hasPrefix("pass") && $0.contains("to any port 53") })
    }

    func testEveryConnectionTheGateDecidesIsLoggedOnce() throws {
        // The daily report sees only what pf logs. keep state makes that one
        // record per connection. Local plumbing and the trusted network are
        // not logged: they never reach the internet.
        let lines = ruleLines(PfRuleset.buildGate(policy: try policy(exempt: ["203.0.113.7"])))
        let decided = [
            "pass out log quick proto { tcp, udp } from any to <tidegate_dns> port 53 keep state",
            "block drop out log quick proto { tcp, udp } from any to any port 53",
            "pass out log quick inet from any to 203.0.113.7",
            "pass out log quick from any to <tidegate_open> keep state",
            "block drop out log quick all",
            "block drop in log quick all",
        ]
        for rule in decided { XCTAssertTrue(lines.contains(rule), "missing or unlogged: \(rule)") }
        XCTAssertFalse(lines.contains { $0.contains("17.0.0.0/8") },
                       "G14: Apple's network is the gate's to decide, not open to every program")
        XCTAssertFalse(lines.contains { $0.hasSuffix("no state") && $0.contains(" log ") },
                       "a stateless logged rule logs every packet")
    }

    func testTheRealPfctlPrintsTheRulesALiveListingShows() throws {
        // E4: the replaced-anchor check compares this with `pfctl -sr`.
        // Real pfctl, no root: one printed line per rule, tables left out,
        // and pf's own wording ("port = 68"), not ours.
        let pfctl = Pfctl(dryRun: true)
        let text = PfRuleset.buildGate(policy: try policy(exempt: ["203.0.113.7"]))
        let printed = try pfctl.normalized(text)
        XCTAssertFalse(printed.isEmpty)
        XCTAssertFalse(printed.contains { $0.hasPrefix("table ") }, "a live listing has no tables")
        XCTAssertTrue(printed.contains("block drop out log quick all"), printed.joined(separator: "\n"))
        XCTAssertNotEqual(printed, PfRuleset.ruleLines(text).filter { !$0.hasPrefix("table ") },
                          "pf rewords rules, which is why our own text is not compared")
    }

    func testAConnectionRuleIsExactAndParsesWithTheRealPfctl() throws {
        let tcp = OpenConnection(BlockedAttempt(transport: .tcp, localAddress: "192.168.1.126", localPort: 54458,
                                                remoteAddress: "93.184.216.34", remotePort: 443))
        let udp = OpenConnection(BlockedAttempt(transport: .udp, localAddress: "2001:db8::5", localPort: 50000,
                                                remoteAddress: "2001:db8::1", remotePort: 443))
        XCTAssertEqual(PfRuleset.connectionRule(tcp),
                       "pass out log quick inet proto tcp from 192.168.1.126 port 54458 to 93.184.216.34 port 443 keep state")
        XCTAssertEqual(PfRuleset.connectionRule(udp),
                       "pass out log quick inet6 proto udp from 2001:db8::5 port 50000 to 2001:db8::1 port 443 keep state")
        XCTAssertNoThrow(try pfctl.check([tcp, udp].map(PfRuleset.connectionRule).joined(separator: "\n") + "\n"))
        XCTAssertTrue([tcp, udp].map(PfRuleset.connectionRule).allSatisfy { $0.hasPrefix("pass out ") })
    }

    func testThePfLogNamesOfThisGateAreKnown() {
        XCTAssertTrue(PfRuleset.isOurs(ruleset: "tidegate"))
        XCTAssertTrue(PfRuleset.isOurs(ruleset: "tidegate_away"))
        XCTAssertFalse(PfRuleset.isOurs(ruleset: "com.apple"))
    }

    func testOpenConnectionsFinishWhenTheGateCloses() throws {
        // Only a rule that keeps state lets a connection outlive the table
        // emptying; a stateless pass would cut every open download.
        let opener = try XCTUnwrap(ruleLines(PfRuleset.buildGate(policy: try policy()))
            .first { $0.contains("<tidegate_open>") && $0.hasPrefix("pass") })
        XCTAssertTrue(opener.hasSuffix("keep state"))
    }

    func testTheGateIsNotACommitmentBlock() throws {
        // Otherwise Uninstall and the installer would refuse while it is on,
        // as they rightly do during a scheduled block.
        XCTAssertFalse(PfRuleset.blocks(PfRuleset.buildGate(policy: try policy())))
        XCTAssertTrue(PfRuleset.blocks(PfRuleset.build(policy: try policy(), mode: .blockAll)))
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
            ["pass out quick on lo0 all no state", "block drop out quick all"],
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

// MARK: - What keeps things working (docs/08 §6.6)

extension PfRulesetTests {
    func testVirtualMachinesPassOnlyOnTheirOwnBridges() throws {
        let vmRules = ruleLines(PfRuleset.buildGate(policy: try policy())).filter { $0.contains("<tidegate_vms>") && !$0.hasPrefix("table") }
        XCTAssertEqual(vmRules.count, 2, "\(vmRules)")
        // A packet on Wi-Fi claiming a VM's address must match nothing.
        XCTAssertTrue(vmRules.allSatisfy { $0.contains(" on { bridge100, bridge101, bridge102, bridge103 } ") },
                      "\(vmRules)")
    }

    func testRemoteAccessOpensOnlyItsTwoPortsAndOnlyThroughItsTable() throws {
        let lines = ruleLines(PfRuleset.buildGate(policy: try policy()))
        let remote = lines.filter { $0.contains("<tidegate_remote>") && !$0.hasPrefix("table") }
        XCTAssertEqual(remote, ["pass in log quick proto tcp from <tidegate_remote> to any port { 22, 5900 } keep state"])
        let remoteAt = try XCTUnwrap(lines.firstIndex(of: remote[0]))
        let blockIn = try XCTUnwrap(lines.firstIndex(of: "block drop in log quick all"))
        XCTAssertLessThan(remoteAt, blockIn, "quick: it must come before the incoming block")
    }

    func testTheLeasesOwnDhcpServerIsReachable() throws {
        let dhcp = ruleLines(PfRuleset.buildGate(policy: try policy())).filter { $0.contains("port 67") }
        XCTAssertTrue(dhcp.allSatisfy { $0.contains("<tidegate_dhcp>") }, "a modem with a public DHCP server (G13): \(dhcp)")
    }

    func testEveryTableTheControllerWritesIsDeclared() throws {
        let lines = ruleLines(PfRuleset.buildGate(policy: try policy()))
        for table in GateController.State().tables {
            XCTAssertTrue(lines.contains("table <\(table.name)> persist"), "pf would refuse to fill <\(table.name)>")
        }
    }
}
