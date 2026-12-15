// Lock persistence, the ledger, and what the agent does with a grant.
//
// The state machine itself is covered by the shared fixtures
// (LockConformanceTests). This is the part that only exists on the Mac: files
// on disk, and the blend of schedule and unlock that decides what is loaded.

import XCTest
@testable import TidegateCore

final class LockStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lock-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func store() -> LockStore {
        LockStore(path: directory.appendingPathComponent("lock.json").path)
    }

    func testAVersion2GrantEndsRatherThanRunningOn() throws {
        // Version 2 baselines carry no boot, so there is no knowing whether
        // the grant was taken in this boot. Reading it as a reboot is the safe
        // answer, and the one the box gives for the same file.
        let path = directory.appendingPathComponent("lock.json")
        let version2 = """
        {"version": 2, "emergencies_used": 1,
         "grant": {"granted_at": "2026-12-07T09:00:00Z", "monotonic_at_grant": 30.0,
                   "duration_seconds": 1800.0, "scope": null, "emergency": true}}
        """
        try version2.write(to: path, atomically: true, encoding: .utf8)
        let state = try store().load()
        XCTAssertNotNil(state.grant, "a version 2 grant must decode, not be discarded")
        XCTAssertNil(state.grant?.bootAtGrant)
        let later = Instant.at(wall: Date(), monotonic: 45)
        XCTAssertNil(Lock.reconcile(state, at: later).state.grant)
        XCTAssertEqual(state.emergenciesUsed, 1, "the lifetime count survives")
    }

    func testTheBootSurvivesTheRoundTrip() throws {
        let subject = store()
        let moment = Instant.at(wall: Date(), monotonic: 30, boot: "boot-a")
        let state = try Lock.beginRequest(LockState(), settings: LockSettings(), at: moment)
        try subject.save(state)
        XCTAssertEqual(try subject.load().pending?.bootAtRequest, "boot-a")
    }

    func testTheRealBootIdentifierIsReadable() {
        // "" would silently degrade reboot detection to the uptime rule that
        // misses reboots. Every Mac this runs on should have one.
        XCTAssertFalse(Instant.now().boot.isEmpty)
    }

    func testAMissingFileIsAFreshLockNotAnError() throws {
        // Nothing has happened yet. Throwing here would make a first run look
        // like tampering.
        let state = try store().load()
        XCTAssertNil(state.pending)
        XCTAssertEqual(state.emergenciesUsed, 0)
    }

    func testAFullStateSurvivesTheRoundTrip() throws {
        let subject = store()
        let settings = LockSettings()
        let moment = Instant.at(wall: Date(timeIntervalSince1970: 1_796_633_910), monotonic: 500)
        var state = try Lock.beginRequest(
            LockState(), settings: settings, at: moment, scope: ["laptop"]
        )
        state = try Lock.confirmRequest(
            state, settings: settings,
            at: Instant.at(wall: moment.wall.addingTimeInterval(900), monotonic: 1400)
        )
        state.emergenciesUsed = 3
        try subject.save(state)

        let loaded = try subject.load()
        XCTAssertEqual(loaded.emergenciesUsed, 3)
        XCTAssertEqual(loaded.grant?.scope, ["laptop"])
        XCTAssertEqual(loaded.grant?.durationSeconds, 1800)
        XCTAssertEqual(loaded.grant?.monotonicAtGrant, 1400)
        XCTAssertEqual(loaded.grant?.emergency, false)
        // The monotonic baseline is the authority, so it must survive exactly.
        XCTAssertEqual(
            Lock.phase(of: loaded, at: Instant.at(wall: Date(), monotonic: 1500)), .granted
        )
    }

    func testAPendingRequestSurvivesWithItsScope() throws {
        let subject = store()
        let moment = Instant.at(wall: Date(), monotonic: 10)
        let state = try Lock.beginRequest(
            LockState(), settings: LockSettings(), at: moment, scope: ["laptop", "phone"]
        )
        try subject.save(state)
        XCTAssertEqual(try subject.load().pending?.scope, ["laptop", "phone"])
    }

    func testAnOlderFormatKeepsTheCountAndDropsTheRest() throws {
        // Version 1 stored wall-clock deadlines. There is no safe conversion —
        // a wall deadline says nothing about monotonic time — but the lifetime
        // emergency count is the one thing worth carrying across.
        let path = directory.appendingPathComponent("lock.json").path
        try #"{"version": 1, "emergencies_used": 4, "pending": {"deadline": "nope"}}"#
            .write(toFile: path, atomically: true, encoding: .utf8)
        let state = try LockStore(path: path).load()
        XCTAssertEqual(state.emergenciesUsed, 4)
        XCTAssertNil(state.pending, "a v1 deadline must not be guessed at")
    }

    func testGarbageIsRefusedRatherThanReadAsAFreshLock() throws {
        // "Unreadable" and "nothing has happened" must not look the same to
        // whoever reports on the file (doctor). Transactions recover from it
        // instead — next test — because the ledger, not this file, floors
        // the emergency count.
        let path = directory.appendingPathComponent("lock.json").path
        try "not json at all".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try LockStore(path: path).load())
    }

    func testADamagedFileDoesNotTakeTheEmergencyAwayOrRefillIt() throws {
        // An adversarial review found a corrupt lock file made every unlock
        // action throw until root deleted it, where the box carries on.
        let statePath = directory.appendingPathComponent("lock.json").path
        let ledger = Ledger(path: directory.appendingPathComponent("audit.jsonl").path)
        ledger.record(LedgerEvent.emergencyUsed)          // one spent, earlier
        try "not json at all".write(toFile: statePath, atomically: true, encoding: .utf8)
        let keeper = LockKeeper(
            settings: LockSettings(), store: LockStore(path: statePath), ledger: ledger)

        let after = try keeper.emergency(at: Instant.at(wall: Date(), monotonic: 10))

        XCTAssertNotNil(after.grant, "the emergency must still work")
        XCTAssertEqual(after.emergenciesUsed, 2, "floored by the ledger, then this one")
    }

    func testTheStateIsWrittenRootOnlyAndLeavesNoTemporaryBehind() throws {
        let subject = store()
        try subject.save(LockState(emergenciesUsed: 1))
        let attributes = try FileManager.default.attributesOfItem(atPath: subject.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        let leftovers = try FileManager.default
            .contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(".") }
        XCTAssertEqual(leftovers, [], "a temporary file was left behind")
    }

    func testATransactionExcludesEveryoneElseWhileItRuns() throws {
        // The guarantee in one assertion: while a transaction is open, a second
        // attempt to take the lock fails. flock contends between descriptors,
        // not processes, so this proves it without a second process (verified
        // against flock(2) on this machine before relying on it).
        let subject = store()
        var contended = false
        try subject.transact { state in
            let other = open(subject.path + ".lock", O_RDWR)
            XCTAssertGreaterThanOrEqual(other, 0)
            contended = flock(other, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
            close(other)
            return state
        }
        XCTAssertTrue(contended, "another writer could have interleaved here")
    }

    func testATransactionSeesWritesThatLandedBeforeIt() throws {
        // Why the change runs INSIDE the lock rather than being handed state
        // read before it: a stale copy is how a spent lifetime emergency gets
        // refunded.
        let subject = store()
        try subject.save(LockState(emergenciesUsed: 2))
        var seen = -1
        try subject.transact { state in
            seen = state.emergenciesUsed
            return state
        }
        XCTAssertEqual(seen, 2)
    }

    func testAThrowingTransactionReleasesTheLockAndWritesNothing() throws {
        let subject = store()
        try subject.save(LockState(emergenciesUsed: 1))
        struct Boom: Error {}
        XCTAssertThrowsError(try subject.transact { _ in throw Boom() })
        // Released: the next transaction must not hang or fail.
        let after = try subject.transact { $0 }
        XCTAssertEqual(after.emergenciesUsed, 1, "a failed transaction changed the state")
    }

    func testTheSentinelIsRootOnlyToo() throws {
        let subject = store()
        try subject.transact { $0 }
        let attributes = try FileManager.default
            .attributesOfItem(atPath: subject.path + ".lock")
        // 600: a world-writable sentinel would let anyone hold the lock open
        // and stall every transition.
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testADryRunStoreWritesNothing() throws {
        let path = directory.appendingPathComponent("lock.json").path
        let subject = LockStore(path: path, dryRun: true)
        try subject.save(LockState(emergenciesUsed: 9))
        try subject.transact { _ in LockState(emergenciesUsed: 9) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: path + ".lock"),
            "a dry run must not even create the sentinel"
        )
    }
}

final class LedgerTests: XCTestCase {
    private var path: String!

    override func setUpWithError() throws {
        path = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ledger-\(UUID().uuidString)/audit.jsonl").path
    }

    func testOneCorruptByteLosesOneLineNotTheWholeCount() throws {
        // A strict UTF-8 read returned nothing for one bad byte anywhere, so
        // every count became 0 and the floor under the emergency allowance
        // silently disappeared. Bytes built numerically: an escape in a
        // string literal is how the box's version of this test first tested
        // nothing at all. Same four lines as the box's test.
        let newline = Data([0x0A])
        let good = Data(#"{"at": "2026-12-07T09:00:00Z", "kind": "emergency_used"}"#.utf8) + newline
        // Damage inside the timestamp: still an emergency, still counted —
        // over-counting is the safe direction for a floor.
        let damaged = Data(#"{"at": ""#.utf8) + Data([0xFF, 0xFE])
            + Data(#"", "kind": "emergency_used"}"#.utf8) + newline
        // Damage that breaks the structure: skipped, not fatal.
        let broken = Data(#"{"at": "x", "kind": "emergency_used""#.utf8) + Data([0xFF]) + newline
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        XCTAssertNil(String(data: damaged, encoding: .utf8), "premise: invalid UTF-8")
        FileManager.default.createFile(atPath: path, contents: good + damaged + broken + good)
        XCTAssertEqual(Ledger(path: path).count(of: LedgerEvent.emergencyUsed), 3)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(
            at: URL(fileURLWithPath: path).deletingLastPathComponent()
        )
    }

    func testEventsAccumulateRatherThanReplace() throws {
        let ledger = Ledger(path: path)
        ledger.record(LedgerEvent.emergencyUsed)
        ledger.record(LedgerEvent.unlockRequested)
        ledger.record(LedgerEvent.emergencyUsed)
        XCTAssertEqual(ledger.count(of: LedgerEvent.emergencyUsed), 2)
        XCTAssertEqual(ledger.count(of: LedgerEvent.unlockRequested), 1)
        XCTAssertEqual(ledger.count(of: "never_happened"), 0)
    }

    func testATruncatedLastLineDoesNotHideTheHistoryBeforeIt() throws {
        let ledger = Ledger(path: path)
        ledger.record(LedgerEvent.emergencyUsed)
        ledger.record(LedgerEvent.emergencyUsed)
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"kind": "emergency_used""#.utf8))
        try handle.close()
        XCTAssertEqual(
            ledger.count(of: LedgerEvent.emergencyUsed), 2,
            "a half-written line must not cost us the earlier ones"
        )
    }

    func testADryRunLedgerWritesNothing() {
        Ledger(path: path, dryRun: true).record(LedgerEvent.emergencyUsed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testRecordingNeverThrowsEvenSomewhereUnwritable() {
        // Losing a ledger line must not stop enforcement: the caller is
        // usually in the middle of changing the firewall.
        Ledger(path: "/dev/null/impossible/audit.jsonl").record(LedgerEvent.emergencyUsed)
    }
}

final class AgentDecisionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("decision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A policy that blocks this client all day, so any `allow` can only have
    /// come from the commitment layer.
    private func blockedPolicy() throws -> Policy {
        try Policy.parse([
            "version": 1,
            "timezone": "UTC",
            "clients": [
                "laptop": ["label": "MacBook", "mac": "11:22:33:44:55:66"],
                "phone": ["label": "iPhone", "mac": "aa:bb:cc:dd:ee:ff"],
            ],
            "windows": [[
                "name": "all day", "mode": "block_all", "days": ["everyday"],
                "start": "00:00", "end": "24:00",
            ]],
            "lock": [
                "unlock_delay_minutes": 0, "confirm_window_minutes": 5,
                "unlock_duration_minutes": 30, "emergency_allowance": 1,
            ],
        ])
    }

    private func keeper(_ policy: Policy) -> LockKeeper {
        LockKeeper(
            settings: policy.lock,
            store: LockStore(path: directory.appendingPathComponent("lock.json").path),
            ledger: Ledger(path: directory.appendingPathComponent("audit.jsonl").path)
        )
    }

    private func agent(_ policy: Policy, _ lock: LockKeeper?) throws -> MacAgent {
        try MacAgent(policy: policy, clientKey: "laptop", pfctl: Pfctl(dryRun: true), lock: lock)
    }

    /// E7: with the schedule wired in, as the CLI and daemon build it
    /// (makeLock), a wait counts only while its block is on.
    func testTheWaitCountsOnlyDuringTheBlock() throws {
        let policy = try Policy.parse([
            "version": 1, "timezone": "UTC",
            "clients": ["laptop": ["label": "MacBook", "mac": "11:22:33:44:55:66"]],
            "windows": [["name": "evening", "mode": "block_all", "days": ["everyday"],
                         "start": "22:00", "end": "23:00"]],
        ])
        let keeper = LockKeeper(
            settings: policy.lock,
            store: LockStore(path: directory.appendingPathComponent("lock.json").path),
            ledger: Ledger(path: directory.appendingPathComponent("audit.jsonl").path),
            restrictedAt: { policy.restrictedClients(at: $0) }
        )
        let evening = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-07T21:44:00Z"))
        func at(_ minutes: Double) -> Instant {
            Instant.at(wall: evening.addingTimeInterval(minutes * 60), monotonic: minutes * 60)
        }

        XCTAssertThrowsError(try keeper.request(at: at(0)), "16 minutes before the block: nothing to lift") {
            XCTAssertEqual(($0 as? LockError)?.description, Lock.nothingBlocked)
        }
        XCTAssertNotNil(try keeper.request(at: at(71)).pending, "22:55, inside the block")
        XCTAssertEqual(Lock.phase(of: try keeper.state(at: at(75)), at: at(75)), .waiting, "22:59")
        // 23:01: the block is over, six minutes into a fifteen-minute wait.
        try keeper.tick(at: at(77))
        XCTAssertNil(try keeper.store.load().pending, "dropped and saved, not paused")
    }

    func testWithoutACommitmentLayerTheScheduleIsTheWholeAnswer() throws {
        let policy = try blockedPolicy()
        let decision = try agent(policy, nil).decision()
        XCTAssertEqual(decision.mode, .blockAll)
        XCTAssertFalse(decision.isUnlocked)
        XCTAssertNil(MacAgent.unlockNote(decision))
    }

    func testAMaturedRequestIsNotAnUnlock() throws {
        // The confirm is the commitment. A request that merely ripened must
        // not lift anything, or you get unblocked while distracted.
        let policy = try blockedPolicy()
        let lock = keeper(policy)
        _ = try lock.request(scope: ["laptop"])
        XCTAssertEqual(try agent(policy, lock).decision().mode, .blockAll)
    }

    func testAConfirmedUnlockLiftsTheBlockAndSaysWhy() throws {
        let policy = try blockedPolicy()
        let lock = keeper(policy)
        _ = try lock.request(scope: ["laptop"])
        _ = try lock.confirm()
        let decision = try agent(policy, lock).decision()
        XCTAssertEqual(decision.mode, .allow)
        XCTAssertEqual(decision.scheduled, .blockAll, "the schedule is still blocking")
        XCTAssertTrue(decision.isUnlocked)
        let note = try XCTUnwrap(MacAgent.unlockNote(decision))
        XCTAssertTrue(note.contains("block_all"), "the note must name what it overrode")
        XCTAssertFalse(note.contains("EMERGENCY"))
    }

    func testAnEmergencyUnlockIsLabelledAsOne() throws {
        let policy = try blockedPolicy()
        let lock = keeper(policy)
        _ = try lock.emergency()
        let note = try XCTUnwrap(MacAgent.unlockNote(try agent(policy, lock).decision()))
        XCTAssertTrue(note.contains("EMERGENCY"), "spending an allowance is not an open hour")
    }

    func testDeletingTheStateDoesNotRefillTheEmergencyAllowance() throws {
        // The allowance is for life. Deleting a root-owned JSON file is the
        // obvious way to get more, and the ledger is what makes that fail.
        let policy = try blockedPolicy()   // allowance: 1
        let lock = keeper(policy)
        _ = try lock.emergency()
        try FileManager.default.removeItem(atPath: lock.store.path)

        XCTAssertEqual(try lock.state().emergenciesUsed, 1, "the count came back")
        XCTAssertThrowsError(try lock.emergency()) { error in
            XCTAssertTrue(
                "\(error)".contains("emergency"),
                "a second emergency must still be refused: \(error)"
            )
        }
    }

    func testADamagedStateDoesNotRefillTheEmergencyAllowanceEither() throws {
        let policy = try blockedPolicy()
        let lock = keeper(policy)
        _ = try lock.emergency()
        try "{ not json".write(toFile: lock.store.path, atomically: true, encoding: .utf8)
        // An unreadable record is a fault to report, not a clean slate: the
        // read fails loudly and doctor says so.
        XCTAssertThrowsError(try lock.state())
        let check = try agent(policy, lock).checks()
            .first { $0.name.contains("unlock history") }
        XCTAssertEqual(check?.outcome, .fail)
    }

    func testTheCorrectedCountIsWrittenBackOnTheNextTransition() throws {
        let policy = try blockedPolicy()
        let lock = keeper(policy)
        _ = try lock.emergency()
        try FileManager.default.removeItem(atPath: lock.store.path)
        // Any successful transition will do; a failed one writes nothing,
        // which is how this test first went wrong.
        _ = try lock.request()
        let onDisk = try LockStore(path: lock.store.path).load()
        XCTAssertEqual(onDisk.emergenciesUsed, 1, "the file still claims a refund")
        XCTAssertEqual(lock.emergencyDiscrepancy(try lock.state()), 0)
    }

    func testAnUnlockScopedToAnotherClientDoesNotLiftThisMac() throws {
        let policy = try blockedPolicy()
        let lock = keeper(policy)
        _ = try lock.emergency(scope: ["phone"])
        XCTAssertEqual(try agent(policy, lock).decision().mode, .blockAll)
    }

    func testTheRulesetItselfCarriesTheReason() throws {
        // Somebody reading /etc/pf.anchors/tidegate must be able to see why
        // nothing is blocked. An empty anchor looks identical to "no block
        // configured".
        let policy = try blockedPolicy()
        let lock = keeper(policy)
        _ = try lock.emergency()
        let applied = try agent(policy, lock).apply(commit: false)
        XCTAssertEqual(applied.mode, .allow)
        XCTAssertTrue(applied.ruleset.contains("Not the schedule"))
        XCTAssertTrue(applied.ruleset.contains("EMERGENCY"))
    }

    func testAnExpiredGrantGoesBackToTheSchedule() throws {
        let policy = try blockedPolicy()
        let lock = keeper(policy)
        // Grant it in the past, measured on the monotonic clock the lock
        // actually uses, so it is already spent.
        let past = Instant.now()
        let expired = Instant.at(
            wall: past.wall, monotonic: past.monotonic - 1801
        )
        _ = try lock.emergency(at: expired)
        XCTAssertEqual(try agent(policy, lock).decision().mode, .blockAll)
    }
}

extension LockStoreTests {
    func testATransactionThatChangesNothingDoesNotRewriteTheFile() throws {
        // The daemon ticks every 30 seconds. Rewriting a root-owned file each
        // time would be pointless churn.
        let subject = store()
        try subject.save(LockState(emergenciesUsed: 1))
        let before = try FileManager.default
            .attributesOfItem(atPath: subject.path)[.modificationDate] as? Date
        try subject.transact { $0 }
        let after = try FileManager.default
            .attributesOfItem(atPath: subject.path)[.modificationDate] as? Date
        XCTAssertEqual(before, after, "an unchanged transaction rewrote the file")
    }
}
