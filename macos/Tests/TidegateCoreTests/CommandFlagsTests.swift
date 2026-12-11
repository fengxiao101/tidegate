import XCTest
@testable import TidegateCore

final class CommandFlagsTests: XCTestCase {
    /// Every command but the two pure questions, `status` and `rules`.
    private let notPurelyAQuestion = ["apply", "run", "selftest", "unlock", "watchdog", "doctor",
                                      "validate", "probe", "trust", "paths", "pfconf", "log",
                                      "blocking", "compare", "record-forced"]

    func testAtIsRefusedByEveryCommandThatIsNotPurelyAQuestion() {
        // The security property: choosing the moment on a command that acts
        // is an unlock with extra steps. It lived untested in the CLI until
        // this table moved here.
        for command in notPurelyAQuestion {
            XCTAssertNotNil(CommandFlags.refusal(command: command, given: ["--at"]),
                            "--at must be refused by \(command)")
        }
        XCTAssertNil(CommandFlags.refusal(command: "status", given: ["--at"]))
        XCTAssertNil(CommandFlags.refusal(command: "rules", given: ["--at"]))
    }

    func testTheReportedCaseIsRefusedAndSaysWhere() {
        let refusal = CommandFlags.refusal(command: "apply", given: ["--mode"])
        XCTAssertEqual(refusal, "--mode does nothing for `apply` — it is for: rules")
    }

    func testFlagsEveryCommandSharesAreNeverRefused() {
        XCTAssertNil(CommandFlags.refusal(
            command: "doctor", given: ["--policy", "--client", "--lock-state", "--ledger", "--help"]))
    }

    func testWhatTheInstalledJobsPassStillWorks() throws {
        // Read from the real launchd plists, not a copy of their arguments:
        // refusing a flag one of them passes would install a daemon that
        // exits on start, and a hardcoded list here would not notice.
        let ops = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ops")
        for name in ["tidegate.daemon.plist", "tidegate.watchdog.plist"] {
            let data = try Data(contentsOf: ops.appendingPathComponent(name))
            let plist = try XCTUnwrap(
                try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            let arguments = try XCTUnwrap(plist["ProgramArguments"] as? [String])
            let command = arguments[1]
            let flags = Set(arguments.filter { $0.hasPrefix("--") })
            XCTAssertFalse(flags.isEmpty, "premise: \(name) passes flags")
            XCTAssertNil(CommandFlags.refusal(command: command, given: flags),
                         "\(name) runs `\(command)` with a flag it would refuse")
        }
    }
}

/// `unlock request --commit --policy weak.json` took its delay, length and
/// emergency allowance from weak.json. Found by the second adversarial review.
final class CommittedChangesUseTheInstalledPolicyTests: XCTestCase {
    func testAForeignPolicyCannotCommitToTheInstalledLock() {
        let refusal = CommandFlags.foreignPolicyRefusal(
            commit: true, lockStatePath: InstallPaths.lockState, policyPath: "/tmp/weak.json")
        XCTAssertNotNil(refusal)
        XCTAssertTrue(refusal?.contains("only the installed policy") ?? false)
    }

    func testTheInstalledPolicyByAnyPathIsFine() throws {
        // /etc is /private/etc on macOS: the same file, spelled differently.
        XCTAssertNil(CommandFlags.foreignPolicyRefusal(
            commit: true, lockStatePath: InstallPaths.lockState,
            policyPath: "/private" + InstallPaths.policy))
    }

    func testASymlinkToTheInstalledLockIsTheInstalledLock() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("lock.json")
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: InstallPaths.lockState)
        XCTAssertNotNil(CommandFlags.foreignPolicyRefusal(
            commit: true, lockStatePath: link.path, policyPath: "/tmp/weak.json"))
    }

    func testADryRunOrATestSetupIsUnaffected() {
        XCTAssertNil(CommandFlags.foreignPolicyRefusal(
            commit: false, lockStatePath: InstallPaths.lockState, policyPath: "/tmp/weak.json"))
        XCTAssertNil(CommandFlags.foreignPolicyRefusal(
            commit: true, lockStatePath: "/tmp/test-lock.json", policyPath: "/tmp/weak.json"))
    }
}

/// Ways round "a committed change takes the installed policy", found by the
/// third adversarial review.
final class InstalledStateIsTheInstalledStateTests: XCTestCase {
    func testAFirmlinkSpellingOfTheInstalledLockIsTheInstalledLock() {
        let firmlinked = "/System/Volumes/Data/private" + InstallPaths.lockState
        XCTAssertTrue(CommandFlags.sameFile(firmlinked, InstallPaths.lockState))
        XCTAssertNotNil(CommandFlags.foreignPolicyRefusal(
            commit: true, lockStatePath: firmlinked, policyPath: "/tmp/weak.json"))
    }

    func testTheLedgerMustBeTheInstalledLedger() {
        let refusal = CommandFlags.foreignPolicyRefusal(
            commit: true, lockStatePath: InstallPaths.lockState,
            policyPath: InstallPaths.policy, ledgerPath: "/dev/null")
        XCTAssertTrue(refusal?.contains("installed ledger") ?? false, "\(String(describing: refusal))")
    }

    func testAPolicyEditedUnderTheDaemonIsRefused() {
        let loaded = Data("{\"version\": 1}".utf8)
        let edited = Data("{\"version\": 1, \"lock\": {}}".utf8)
        XCTAssertNotNil(CommandFlags.editedPolicyRefusal(installed: edited, inForce: loaded))
        XCTAssertNil(CommandFlags.editedPolicyRefusal(installed: loaded, inForce: loaded))
        XCTAssertNil(CommandFlags.editedPolicyRefusal(installed: edited, inForce: nil),
                     "no daemon has recorded a policy: nothing to compare with")
    }

    func testTheDaemonItselfIsNotHeldToTheCopyItWrites() {
        XCTAssertFalse(CommandFlags.followsPolicyInForce.contains("run"))
        XCTAssertFalse(CommandFlags.followsPolicyInForce.contains("watchdog"))
        XCTAssertTrue(CommandFlags.followsPolicyInForce.contains("unlock"))
    }
}

final class TheInstalledClientTests: XCTestCase {
    func testAnotherClientIsRefusedForCommittedChanges() {
        XCTAssertNotNil(CommandFlags.otherClientRefusal(given: "phone", installed: "laptop"))
        XCTAssertNil(CommandFlags.otherClientRefusal(given: "laptop", installed: "laptop"))
        XCTAssertNil(CommandFlags.otherClientRefusal(given: "phone", installed: nil),
                     "not installed: nothing to compare with")
    }

    func testTheInstalledClientIsReadFromTheDaemonsPlist() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let plist: [String: Any] = ["ProgramArguments": ["/x", "run", "--client", "laptop", "--commit"]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: file)
        XCTAssertEqual(InstallPaths.installedClient(plist: file.path), "laptop")
        XCTAssertNil(InstallPaths.installedClient(plist: "/nonexistent.plist"))
    }
}

/// When the client and edited-policy refusals apply. This used to be decided
/// in the CLI, where no test reached it.
final class ChangesInstalledStateTests: XCTestCase {
    func testACommittedPolicyCommandOnTheInstalledLock() {
        for command in ["apply", "unlock", "selftest"] {
            XCTAssertTrue(CommandFlags.changesInstalledState(
                command: command, commit: true, lockStatePath: InstallPaths.lockState), command)
        }
    }

    func testNotWithoutCommitNotForOtherCommandsNotForATestSetup() {
        XCTAssertFalse(CommandFlags.changesInstalledState(
            command: "apply", commit: false, lockStatePath: InstallPaths.lockState))
        XCTAssertFalse(CommandFlags.changesInstalledState(
            command: "run", commit: true, lockStatePath: InstallPaths.lockState))
        XCTAssertFalse(CommandFlags.changesInstalledState(
            command: "apply", commit: true, lockStatePath: "/tmp/elsewhere/lock.json"))
    }
}
