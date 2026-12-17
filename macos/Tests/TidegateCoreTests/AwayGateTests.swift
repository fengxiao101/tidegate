import Darwin
import XCTest
@testable import TidegateCore

/// Records the connection rules the opener loads, as pf would hold them.
private final class FakeAwayRules: AwayRules, @unchecked Sendable {
    var rules: [String] = []
    var refuse = false
    var loads = 0
    func loadConnections(_ rules: [String]) throws {
        loads += 1
        if refuse { throw PfctlError("pfctl: busy") }
        self.rules = rules
    }
    /// The servers some rule lets a connection through to.
    var servers: Set<String> {
        Set(rules.compactMap { $0.components(separatedBy: " to ").last?.components(separatedBy: " ").first })
    }
}

final class AwayGateTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let dropbox = Signer.developer(team: "G7HH3F8CAK", identifier: "com.getdropbox.dropbox")
    private let terminal = Signer.apple(identifier: "com.apple.Terminal")
    private let curl = Signer.apple(identifier: "com.apple.curl")
    private let agent = Signer.unvouched(identifier: "com.example.updater")

    private func known(_ signers: Signer...) -> Set<String> {
        var families: Set<String> = []
        signers.forEach { Gate.remember($0, in: &families) }
        return families
    }

    private func away(_ knownApps: Set<String>) -> GateContext {
        GateContext(presence: .away, knownApps: knownApps)
    }

    private func attempt(_ port: Int, to address: String = "162.125.1.1") -> BlockedAttempt {
        BlockedAttempt(transport: .tcp, localAddress: "192.168.1.126", localPort: port,
                       remoteAddress: address, remotePort: 443)
    }

    private func socket(_ pid: pid_t, _ port: Int, to address: String = "162.125.1.1") -> SocketEntry {
        SocketEntry(pid: pid, transport: .tcp, localPort: port, remoteAddress: address,
                    remotePort: 443, connecting: true)
    }

    // MARK: destinations

    func testDestinationsAreClassified() {
        XCTAssertEqual(Destination.of("127.0.0.1"), .loopback)
        XCTAssertEqual(Destination.of("169.254.1.2"), .linkLocal)
        XCTAssertEqual(Destination.of("192.168.1.20"), .localNetwork)
        XCTAssertEqual(Destination.of("172.31.0.1"), .localNetwork)
        XCTAssertEqual(Destination.of("172.32.0.1"), .internet, "only 172.16/12 is private")
        XCTAssertEqual(Destination.of("17.253.144.10"), .appleNetwork)
        XCTAssertEqual(Destination.of("fe80::1"), .linkLocal)
        XCTAssertEqual(Destination.of("fd00::5"), .localNetwork)
        XCTAssertEqual(Destination.of("2001:db8::1"), .internet)
        XCTAssertEqual(Destination.of("2620:149:a44::1"), .appleNetwork, "Apple's IPv6 block")
        XCTAssertEqual(Destination.of("2620:14a::1"), .internet, "only 2620:149::/32 is Apple's")
        XCTAssertEqual(Destination.of("2403:300:a30:f000::131"), .appleNetwork, "Apple's Asian IPv6 block")
        XCTAssertEqual(Destination.of("2a01:b740:a42::1"), .appleNetwork, "Apple's European IPv6 block")
        XCTAssertEqual(Destination.of("2403:301::1"), .internet, "only 2403:300::/32 is Apple's")
        XCTAssertEqual(Destination.of("2600:1417:1800:383::124e"), .internet, "Akamai, which Apple shares")
        XCTAssertEqual(Destination.of("::1"), .loopback)
    }

    // MARK: attribution

    func testAHelperIsJudgedAsTheAppResponsibleForIt() throws {
        let safari = Signer.apple(identifier: "com.apple.Safari")
        let webkit = Signer.apple(identifier: "com.apple.WebKit.Networking")
        let programs: [pid_t: Program] = [500: Program(signer: webkit), 400: Program(signer: safari)]
        let parties = ProcessAttribution.parties(pid: 500, responsible: { _ in 400 }, ancestry: { _ in [500] },
                                                 identify: { programs[$0] })
        XCTAssertEqual(parties, Parties(app: Program(signer: safari), process: Program(signer: webkit)))
        // While present in strict mode, Safari in front: its pages load.
        let context = GateContext(presence: .present, frontmost: safari)
        let flow = Flow(app: try XCTUnwrap(parties).app, process: parties?.process)
        XCTAssertEqual(Gate.decide(flow, context), GateVerdict(allowed: true, reason: .inUse))
    }

    func testWithNoResponsibleAppAProcessIsJudgedAsItself() {
        let own = Program(signer: agent)
        // launchd "responsible" means nobody is: launchd is not the app.
        let launchd = Program(signer: .apple(identifier: "com.apple.xpc.launchd"))
        let programs: [pid_t: Program] = [500: own, 1: launchd]
        for responsible: pid_t? in [nil, 500, 1] {
            XCTAssertEqual(ProcessAttribution.parties(pid: 500, responsible: { _ in responsible },
                                                      ancestry: { _ in [500] }, identify: { programs[$0] }),
                           Parties(own))
        }
        // An owner that cannot be identified (gone) is not trusted either.
        XCTAssertEqual(ProcessAttribution.parties(pid: 500, responsible: { _ in 400 }, ancestry: { _ in [500] },
                                                  identify: { $0 == 500 ? own : nil }), Parties(own))
    }

    func testStrictWhilePresentOpensOnlyForTheAppInFront() {
        let table = FakeAwayRules()
        let opener = AwayOpener(rules: table)
        let slack = Signer.developer(team: "BQR82RBBHL", identifier: "com.tinyspeck.slackmacgap")
        let context = GateContext(presence: .present, frontmost: slack, knownApps: [])
        let programs: [Int: Signer] = [5000: slack, 5001: agent]
        let outcomes = opener.handle(
            [attempt(5000, to: "34.1.1.1"), attempt(5001, to: "185.1.1.1")], context: context, now: start,
            scan: { [self.socket(10, 5000, to: "34.1.1.1"), self.socket(11, 5001, to: "185.1.1.1")] },
            attribute: { pid in Parties(Program(signer: programs[pid == 10 ? 5000 : 5001]!)) }
        )
        XCTAssertEqual(table.servers, ["34.1.1.1"], "the app in front, not the agent behind it")
        XCTAssertEqual(outcomes.filter { $0.verdict?.allowed == false }.count, 1)
    }

    func testAttemptsWaitForAScanSlotRatherThanBeDropped() {
        // The daemon checks this before draining its queue: an attempt
        // dropped here misses the kernel's 1 s retry and waits for the 3 s one.
        let opener = AwayOpener(rules: FakeAwayRules())
        XCTAssertTrue(opener.scanSlotFree(now: start))
        _ = opener.handle([attempt(5000)], context: away([]), now: start, scan: { [] }, attribute: { _ in nil })
        XCTAssertFalse(opener.scanSlotFree(now: start.addingTimeInterval(0.1)))
        XCTAssertTrue(opener.scanSlotFree(now: start.addingTimeInterval(1 / AwayOpener.scansPerSecond)))
    }

    func testAPreviousRunsOpeningsAreClearedAtStart() {
        let table = FakeAwayRules()
        table.rules = ["pass out log quick inet proto tcp from 192.168.1.126 port 5 to 203.0.113.5 port 443 keep state"]
        AwayOpener(rules: table).reset()   // a daemon that crashed left a rule
        XCTAssertTrue(table.servers.isEmpty)
    }

    func testRulesPfWouldNotLoadAreLoadedAgain() {
        let table = FakeAwayRules()
        let opener = AwayOpener(rules: table)
        _ = opener.handle([attempt(5000)], context: away(known(dropbox)), now: start,
                          scan: { [self.socket(10, 5000)] }, attribute: { _ in Parties(Program(signer: self.dropbox)) })
        table.refuse = true
        opener.expire(now: start.addingTimeInterval(AwayOpener.holdSeconds))
        XCTAssertEqual(table.servers, ["162.125.1.1"], "pf still holds the rule it could not replace")
        table.refuse = false
        opener.expire(now: start.addingTimeInterval(AwayOpener.holdSeconds + 1))
        XCTAssertTrue(table.servers.isEmpty, "loaded again at the next expiry")
    }

    func testAClockSetBackStillExpiresRulesAndFreesScans() {
        // G19: with plain elapsed time, a clock set back an hour kept every
        // rule open and refused every scan for that hour.
        let table = FakeAwayRules()
        let opener = AwayOpener(rules: table)
        _ = opener.handle([attempt(5000)], context: away(known(dropbox)), now: start,
                          scan: { [self.socket(10, 5000)] }, attribute: { _ in Parties(Program(signer: self.dropbox)) })
        XCTAssertFalse(table.rules.isEmpty)
        let earlier = start.addingTimeInterval(-3600)
        opener.expire(now: earlier)
        XCTAssertTrue(table.rules.isEmpty, "the rule's time is up, not frozen for an hour")
        let outcomes = opener.handle([attempt(6000)], context: away(known(dropbox)), now: earlier,
                                     scan: { [self.socket(11, 6000)] },
                                     attribute: { _ in Parties(Program(signer: self.dropbox)) })
        XCTAssertEqual(outcomes.count, 1, "the scan slot is free, so the attempt is decided")
    }

    func testARuleNamesOneConnectionNotAServer() {
        // Review, 2026-12-15: an address opened for a trusted app was open to
        // every program. Now only that app's own connection is let through.
        let table = FakeAwayRules()
        let opener = AwayOpener(rules: table)
        _ = opener.handle([attempt(5000)], context: away(known(dropbox)), now: start,
                          scan: { [self.socket(10, 5000)] }, attribute: { _ in Parties(Program(signer: self.dropbox)) })
        XCTAssertEqual(table.rules, [
            "pass out log quick inet proto tcp from 192.168.1.126 port 5000 to 162.125.1.1 port 443 keep state",
        ])
        // The agent then tries the same server: a new connection, its own
        // drop, its own verdict, and no rule.
        _ = opener.handle([attempt(6000)], context: away(known(dropbox)), now: start.addingTimeInterval(1),
                          scan: { [self.socket(11, 6000)] }, attribute: { _ in Parties(Program(signer: self.agent)) })
        XCTAssertEqual(table.rules.count, 1)
        XCTAssertFalse(table.rules.contains { $0.contains("port 6000") })
    }

    func testWorkStartedAfterYouLeftIsNotYours() {
        // A LaunchAgent can have Terminal run a script while nobody is there.
        let left = start
        let signers: [pid_t: Signer] = [300: curl, 100: terminal]
        func program(startedAt: Date?) -> Program? {
            ProcessAttribution.program(pid: 300, knownApps: known(terminal), awaySince: left,
                                       signer: { signers[$0] }, ancestry: { _ in [300, 100] },
                                       startTime: { _ in startedAt }, path: { _ in nil })
        }
        XCTAssertEqual(program(startedAt: left.addingTimeInterval(-60))?.startedByUser, true,
                       "a download you started before leaving keeps going")
        XCTAssertEqual(program(startedAt: left.addingTimeInterval(60))?.startedByUser, false)
        XCTAssertEqual(program(startedAt: nil)?.startedByUser, false, "unknown start: not provably yours")
    }

    func testALongJobsNewChildrenAreStillYours() {
        // `brew install` left running starts a new curl for each package
        // (measured in the VM, 2026-12-15: refused under the old rule).
        let left = start
        let signers: [pid_t: Signer] = [400: curl, 300: .apple(identifier: "com.apple.ruby"),
                                         200: .apple(identifier: "com.apple.zsh"), 100: terminal]
        func program(started: [pid_t: Date]) -> Program? {
            ProcessAttribution.program(pid: 400, knownApps: known(terminal), awaySince: left,
                                       signer: { signers[$0] }, ancestry: { _ in [400, 300, 200, 100] },
                                       startTime: { started[$0] }, path: { _ in nil })
        }
        let before = left.addingTimeInterval(-600), after = left.addingTimeInterval(60)
        XCTAssertEqual(program(started: [400: after, 300: before, 200: before, 100: before])?.startedByUser, true,
                       "brew was running when you left")
        XCTAssertEqual(program(started: [400: after, 300: after, 200: after, 100: before])?.startedByUser, false,
                       "a new shell in Terminal after you left (a LaunchAgent's .command) is not yours")
    }

    func testAChildOfAnAppIsJudgedAsItselfNotAsTheApp() {
        // Terminal is responsible for what runs in it, but a script there is
        // not Terminal: R4 (with its was-anyone-here check) decides.
        let programs: [pid_t: Program] = [300: Program(signer: curl), 100: Program(signer: terminal)]
        let parties = ProcessAttribution.parties(pid: 300, responsible: { _ in 100 },
                                                 ancestry: { _ in [300, 200, 100] }, identify: { programs[$0] })
        XCTAssertEqual(parties, Parties(Program(signer: curl)))
    }

    func testTheResponsibilityLookupExistsOnThisMac() {
        // Not public API (docs/01 §21). If a macOS update removes it, this
        // fails, and Safari's pages would wait in strict mode.
        XCTAssertNotNil(ProcessFacts.responsible(for: getpid()))
    }

    func testAChildInheritsItsParentsResponsibleApp() throws {
        // Real processes: what a download started from Terminal looks like.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["5"]
        try child.run()
        defer { child.terminate() }
        let ours = try XCTUnwrap(ProcessFacts.responsible(for: getpid()))
        XCTAssertEqual(ProcessFacts.responsible(for: child.processIdentifier), ours)
    }

    // Every invented pid in these tests gets `path: { _ in nil }`: the default looks
    // the pid up for real, and on GitHub's Mac pid 300 was a macOS service.
    func testAJobStartedFromTerminalIsYours() {
        let signers: [pid_t: Signer] = [300: curl, 200: .apple(identifier: "com.apple.zsh"), 100: terminal]
        let program = ProcessAttribution.program(
            pid: 300, knownApps: known(terminal),
            signer: { signers[$0] }, ancestry: { _ in [300, 200, 100] }, path: { _ in nil }
        )
        XCTAssertEqual(program, Program(signer: curl, startedByUser: true))
    }

    func testALaunchAgentIsNotYours() {
        // Only launchd above it (the walk stops before pid 1).
        let program = ProcessAttribution.program(
            pid: 400, knownApps: known(terminal),
            signer: { $0 == 400 ? self.agent : nil }, ancestry: { _ in [400] }, path: { _ in nil }
        )
        XCTAssertEqual(program?.startedByUser, false)
    }

    func testAnUnsignedParentDoesNotVouchForItsChild() {
        let impostor = Signer.unvouched(identifier: "com.apple.Terminal")
        let signers: [pid_t: Signer] = [501: curl, 500: impostor]
        // Even if the known list somehow holds an unsigned entry (a damaged
        // or older file: Gate.remember never adds one), it vouches for nothing.
        let program = ProcessAttribution.program(
            pid: 501, knownApps: known(terminal).union([impostor.family]),
            signer: { signers[$0] }, ancestry: { _ in [501, 500] }, path: { _ in nil }
        )
        XCTAssertEqual(program?.startedByUser, false, "a borrowed name is not Terminal")
    }

    // MARK: opening

    func testAKnownAppGetsExactlyTheServerItAskedFor() {
        let table = FakeAwayRules(), opener = AwayOpener(rules: table)
        let outcomes = opener.handle(
            [attempt(5000)], context: away(known(dropbox)), now: start,
            scan: { [self.socket(77, 5000)] },
            attribute: { _ in Parties(Program(signer: self.dropbox)) }
        )
        XCTAssertEqual(outcomes.first?.verdict?.reason, .knownApp)
        XCTAssertEqual(table.servers, ["162.125.1.1"])
    }

    func testUnknownSoftwareOpensNothing() {
        let table = FakeAwayRules(), opener = AwayOpener(rules: table)
        let outcomes = opener.handle(
            [attempt(5001, to: "203.0.113.66")], context: away(known(dropbox)), now: start,
            scan: { [self.socket(88, 5001, to: "203.0.113.66")] },
            attribute: { _ in Parties(Program(signer: self.agent)) }
        )
        XCTAssertEqual(outcomes.first?.verdict?.reason, .unknownProgram)
        XCTAssertTrue(table.servers.isEmpty)
    }

    func testAnAttemptWhoseProcessHasGoneIsIgnored() {
        let table = FakeAwayRules(), opener = AwayOpener(rules: table)
        let outcomes = opener.handle([attempt(5002)], context: away([]), now: start,
                                     scan: { [] }, attribute: { _ in nil })
        XCTAssertNil(outcomes.first?.verdict)
        XCTAssertTrue(table.servers.isEmpty)
    }

    func testAFloodOfAttemptsCostsAtMostFiveScansASecond() {
        let opener = AwayOpener(rules: FakeAwayRules())
        var scans = 0
        for i in 0..<50 {
            _ = opener.handle([attempt(6000 + i, to: "203.0.113.\(i)")], context: away([]),
                              now: start.addingTimeInterval(Double(i) * 0.02),
                              scan: { scans += 1; return [] }, attribute: { _ in nil })
        }
        XCTAssertEqual(scans, 5, "one second of flood, five scans")
    }

    func testOpenedAddressesCloseAfterTheHoldAndRespectTheCap() {
        let table = FakeAwayRules(), opener = AwayOpener(rules: table)
        _ = opener.handle([attempt(5000)], context: away(known(dropbox)), now: start,
                          scan: { [self.socket(77, 5000)] }, attribute: { _ in Parties(Program(signer: self.dropbox)) })
        opener.expire(now: start.addingTimeInterval(AwayOpener.holdSeconds - 1))
        XCTAssertEqual(table.servers.count, 1)
        opener.expire(now: start.addingTimeInterval(AwayOpener.holdSeconds))
        XCTAssertTrue(table.servers.isEmpty)
    }

    // MARK: end to end on a real socket

    func testARealPendingConnectionIsFoundDecidedAndOpened() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(443).bigEndian
        inet_pton(AF_INET, "10.255.255.1", &address.sin_addr)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = Int(UInt16(bigEndian: local.sin_port))

        // 10.255.255.1 is private, so this treats the network as untrusted:
        // the decision then rests on who is asking, which is the point.
        let table = FakeAwayRules(), opener = AwayOpener(rules: table)
        let outcomes = opener.handle(
            [BlockedAttempt(transport: .tcp, localAddress: "0.0.0.0", localPort: port,
                            remoteAddress: "10.255.255.1", remotePort: 443)],
            context: away(known(dropbox)), now: start,
            attribute: { pid in pid == getpid() ? Parties(Program(signer: self.dropbox)) : nil }
        )
        XCTAssertEqual(outcomes.first?.verdict?.reason, .knownApp, "the real scan found this test as the owner")
        XCTAssertEqual(table.servers, ["10.255.255.1"])
    }
}

// MARK: - The watch week

extension AwayGateTests {
    func testWatchingJudgesButOpensNothing() {
        let table = FakeAwayRules(), opener = AwayOpener(rules: table)
        let outcomes = opener.handle(
            [attempt(5000)], context: away([]), watching: true, now: start,
            scan: { [self.socket(10, 5000)] }, attribute: { _ in Parties(Program(signer: self.agent)) }
        )
        XCTAssertEqual(outcomes.first?.verdict?.reason, .unknownProgram, "noted as would-have-stopped")
        XCTAssertEqual(outcomes.first?.parties, Parties(Program(signer: agent)), "and by whom, for the menu")
        XCTAssertEqual(outcomes.first?.pid, 10)
        let allowed = opener.handle(
            [attempt(5001)], context: away(known(dropbox)), watching: true, now: start.addingTimeInterval(1),
            scan: { [self.socket(11, 5001)] }, attribute: { _ in Parties(Program(signer: self.dropbox)) }
        )
        XCTAssertEqual(allowed.first?.verdict?.allowed, true)
        XCTAssertEqual(table.loads, 0, "pf already let it through: no rule to add")
    }
}
