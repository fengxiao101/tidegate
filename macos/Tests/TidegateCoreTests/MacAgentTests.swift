// MacAgent tests, with a pfctl that fails on command.
//
// The fail-closed path is the most important behaviour here: when we cannot
// load the rules we wanted, we must over-block loudly rather than leave
// whatever was there. Untestable, that would be a claim rather than a fact.

import XCTest
@testable import TidegateCore

/// Records what was loaded; `failLoads` makes the first N loads throw.
private final class FakePfctl: PfLoader, @unchecked Sendable {
    var executable = "/fake/pfctl"
    var isAvailable = true
    var loaded: [String] = []
    var failLoads = 0
    var rejectSyntax = false
    var configReferenced = true
    var loadsAnchorFile = true
    var persisted: [String] = []
    var failPersist = false
    /// "persist" and "load", in the order they happened.
    var calls: [String] = []
    /// nil models "the call needs root and we do not have it", which must
    /// never read as a pass.
    var liveRules: [String]? = ["anchor \"com.apple/*\" all", "anchor \"tidegate\" all"]
    var enabled: Bool? = true
    var enableFails = false
    var enableCalls = 0
    var reloadCalls = 0
    var reloadFails = false
    /// What `mainRulesetRules()` returns after a reload. Models the real
    /// effect: pf.conf is read again, so our anchor comes back.
    var liveRulesAfterReload: [String]? = [
        "anchor \"com.apple/*\" all", "anchor \"tidegate\" all",
    ]

    /// What pf would report for our anchor. Defaults to mirroring the last
    /// load, so the fake behaves like a kernel that keeps what it was given;
    /// a test sets it to "" to play someone running `pfctl -a ... -F rules`.
    var anchorLoaded: String?

    func anchorRules() throws -> String {
        if let anchorLoaded { return anchorLoaded }
        return loaded.last ?? ""
    }

    func check(_ ruleset: String) throws {
        if rejectSyntax { throw PfctlError("stdin:1: syntax error") }
    }

    /// The real normalisation needs pfctl; here rule text stands for itself.
    func normalized(_ ruleset: String) throws -> [String] {
        PfRuleset.ruleLines(ruleset).filter { !$0.hasPrefix("table ") }
    }

    func load(_ ruleset: String) throws {
        try check(ruleset)
        if failLoads > 0 {
            failLoads -= 1
            throw PfctlError("pfctl: permission denied")
        }
        loaded.append(ruleset)
        calls.append("load")
    }

    func persist(_ ruleset: String) throws {
        if failPersist { throw PfctlError("read-only file system") }
        persisted.append(ruleset)
        calls.append("persist")
    }

    func persistedRuleset() -> String? { persisted.last }

    var cuts = 0
    var cutFails = false
    func cutOpenConnections() throws {
        if cutFails { throw PfctlError("pfctl: Operation not permitted") }
        cuts += 1
        calls.append("cut")
    }

    func configReferencesAnchor() throws -> Bool { configReferenced }

    func configLoadsAnchorFile() throws -> Bool { loadsAnchorFile }

    func mainRulesetRules() throws -> [String] {
        guard let liveRules else { throw PfctlError("needs root") }
        return liveRules
    }

    func isEnabled() throws -> Bool {
        guard let enabled else { throw PfctlError("needs root") }
        return enabled
    }

    func reloadMainConfig() throws {
        reloadCalls += 1
        if reloadFails { throw PfctlError("pfctl: /etc/pf.conf: No such file") }
        liveRules = liveRulesAfterReload
    }

    @discardableResult
    func enableIfNeeded() throws -> Bool {
        enableCalls += 1
        if enableFails { throw PfctlError("pfctl: Operation not permitted") }
        guard enabled != true else { return false }
        enabled = true
        return true
    }
}

// A function, not a global `let`: Swift 6 won't treat a [String: Any] at
// file scope as concurrency-safe.
private func document() -> [String: Any] { [
    "version": 1,
    "timezone": "UTC",
    "clients": [
        "laptop": ["label": "MacBook", "mac": "11:22:33:44:55:66"],
        "phone": ["label": "iPhone", "mac": "aa:bb:cc:dd:ee:ff"],
    ],
    "windows": [[
        "name": "deep work", "mode": "block_all", "days": ["mon"],
        "start": "09:00", "end": "12:00", "clients": ["laptop"],
    ]],
] }

// The policy's timezone is UTC, so these are the local times too.
// Computed, not guessed. The first version of these was wrong by an hour and
// the guard test below is the only reason it didn't quietly test 09:00.
private let mondayTenAM = Date(timeIntervalSince1970: 1796637600)  // Mon 2026-12-07 10:00Z
private let mondayOnePM = Date(timeIntervalSince1970: 1796648400)  // Mon 2026-12-07 13:00Z

final class MacAgentTests: XCTestCase {
    private func agent(_ pfctl: FakePfctl, client: String = "laptop") throws -> MacAgent {
        try MacAgent(
            policy: try Policy.parse(document()), clientKey: client, pfctl: pfctl
        )
    }

    func testTheFixedInstantsAreTheTimesTheNamesClaim() throws {
        // Guards the rest of the file: a wrong epoch here would make every
        // assertion below test the wrong moment while still passing.
        let policy = try Policy.parse(document())
        let ten = try policy.localMoment(at: mondayTenAM)
        XCTAssertEqual(ten.weekday, 0, "expected Monday")
        XCTAssertEqual(ten.minutesSinceMidnight, 10 * 60)
        let one = try policy.localMoment(at: mondayOnePM)
        XCTAssertEqual(one.minutesSinceMidnight, 13 * 60)
    }

    // MARK: - Which client am I

    func testAnUnknownClientKeyIsRefused() throws {
        // Never "block nothing": we would be guessing which device this is.
        XCTAssertThrowsError(try agent(FakePfctl(), client: "desktop")) { error in
            XCTAssertTrue("\(error)".contains("laptop, phone"))
        }
    }

    func testTheModeFollowsTheSchedule() throws {
        let subject = try agent(FakePfctl())
        XCTAssertEqual(try subject.mode(at: mondayTenAM), .blockAll)
        XCTAssertEqual(try subject.mode(at: mondayOnePM), .allow)
    }

    func testAQuickPauseCanOnlyMakeTheDecisionStricter() throws {
        let pfctl = FakePfctl()
        let subject = try agent(pfctl)

        let paused = try subject.apply(
            at: mondayOnePM,
            commit: false,
            quickPause: true,
            requestNote: "Quick pause"
        )
        XCTAssertEqual(paused.mode, .blockAll)
        XCTAssertTrue(paused.quickPauseApplied)
        XCTAssertTrue(paused.ruleset.contains("block drop out quick all"))
        XCTAssertTrue(paused.ruleset.contains("to 192.168.0.0/16"),
                      "a voluntary pause should leave the local network alone")

        let alreadyScheduled = try subject.apply(
            at: mondayTenAM,
            commit: false,
            quickPause: true
        )
        XCTAssertEqual(alreadyScheduled.mode, .blockAll,
                       "a user-writable request must never weaken the schedule")
        XCTAssertFalse(alreadyScheduled.quickPauseApplied, "the schedule owns this block")
        XCTAssertFalse(alreadyScheduled.ruleset.contains("to 192.168.0.0/16"),
                       "a scheduled block keeps the stricter rules")
    }

    /// doctor used to judge a quick pause's block against the bare schedule,
    /// call it "something else loaded these rules", and exit 1.
    func testDoctorAcceptsTheBlockAQuickPauseLoaded() throws {
        let pfctl = FakePfctl()
        let subject = try agent(pfctl)
        _ = try subject.apply(at: mondayOnePM, commit: true, quickPause: true)

        func verdict(quickPause: Bool) -> Outcome? {
            subject.checks(at: mondayOnePM, quickPause: quickPause)
                .first { $0.name == MacAgent.scheduleCheckName }?.outcome
        }
        XCTAssertEqual(verdict(quickPause: true), .pass)
        XCTAssertEqual(verdict(quickPause: false), .fail,
                       "without the pause, a block at an open hour is still suspicious")
    }

    /// docs/08 §1: the self-control features stay, and a block they decide
    /// is stricter than the gate, so it wins; the gate never weakens it.
    func testStrictestWinsScheduleThenPauseThenGate() throws {
        let subject = try agent(FakePfctl())

        let gateOnly = try subject.apply(at: mondayOnePM, commit: false, gate: true)
        XCTAssertTrue(gateOnly.gateApplied)
        XCTAssertTrue(gateOnly.ruleset.contains("<tidegate_open>"))

        let paused = try subject.apply(at: mondayOnePM, commit: false, quickPause: true, gate: true)
        XCTAssertFalse(paused.gateApplied)
        XCTAssertTrue(paused.quickPauseApplied, "going offline now beats the gate")

        let scheduled = try subject.apply(at: mondayTenAM, commit: false, gate: true)
        XCTAssertFalse(scheduled.gateApplied, "a scheduled block beats the gate")
        XCTAssertEqual(scheduled.mode, .blockAll)
        XCTAssertFalse(scheduled.ruleset.contains("<tidegate_open>"))
    }

    func testWindowScopeIsRespected() throws {
        // The window names only `laptop`, so the phone is never blocked by it.
        let phone = try agent(FakePfctl(), client: "phone")
        XCTAssertEqual(try phone.mode(at: mondayTenAM), .allow)
    }

    // MARK: - Applying

    func testADryRunLoadsNothingButStillChecksSyntax() throws {
        let pfctl = FakePfctl()
        let applied = try agent(pfctl).apply(at: mondayTenAM, commit: false)
        XCTAssertFalse(applied.committed)
        XCTAssertTrue(pfctl.loaded.isEmpty)
        XCTAssertTrue(applied.ruleset.contains("block drop out quick all"))
    }

    func testADryRunSurfacesASyntaxError() throws {
        let pfctl = FakePfctl()
        pfctl.rejectSyntax = true
        XCTAssertThrowsError(try agent(pfctl).apply(at: mondayTenAM, commit: false))
    }

    func testCommitLoadsTheScheduledRuleset() throws {
        let pfctl = FakePfctl()
        let applied = try agent(pfctl).apply(at: mondayTenAM, commit: true)
        XCTAssertTrue(applied.ok)
        XCTAssertEqual(pfctl.loaded.count, 1)
        XCTAssertTrue(pfctl.loaded[0].contains("block drop out quick all"))
    }

    func testAFailedLoadFallsBackToBlockingEverything() throws {
        let pfctl = FakePfctl()
        pfctl.failLoads = 1
        let applied = try agent(pfctl).apply(at: mondayOnePM, commit: true)
        XCTAssertFalse(applied.ok)
        XCTAssertNotNil(applied.panickedWith)
        // One o'clock is outside the window, so the INTENDED ruleset was
        // "allow". Failing to apply it must still end in a block.
        XCTAssertEqual(pfctl.loaded.count, 1)
        XCTAssertTrue(pfctl.loaded[0].contains("block drop out quick all"))
    }

    func testWhenTheFallbackAlsoFailsWeRefuseToReportAnything() throws {
        let pfctl = FakePfctl()
        pfctl.failLoads = 2
        XCTAssertThrowsError(try agent(pfctl).apply(at: mondayTenAM, commit: true)) { error in
            // The one case where we must not return a Result at all: we do not
            // know what is loaded, so any answer would be a guess.
            XCTAssertTrue("\(error)".contains("unknown"))
            XCTAssertTrue("\(error)".contains("pfctl -a tidegate -F rules"))
        }
    }

    func testCommitPersistsBeforeLoading() throws {
        // Order matters: file ahead of live rules errs towards blocked on the
        // next boot; the reverse would make a reboot undo a block.
        let pfctl = FakePfctl()
        _ = try agent(pfctl).apply(at: mondayTenAM, commit: true)
        XCTAssertEqual(pfctl.calls, ["persist", "load", "cut"], "a block starting cuts after it loads")
        XCTAssertEqual(pfctl.persisted, pfctl.loaded)
    }

    /// VM run 5 (2026-12-16): a connection the gate let through kept carrying
    /// data under a block, because pf's state for it skips the rules. A block
    /// starting ends open connections; ticks within it, and the gate, do not.
    func testABlockStartingEndsOpenConnectionsOnce() throws {
        let pfctl = FakePfctl()
        let subject = try agent(pfctl)
        _ = try subject.apply(at: mondayOnePM, commit: true, gate: true)
        XCTAssertEqual(pfctl.cuts, 0, "the gate closing stops new connections only, by design")
        _ = try subject.apply(at: mondayOnePM, commit: true, quickPause: true, gate: true)
        XCTAssertEqual(pfctl.cuts, 1, "a pause over the gate ends what the gate let through")
        _ = try subject.apply(at: mondayOnePM, commit: true, quickPause: true, gate: true)
        XCTAssertEqual(pfctl.cuts, 1, "the next tick of the same block cuts nothing")
    }

    func testABlockThatCannotEndOpenConnectionsSaysSo() throws {
        let pfctl = FakePfctl()
        pfctl.cutFails = true
        let applied = try agent(pfctl).apply(at: mondayTenAM, commit: true)
        XCTAssertTrue(applied.notEnforcing?.contains("still carry data") == true,
                      applied.notEnforcing ?? "nil")
    }

    func testAFailedPersistStillEndsUpBlocking() throws {
        // We cannot write the boot file. That must not mean "carry on
        // unblocked" — it means fail closed, like any other apply failure.
        let pfctl = FakePfctl()
        pfctl.failPersist = true
        XCTAssertThrowsError(try agent(pfctl).apply(at: mondayTenAM, commit: true))
    }

    func testADryRunPersistsNothing() throws {
        let pfctl = FakePfctl()
        _ = try agent(pfctl).apply(at: mondayTenAM, commit: false)
        XCTAssertTrue(pfctl.persisted.isEmpty)
    }

    // MARK: - Diagnosis

    func testAMissingLoadAnchorLineIsAFailure() throws {
        let pfctl = FakePfctl()
        pfctl.loadsAnchorFile = false
        let checks = try agent(pfctl).checks(at: mondayTenAM)
        let check = try XCTUnwrap(checks.first { $0.name == "rules reloaded at boot" })
        XCTAssertEqual(check.outcome, .fail)
        XCTAssertTrue(check.detail.contains("until the daemon starts"))
    }

    func testAMissingAnchorFileIsOnlyAWarning() throws {
        // pf.conf is right; the file just hasn't been written yet. The next
        // apply fixes it, so this is not the same as a broken install.
        let pfctl = FakePfctl()
        let checks = try agent(pfctl).checks(at: mondayTenAM)
        let check = try XCTUnwrap(checks.first { $0.name == "rules reloaded at boot" })
        XCTAssertEqual(check.outcome, .warn)
    }

    func testAMissingAnchorReferenceIsAFailureNotAWarning() throws {
        let pfctl = FakePfctl()
        pfctl.configReferenced = false
        let checks = try agent(pfctl).checks(at: mondayTenAM)
        let check = try XCTUnwrap(checks.first { $0.name.contains("pf.conf") })
        XCTAssertEqual(check.outcome, .fail)
        XCTAssertTrue(check.detail.contains("never evaluated"))
        XCTAssertEqual(MacAgent.worst(checks), .fail)
    }

    func testAnUnreferencedLiveAnchorIsAFailure() throws {
        let pfctl = FakePfctl()
        pfctl.liveRules = ["anchor \"com.apple/*\" all"]
        let checks = try agent(pfctl).checks(at: mondayTenAM)
        let check = try XCTUnwrap(checks.first { $0.name.contains("right now") })
        XCTAssertEqual(check.outcome, .fail)
    }

    func testNeedingRootIsSkippedNotPassed() throws {
        // The distinction that matters: "I could not check" must never read
        // as "it is fine".
        let pfctl = FakePfctl()
        pfctl.liveRules = nil
        let checks = try agent(pfctl).checks(at: mondayTenAM)
        let check = try XCTUnwrap(checks.first { $0.name.contains("right now") })
        XCTAssertEqual(check.outcome, .skip)
    }

    // MARK: - pf being ON, which no rule can substitute for

    func testEveryCommitMakesSurePfIsEnabled() throws {
        // macOS boots with pf disabled and `pfctl -d` turns it off at any
        // time, so this cannot be a one-off at install.
        let pfctl = FakePfctl()
        pfctl.enabled = false
        let applied = try agent(pfctl).apply(at: mondayTenAM, commit: true)
        XCTAssertEqual(pfctl.enableCalls, 1)
        XCTAssertEqual(pfctl.enabled, true)
        XCTAssertTrue(applied.ok)
    }

    func testADryRunLeavesPfAlone() throws {
        let pfctl = FakePfctl()
        _ = try agent(pfctl).apply(at: mondayTenAM, commit: false)
        XCTAssertEqual(pfctl.enableCalls, 0)
    }

    func testRulesLoadedWithPfOffIsNotReportedAsSuccess() throws {
        // The silent-unblock shape: the mode says block_all, the rules load
        // fine, and nothing is filtered. Loading them anyway is right — they
        // apply the moment pf comes back — but `ok` must be false.
        let pfctl = FakePfctl()
        pfctl.enabled = false
        pfctl.enableFails = true
        let applied = try agent(pfctl).apply(at: mondayTenAM, commit: true)
        XCTAssertFalse(applied.ok)
        XCTAssertNotNil(applied.notEnforcing)
        XCTAssertNil(applied.panickedWith, "this is under-blocking, not over-blocking")
        XCTAssertEqual(pfctl.loaded.count, 1)
    }

    func testDisabledPfIsAFailingCheck() throws {
        let pfctl = FakePfctl()
        pfctl.enabled = false
        let checks = try agent(pfctl).checks(at: mondayTenAM)
        let check = try XCTUnwrap(checks.first { $0.name == "pf is enabled" })
        XCTAssertEqual(check.outcome, .fail)
        XCTAssertTrue(check.detail.contains("loaded and ignored"))
        XCTAssertEqual(MacAgent.worst(checks), .fail)
    }

    func testNotKnowingWhetherPfIsEnabledIsSkippedNotPassed() throws {
        let pfctl = FakePfctl()
        pfctl.enabled = nil
        let checks = try agent(pfctl).checks(at: mondayTenAM)
        let check = try XCTUnwrap(checks.first { $0.name == "pf is enabled" })
        XCTAssertEqual(check.outcome, .skip)
    }

    // MARK: - Nothing deciding before we do

    func testAQuickPassBeforeOurAnchorIsReported() throws {
        // A quick pass is final (pf.conf(5)), so one evaluated ahead of our
        // anchor is a hole our rules cannot close.
        let pfctl = FakePfctl()
        pfctl.liveRules = [
            "pass out quick proto tcp from any to any port = 443",
            "anchor \"tidegate\" all",
        ]
        let checks = try agent(pfctl).checks(at: mondayTenAM)
        let check = try XCTUnwrap(checks.first { $0.name == "nothing passes before us" })
        XCTAssertEqual(check.outcome, .warn)
        XCTAssertTrue(check.detail.contains("port = 443"))
    }

    func testAQuickPassAfterOurAnchorIsNotAProblem() throws {
        // Our block is quick, so evaluation never reaches it.
        let pfctl = FakePfctl()
        pfctl.liveRules = [
            "anchor \"tidegate\" all",
            "pass out quick proto tcp from any to any port = 443",
        ]
        let checks = try agent(pfctl).checks(at: mondayTenAM)
        let check = try XCTUnwrap(checks.first { $0.name == "nothing passes before us" })
        XCTAssertEqual(check.outcome, .pass)
    }

    // MARK: - Files we obey

    func testAPolicyAnyoneCanEditIsAFailure() throws {
        // A policy the blocked person can rewrite is an unlock with no
        // password, no wait and no record.
        let ours = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("policy.\(UUID().uuidString).json")
        try "{}".write(to: ours, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: ours) }

        let subject = try MacAgent(
            policy: try Policy.parse(document()), clientKey: "laptop",
            pfctl: FakePfctl(), trustedPaths: [ours.path]
        )
        let check = try XCTUnwrap(
            subject.checks(at: mondayTenAM).first { $0.name.contains("only root") }
        )
        XCTAssertEqual(check.outcome, .fail)
        XCTAssertTrue(check.detail.contains("not root"), check.detail)
    }

    func testTheInstalledPathsOnThisMachineAreTrustworthy() throws {
        // Guards the check against false alarms: the stock locations
        // (/etc, /usr/local/libexec, /Library/LaunchDaemons) must come back
        // clean, or the real finding would be lost in the noise.
        let checks = try agent(FakePfctl()).checks(at: mondayTenAM)
        let check = try XCTUnwrap(checks.first { $0.name.contains("only root") })
        XCTAssertEqual(check.outcome, .pass, check.detail)
    }

    func testSoftModeIsReportedAsUnenforced() throws {
        var soft = document()
        soft["windows"] = [[
            "name": "soft", "mode": "soft", "days": ["mon"],
            "start": "09:00", "end": "12:00",
        ]]
        let subject = try MacAgent(
            policy: try Policy.parse(soft), clientKey: "laptop", pfctl: FakePfctl()
        )
        let check = try XCTUnwrap(
            subject.checks(at: mondayTenAM).first { $0.name == "soft mode" }
        )
        XCTAssertEqual(check.outcome, .warn)
        XCTAssertTrue(check.detail.contains("Nothing is being blocked"))
    }
}

final class SelfTestTests: XCTestCase {
    private func agent(_ pfctl: FakePfctl) throws -> MacAgent {
        try MacAgent(policy: try Policy.parse(document()), clientKey: "laptop", pfctl: pfctl)
    }

    /// Unreachable targets throughout, so "already offline" is the state.
    private let blackhole = [ProbeTarget(host: "192.0.2.1", port: 443, label: "blackhole")]

    func testAnOfflineMachineCannotProveAnything() throws {
        let pfctl = FakePfctl()
        var restored = false
        let report = try SelfTest(agent: try agent(pfctl), targets: blackhole, timeout: 1)
            .run(restore: { restored = true })
        XCTAssertEqual(report.verdict, .alreadyOffline)
        // And crucially it must not have loaded a block, nor needed restoring.
        XCTAssertTrue(pfctl.loaded.isEmpty)
        XCTAssertFalse(restored)
    }

    /// E3: while the test's block is loaded, the daemon must not re-apply
    /// over it. The lease is held from before the load to after restore.
    func testTheLeaseIsHeldWhileTheBlockIsLoaded() throws {
        // A listener here, so the target is reachable "before" and the test
        // goes on to load its block (the fake pf blocks nothing).
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, length) == 0 && listen(listener, 8) == 0
                    && getsockname(listener, $0, &length) == 0
            }
        }
        let here = [ProbeTarget(host: "127.0.0.1", port: UInt16(bigEndian: address.sin_port), label: "here")]
        let lease = NSTemporaryDirectory() + "lease-\(UUID().uuidString).json"
        let pfctl = FakePfctl()
        var heldDuringRestore = false
        _ = try SelfTest(agent: try agent(pfctl), targets: here, timeout: 1, leasePath: lease)
            .run(restore: { heldDuringRestore = SelfTestLease.isHeld(at: Date(), path: lease) })
        XCTAssertFalse(pfctl.loaded.isEmpty, "premise: the block was loaded")
        XCTAssertTrue(heldDuringRestore)
        XCTAssertFalse(SelfTestLease.isHeld(at: Date(), path: lease), "released afterwards")
    }

    /// E3 with the gate on: restoring empties the gate's tables until the
    /// daemon refills them, so "after" must wait for that, with the lease
    /// already released so the daemon may tick (in the VM, 2026-12-16, three
    /// selftests in a row read NOT RESTORED).
    func testRestoreWaitsForTheDaemonWithTheLeaseReleased() throws {
        let target = ProbeTarget(host: "192.0.2.1", port: 443, label: "scripted")
        // before: up; during: down; after: down twice, then up.
        var answers = [true, false, false, false, true]
        var surveys = 0
        let lease = NSTemporaryDirectory() + "lease-\(UUID().uuidString).json"
        var heldWhenWoken = true
        let test = SelfTest(agent: try agent(FakePfctl()), targets: [target], timeout: 1,
                            leasePath: lease, probe: { targets, _ in
            surveys += 1
            return targets.map { ($0, answers.isEmpty ? false : answers.removeFirst()) }
        })
        let report = try test.run(restore: {}, afterRestore: {
            heldWhenWoken = SelfTestLease.isHeld(at: Date(), path: lease)
        })
        XCTAssertFalse(heldWhenWoken, "the daemon is woken with the lease released")
        XCTAssertEqual(report.after.map(\.reachable), [true], "the third survey after restoring answered")
        XCTAssertEqual(surveys, 5)
    }

    func testALeaseIsHonouredOnlyWithinItsBounds() throws {
        // A killed test must not keep the daemon away for long.
        let lease = NSTemporaryDirectory() + "lease-\(UUID().uuidString).json"
        defer { SelfTestLease.release(path: lease) }
        let now = Date()
        XCTAssertFalse(SelfTestLease.isHeld(at: now, path: lease), "no file")
        try SelfTestLease.take(until: now.addingTimeInterval(60), path: lease)
        XCTAssertTrue(SelfTestLease.isHeld(at: now, path: lease))
        XCTAssertFalse(SelfTestLease.isHeld(at: now.addingTimeInterval(61), path: lease), "past its deadline")
        try SelfTestLease.take(until: now.addingTimeInterval(86_400), path: lease)
        XCTAssertFalse(SelfTestLease.isHeld(at: now, path: lease), "a day ahead is not a test")
        try Data("{ junk".utf8).write(to: URL(fileURLWithPath: lease))
        XCTAssertFalse(SelfTestLease.isHeld(at: now, path: lease), "unreadable")
    }

    func testADryRunTouchesNothing() throws {
        let pfctl = FakePfctl()
        let report = try SelfTest(agent: try agent(pfctl), targets: blackhole, timeout: 1).plan()
        XCTAssertEqual(report.verdict, .notRun)
        XCTAssertFalse(report.ok)
        XCTAssertTrue(pfctl.loaded.isEmpty)
    }
}

// MARK: - Carrying on when something is taken away

final class ResilienceOfEnforcementTests: XCTestCase {
    private func agent(_ pfctl: FakePfctl) throws -> MacAgent {
        try MacAgent(
            policy: try Policy.parse(document()), clientKey: "laptop", pfctl: pfctl
        )
    }

    // MARK: no policy

    func testFailingClosedNeedsNoPolicyAtAll() throws {
        // The point of it: this path has to work when the policy is the thing
        // that is missing.
        let pfctl = FakePfctl()
        let loaded = try MacAgent.failClosed(pfctl: pfctl, reason: "test")
        XCTAssertTrue(loaded.contains("block drop out quick all"))
        XCTAssertEqual(pfctl.loaded.last, loaded)
        XCTAssertEqual(pfctl.persisted.last, loaded, "must survive a reboot too")
        XCTAssertEqual(pfctl.enableCalls, 1)
    }

    func testFailingClosedStillLoadsRulesWhenPfCannotBeEnabled() throws {
        // Rules in a disabled pf are not evaluated, but they bite the moment
        // it comes back — and refusing to load them would be worse.
        let pfctl = FakePfctl()
        pfctl.enableFails = true
        let loaded = try MacAgent.failClosed(pfctl: pfctl, reason: "test")
        XCTAssertEqual(pfctl.loaded.last, loaded)
    }

    func testFailingClosedPropagatesALoadFailure() {
        // Nothing was loaded, so the caller must not report a block.
        let pfctl = FakePfctl()
        pfctl.failLoads = 1
        XCTAssertThrowsError(try MacAgent.failClosed(pfctl: pfctl, reason: "test"))
    }

    // MARK: a de-referenced anchor

    func testAnIntactLiveRulesetIsLeftAlone() throws {
        let pfctl = FakePfctl()
        XCTAssertEqual(try agent(pfctl).repairAnchorReference(), .nothingToDo)
        XCTAssertEqual(pfctl.reloadCalls, 0, "never reload a healthy ruleset")
    }

    func testNotBeingAbleToLookIsNotAReasonToReload() throws {
        // No root: `pfctl -s rules` fails. Reloading pf.conf on a guess would
        // flush the anchors other services insert at runtime.
        let pfctl = FakePfctl()
        pfctl.liveRules = nil
        XCTAssertEqual(try agent(pfctl).repairAnchorReference(), .nothingToDo)
        XCTAssertEqual(pfctl.reloadCalls, 0)
    }

    func testAFlushedLiveRulesetIsRepaired() throws {
        // What `pfctl -F all` leaves: our rules loaded in an anchor nothing
        // evaluates, while pf.conf on disk still references it.
        let pfctl = FakePfctl()
        pfctl.liveRules = ["scrub-anchor \"com.apple/*\" all"]
        let outcome = try agent(pfctl).repairAnchorReference()
        guard case .repaired(let note) = outcome else {
            return XCTFail("expected a repair, got \(outcome)")
        }
        XCTAssertTrue(note.contains("/etc/pf.conf"))
        XCTAssertEqual(pfctl.reloadCalls, 1)
    }

    func testAReloadThatDoesNotActuallyRestoreTheAnchorIsAFailure() throws {
        // Believe the kernel, not the exit code.
        let pfctl = FakePfctl()
        pfctl.liveRules = ["scrub-anchor \"com.apple/*\" all"]
        pfctl.liveRulesAfterReload = ["scrub-anchor \"com.apple/*\" all"]
        guard case .failed(let note) = try agent(pfctl).repairAnchorReference() else {
            return XCTFail("a reload that changed nothing is not a repair")
        }
        XCTAssertTrue(note.contains("still does not"))
    }

    func testNoReferenceAnywhereIsReportedNotRepaired() throws {
        // pf.conf has lost the line too: a reload would restore nothing, and
        // the installer is the only fix.
        let pfctl = FakePfctl()
        pfctl.liveRules = []
        pfctl.configReferenced = false
        guard case .failed(let note) = try agent(pfctl).repairAnchorReference() else {
            return XCTFail("expected a failure")
        }
        XCTAssertTrue(note.contains("installer"))
        XCTAssertEqual(pfctl.reloadCalls, 0)
    }

    func testAFailedReloadIsReported() throws {
        let pfctl = FakePfctl()
        pfctl.liveRules = []
        pfctl.reloadFails = true
        guard case .failed = try agent(pfctl).repairAnchorReference() else {
            return XCTFail("expected a failure")
        }
    }

    // MARK: what apply() says about it

    func testApplyReportsARepairAndStaysHealthy() throws {
        let pfctl = FakePfctl()
        pfctl.liveRules = []
        let applied = try agent(pfctl).apply(at: mondayTenAM, commit: true)
        XCTAssertNotNil(applied.repaired, "a repair is always worth a log line")
        XCTAssertNil(applied.notEnforcing)
        XCTAssertTrue(applied.ok)
    }

    func testApplyRefusesToLookHealthyWhenTheAnchorCannotBeRestored() throws {
        let pfctl = FakePfctl()
        pfctl.liveRules = []
        pfctl.configReferenced = false
        let applied = try agent(pfctl).apply(at: mondayTenAM, commit: true)
        XCTAssertFalse(applied.ok, "nothing is filtered, so this is not ok")
        XCTAssertNotNil(applied.notEnforcing)
        XCTAssertNil(applied.repaired)
    }

    // MARK: the watchdog check

    func testAMissingWatchdogWarnsWithoutFailing() {
        let check = MacAgent.watchdogVerdict(installed: false, watchdogLoaded: false, daemonRunning: true)
        XCTAssertEqual(check.outcome, .warn)
        XCTAssertFalse(check.remedy.isEmpty)
    }

    func testALoadedWatchdogWithARunningDaemonPasses() {
        XCTAssertEqual(
            MacAgent.watchdogVerdict(installed: true, watchdogLoaded: true, daemonRunning: true).outcome,
            .pass
        )
    }

    func testADaemonThatIsNotRunningFailsEvenWithTheWatchdogLoaded() {
        // An adversarial review's finding: this used to PASS ("the watchdog
        // is what is enforcing"). But the Login Items switch keeps a job
        // loaded and refuses to run it, so a loaded watchdog may not run
        // either — and doctor cannot tell the difference.
        let check = MacAgent.watchdogVerdict(installed: true, watchdogLoaded: true, daemonRunning: false)
        XCTAssertEqual(check.outcome, .fail)
        XCTAssertTrue(check.detail.contains("NOT running"))
    }

    func testAPlistLaunchdIsNotRunningIsAFailureNotAPass() {
        // The independent audit's finding: the check used to pass on the
        // FILE, so `bootout` of both jobs left doctor reporting all-ok while
        // nothing applied the schedule.
        let both = MacAgent.watchdogVerdict(installed: true, watchdogLoaded: false, daemonRunning: false)
        XCTAssertEqual(both.outcome, .fail)
        XCTAssertTrue(both.detail.contains("NOTHING follows the schedule"))
        let watchdogOnly = MacAgent.watchdogVerdict(installed: true, watchdogLoaded: false, daemonRunning: true)
        XCTAssertEqual(watchdogOnly.outcome, .fail)
    }

    func testNotBeingAbleToAskLaunchdIsASkip() {
        // Never a pass: we would be claiming something we did not check.
        XCTAssertEqual(
            MacAgent.watchdogVerdict(installed: true, watchdogLoaded: nil, daemonRunning: true).outcome, .skip
        )
        XCTAssertEqual(
            MacAgent.watchdogVerdict(installed: true, watchdogLoaded: true, daemonRunning: nil).outcome, .skip
        )
    }

    // MARK: the rules follow the schedule

    func testRulesThatMatchTheSchedulePass() {
        XCTAssertEqual(MacAgent.scheduleVerdict(wantsBlock: true, isBlocking: true, mode: .blockAll).outcome, .pass)
        XCTAssertEqual(MacAgent.scheduleVerdict(wantsBlock: false, isBlocking: false, mode: .allow).outcome, .pass)
    }

    func testABlockTheScheduleWantsButNobodyLoadedIsAFailure() {
        // The fail-open case: frozen at an open hour, every other check green.
        let check = MacAgent.scheduleVerdict(wantsBlock: true, isBlocking: false, mode: .blockAll)
        XCTAssertEqual(check.outcome, .fail)
        XCTAssertTrue(check.detail.contains("NO block is loaded"))
    }

    func testABlockTheScheduleDoesNotWantIsAFailureToo() {
        let check = MacAgent.scheduleVerdict(wantsBlock: false, isBlocking: true, mode: .allow)
        XCTAssertEqual(check.outcome, .fail)
    }

    func testBlockOrNotSurvivesPfctlRewritingTheRules() {
        // What `pfctl -s rules` prints is not what we generated: it
        // normalises ports and spacing. The comparison must not depend on it.
        let generated = PfRuleset.build(policy: try! Policy.parse(document()), mode: .blockAll, note: nil)
        let asPfctlPrintsIt = """
        pass out quick on lo0 all flags S/SA keep state
        pass out quick proto udp from any port = 68 to any port = 67 keep state
        block drop out quick all
        """
        XCTAssertTrue(PfRuleset.blocks(generated))
        XCTAssertTrue(PfRuleset.blocks(asPfctlPrintsIt))
        XCTAssertFalse(PfRuleset.blocks(PfRuleset.build(
            policy: try! Policy.parse(document()), mode: .allow, note: nil)))
        XCTAssertFalse(PfRuleset.blocks("# block everything, says a comment\n"),
                       "a comment that mentions blocking is not a block")
    }
}

/// Someone with root can empty our anchor with one command, and the next
/// apply puts it back. That is the right behaviour — but it used to happen
/// silently, so enforcement could be switched off in bursts leaving nothing
/// behind. Measured on the box in a container: the flush gives internet
/// immediately, the block returns within one tick, and nothing was recorded.
final class TamperingWithTheAnchorTests: XCTestCase {
    private func temporaryLedger() -> (Ledger, String) {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("gk-tamper-\(UUID().uuidString).jsonl").path
        return (Ledger(path: path), path)
    }

    private func agent(_ pfctl: FakePfctl, ledger: Ledger) throws -> MacAgent {
        try MacAgent(
            policy: try Policy.parse(document()), clientKey: "laptop",
            pfctl: pfctl, ledger: ledger
        )
    }

    /// A ruleset with real rules in it, as a blocked period writes down.
    private func blockingRuleset() throws -> String {
        let policy = try Policy.parse(document())
        let text = PfRuleset.build(policy: policy, mode: .blockAll, note: nil)
        XCTAssertFalse(PfRuleset.ruleLines(text).isEmpty, "premise: this must have rules")
        return text
    }

    func testAnEmptiedAnchorIsNoticedAndRecorded() throws {
        let (ledger, path) = temporaryLedger()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let pfctl = FakePfctl()
        pfctl.persisted = [try blockingRuleset()]   // we wrote rules down
        pfctl.anchorLoaded = ""                     // pf reports none loaded

        let applied = try agent(pfctl, ledger: ledger).apply(at: mondayTenAM, commit: true)

        XCTAssertNotNil(applied.tampered)
        XCTAssertEqual(ledger.count(of: LedgerEvent.enforcementRestored), 1)
    }

    func testAReplacedAnchorIsNoticedAndRecorded() throws {
        // E4: someone loads their own rules into our anchor, say the same
        // ones without the final block.
        let (ledger, path) = temporaryLedger()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let pfctl = FakePfctl()
        let text = try blockingRuleset()
        pfctl.persisted = [text]
        pfctl.anchorLoaded = PfRuleset.ruleLines(text).dropLast().joined(separator: "\n")

        let applied = try agent(pfctl, ledger: ledger).apply(at: mondayTenAM, commit: true)

        XCTAssertTrue(applied.tampered?.contains("other than the ones written down") == true,
                      applied.tampered ?? "nil")
        XCTAssertEqual(ledger.count(of: LedgerEvent.enforcementRestored), 1)
    }

    func testTheSameReplacedListingIsRecordedOnce() throws {
        // If pf's live listing ever differs from its printed form for some
        // reason of its own, every tick would see a "replacement": the
        // ledger must not fill with them.
        let (ledger, path) = temporaryLedger()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let pfctl = FakePfctl()
        let text = try blockingRuleset()
        pfctl.persisted = [text]
        pfctl.anchorLoaded = "pass out quick all\n# \(UUID())"   // unique to this test
        let subject = try agent(pfctl, ledger: ledger)
        _ = try subject.apply(at: mondayTenAM, commit: true)
        pfctl.persisted = [text]
        _ = try subject.apply(at: mondayTenAM, commit: true)
        XCTAssertEqual(ledger.count(of: LedgerEvent.enforcementRestored), 1)
    }

    func testAnOrdinaryTickNoticesNothing() throws {
        // Runs every tick forever, so a false positive would fill the ledger
        // with alarms and teach the owner to ignore it.
        let (ledger, path) = temporaryLedger()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let pfctl = FakePfctl()
        let text = try blockingRuleset()
        pfctl.persisted = [text]
        pfctl.anchorLoaded = text                   // still loaded, as expected

        let applied = try agent(pfctl, ledger: ledger).apply(at: mondayTenAM, commit: true)

        XCTAssertNil(applied.tampered)
        XCTAssertEqual(ledger.count(of: LedgerEvent.enforcementRestored), 0)
    }

    func testAllowModeDoesNotLookLikeTamperingEvenThoughTheAnchorIsEmpty() throws {
        // In allow mode our ruleset is comments only, so an empty anchor is
        // correct. This is the case that makes the check compare against the
        // PERSISTED file rather than against what we are about to load.
        let (ledger, path) = temporaryLedger()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let policy = try Policy.parse(document())
        let allowText = PfRuleset.build(policy: policy, mode: .allow, note: nil)
        XCTAssertTrue(PfRuleset.ruleLines(allowText).isEmpty, "premise: allow has no rules")

        let pfctl = FakePfctl()
        pfctl.persisted = [allowText]
        pfctl.anchorLoaded = ""

        let applied = try agent(pfctl, ledger: ledger).apply(at: mondayTenAM, commit: true)

        XCTAssertNil(applied.tampered)
        XCTAssertEqual(ledger.count(of: LedgerEvent.enforcementRestored), 0)
    }

    func testAFreshInstallIsNotTreatedAsTampering() throws {
        // Nothing persisted yet: the anchor is empty because we have never
        // written anything, not because anyone removed it.
        let (ledger, path) = temporaryLedger()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let pfctl = FakePfctl()
        pfctl.persisted = []
        pfctl.anchorLoaded = ""

        let applied = try agent(pfctl, ledger: ledger).apply(at: mondayTenAM, commit: true)

        XCTAssertNil(applied.tampered)
        XCTAssertEqual(ledger.count(of: LedgerEvent.enforcementRestored), 0)
    }

    func testDoctorReportsTheCountAndDoesNotCallItAFailure() throws {
        // A check nothing calls does not exist, and a FAIL here would be
        // wrong: the rules are back by the time anyone reads it.
        let (ledger, path) = temporaryLedger()
        defer { try? FileManager.default.removeItem(atPath: path) }
        ledger.record(LedgerEvent.enforcementRestored)
        ledger.record(LedgerEvent.enforcementRestored)

        let agent = try agent(FakePfctl(), ledger: ledger)
        let check = agent.checks(at: mondayTenAM)
            .first { $0.name == "rules removed behind our back" }

        XCTAssertNotNil(check, "the check is not wired into doctor")
        XCTAssertEqual(check?.outcome, .warn)
        XCTAssertTrue(check?.detail.contains("2 time") ?? false, check?.detail ?? "")
    }

    func testAnUnhealthyPfIsNotReportedAsTampering() throws {
        // pf being off is its own, louder problem, and `pfctl -d` leaves the
        // anchor unreadable rather than empty. Reporting both would describe
        // one fault as two.
        let (ledger, path) = temporaryLedger()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let pfctl = FakePfctl()
        pfctl.persisted = [try blockingRuleset()]
        pfctl.anchorLoaded = ""
        pfctl.enabled = false
        pfctl.enableFails = true

        let applied = try agent(pfctl, ledger: ledger).apply(at: mondayTenAM, commit: true)

        XCTAssertNotNil(applied.notEnforcing)
        XCTAssertNil(applied.tampered)
        XCTAssertEqual(ledger.count(of: LedgerEvent.enforcementRestored), 0)
    }
}

/// A SIGSTOPped daemon keeps its pid: launchd says running, the watchdog stood
/// down, and doctor could be all green with nothing following the schedule.
/// Found by the second adversarial review.
final class DaemonLivenessTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_000_000)

    func testAProcessThatHasNotAppliedForThreeMinutesIsNotWorking() {
        let stale = now.addingTimeInterval(-MacAgent.staleAfterSeconds - 1)
        XCTAssertEqual(MacAgent.daemonIsWorking(hasProcess: true, lastApplied: stale, now: now), false)
    }

    func testARecentApplyWithAProcessIsWorking() {
        let recent = now.addingTimeInterval(-30)
        XCTAssertEqual(MacAgent.daemonIsWorking(hasProcess: true, lastApplied: recent, now: now), true)
    }

    func testNoProcessIsNotWorkingHoweverRecent() {
        XCTAssertEqual(MacAgent.daemonIsWorking(hasProcess: false, lastApplied: now, now: now), false)
    }

    func testCouldNotAskIsUnknown() {
        XCTAssertNil(MacAgent.daemonIsWorking(hasProcess: nil, lastApplied: now, now: now))
    }

    func testAFrozenDaemonFailsDoctor() {
        let verdict = MacAgent.watchdogVerdict(installed: true, watchdogLoaded: true,
            daemonRunning: MacAgent.daemonIsWorking(
                hasProcess: true, lastApplied: now.addingTimeInterval(-600), now: now))
        XCTAssertEqual(verdict.outcome, .fail)
        XCTAssertTrue(verdict.detail.contains("the daemon is NOT running"))
    }
}

final class AFutureHeartbeatIsNotFreshTests: XCTestCase {
    func testAFileDatedInTheFutureDoesNotMakeAFrozenDaemonLookAlive() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let future = now.addingTimeInterval(365 * 86_400)   // touch -t 2030...
        XCTAssertEqual(MacAgent.daemonIsWorking(hasProcess: true, lastApplied: future, now: now), false)
        XCTAssertEqual(MacAgent.daemonIsWorking(hasProcess: true, lastApplied: now.addingTimeInterval(5),
                                                now: now), true, "a small clock step is not a freeze")
    }
}

/// Failing closed is written to the ledger once per failure, as on the box:
/// the daemon ticks every 30 seconds, and a line per tick would bury the
/// events that matter.
final class FailingClosedIsRecordedTests: XCTestCase {
    private func ledger() -> Ledger {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidegate-ledger-\(UUID().uuidString).jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        return Ledger(path: file.path)
    }

    private func failures(_ ledger: Ledger) -> [[String: Any]] {
        ledger.records().filter { $0["kind"] as? String == LedgerEvent.failedClosed }
    }

    func testAnUnreadablePolicyIsRecordedOnceWhileItLasts() throws {
        let ledger = ledger()
        let pfctl = FakePfctl()
        try MacAgent.failClosed(pfctl: pfctl, ledger: ledger, reason: "policy unreadable")
        try MacAgent.failClosed(pfctl: pfctl, ledger: ledger, reason: "policy unreadable")
        XCTAssertEqual(failures(ledger).count, 1)
        XCTAssertEqual(failures(ledger).first?["reason"] as? String, "policy unreadable")
    }

    func testAFailedApplyIsRecordedOnceWhileItLasts() throws {
        let ledger = ledger()
        let pfctl = FakePfctl()
        let agent = try MacAgent(policy: try Policy.parse(document()), clientKey: "laptop",
                                 pfctl: pfctl, ledger: ledger)
        for _ in 0..<2 {
            pfctl.failLoads = 1   // the intended rules fail; the panic rules load
            let applied = try agent.apply(at: mondayTenAM, commit: true)
            XCTAssertNotNil(applied.panickedWith)
        }
        XCTAssertEqual(failures(ledger).count, 1)
    }

    func testARecoveryThenAnotherFailureIsRecordedAgain() throws {
        let ledger = ledger()
        let pfctl = FakePfctl()
        let agent = try MacAgent(policy: try Policy.parse(document()), clientKey: "laptop",
                                 pfctl: pfctl, ledger: ledger)
        pfctl.failLoads = 1
        _ = try agent.apply(at: mondayTenAM, commit: true)
        _ = try agent.apply(at: mondayTenAM, commit: true)   // recovers
        pfctl.failLoads = 1
        _ = try agent.apply(at: mondayTenAM, commit: true)
        XCTAssertEqual(failures(ledger).count, 2)
    }
}
