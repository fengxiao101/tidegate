// The command-line tool, run as a binary. main.swift is glue the core's unit
// tests never reach — argument parsing, which refusal applies when, exit
// codes — and one of its jobs is refusing unsafe invocations. Every case here
// runs without root and writes only to a temporary directory.
import Foundation
import TidegateCore
import XCTest

final class CLITests: XCTestCase {
    /// `swift test` builds every product, and puts the tool beside this bundle.
    private static let binary: URL = {
        let bundle = Bundle.allBundles.first { $0.bundlePath.hasSuffix(".xctest") }
        return bundle!.bundleURL.deletingLastPathComponent().appendingPathComponent("tidegatectl")
    }()
    private static let example = Fixtures.examplePolicy.path

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidegate-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { [dir] in try? FileManager.default.removeItem(at: dir!) }
    }

    private func path(_ name: String) -> String { dir.appendingPathComponent(name).path }

    private func run(_ arguments: String...) throws -> (status: Int32, out: String, err: String) {
        try run(arguments)
    }

    /// Every command here answers in well under a second. One that does not
    /// (`run` with its guard removed starts the daemon loop) is stopped and
    /// fails the test, rather than hanging the suite. GOTCHA: Process gives
    /// the child its own process group, so nothing outside kills it for us.
    private static let deadline: DispatchTimeInterval = .seconds(30)

    private func run(_ arguments: [String]) throws -> (status: Int32, out: String, err: String) {
        let process = Process()
        process.executableURL = Self.binary
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        // Read while it runs: a pipe holds only a few KB, and a child whose
        // output does not fit blocks at exit until someone reads it.
        let stdout = Self.drain(out), stderr = Self.drain(err)
        if exited.wait(timeout: .now() + Self.deadline) == .timedOut {
            process.terminate()
            process.waitUntilExit()
            XCTFail("tidegatectl \(arguments.joined(separator: " ")) did not exit; stopped it")
        }
        return (process.terminationStatus, String(decoding: stdout(), as: UTF8.self),
                String(decoding: stderr(), as: UTF8.self))
    }

    /// Reads a pipe to its end on another thread; the result waits for it.
    private static func drain(_ pipe: Pipe) -> () -> Data {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var data = Data()
        DispatchQueue.global().async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        return { done.wait(); return data }
    }

    /// The flags a test setup passes: its own lock state and ledger, so a
    /// committed change touches nothing installed.
    private var testSetup: [String] {
        ["--policy", path("policy.json"), "--lock-state", path("lock.json"),
         "--ledger", path("audit.jsonl"), "--client", "laptop"]
    }

    private func copyExample() throws {
        try FileManager.default.copyItem(atPath: Self.example, toPath: path("policy.json"))
    }

    /// The example policy with its windows replaced, so an unlock test does
    /// not depend on the time of day it runs: a wait counts only during a
    /// block (docs/09 E7).
    private func writeExample(blockingAllDay: Bool) throws {
        var policy = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: Fixtures.examplePolicy)) as? [String: Any])
        policy["windows"] = blockingAllDay
            ? [["name": "all day", "mode": "block_all", "days": ["everyday"], "start": "00:00", "end": "24:00"]]
            : []
        try JSONSerialization.data(withJSONObject: policy).write(to: URL(fileURLWithPath: path("policy.json")))
    }

    // MARK: - Refusals

    func testVersionNamesTheRelease() throws {
        let result = try run("--version")
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.out, "tidegatectl \(Release.version)\n")
    }

    func testAnUnknownCommandIsAnError() throws {
        let result = try run("bogus")
        XCTAssertEqual(result.status, 2)
        XCTAssertTrue(result.err.contains("unknown command bogus"), result.err)
    }

    func testAtIsRefusedWhereItWouldBeAnUnlock() throws {
        let result = try run("apply", "--at", "2026-01-05T10:00:00Z",
                             "--policy", Self.example, "--client", "laptop")
        XCTAssertEqual(result.status, 2)
        XCTAssertTrue(result.err.contains("--at does nothing for `apply`"), result.err)
    }

    func testACommittedChangeWithAnotherPolicyIsRefused() throws {
        try copyExample()
        let result = try run("unlock", "request", "--commit", "--policy", path("policy.json"))
        XCTAssertEqual(result.status, 2)
        XCTAssertTrue(result.err.contains("only the installed policy"), result.err)
    }

    func testACommittedChangeWithAnotherLedgerIsRefused() throws {
        let result = try run("unlock", "request", "--commit",
                             "--policy", "/etc/tidegate/policy.json", "--ledger", path("x.jsonl"))
        XCTAssertEqual(result.status, 2)
        XCTAssertTrue(result.err.contains("installed ledger"), result.err)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path("x.jsonl")))
    }

    func testTheDaemonMustSayWhetherItEnforces() throws {
        // A launchd job that silently ran as a dry run would look installed
        // and block nothing.
        for command in ["run", "watchdog"] {
            let result = try run(command, "--policy", Self.example, "--client", "laptop")
            XCTAssertEqual(result.status, 2, command)
            XCTAssertTrue(result.err.contains("exactly one of --commit or --dry-run"), result.err)
        }
    }

    func testUnlockRefusesAnUnknownActionAndAMisplacedScope() throws {
        try copyExample()
        let bogus = try run(["unlock", "bogus"] + testSetup)
        XCTAssertEqual(bogus.status, 2)
        XCTAssertTrue(bogus.err.contains("unknown unlock action 'bogus'"), bogus.err)
        // Confirm takes the request's scope; a --clients here would be ignored.
        let scoped = try run(["unlock", "confirm", "--commit", "--clients", "phone"] + testSetup)
        XCTAssertEqual(scoped.status, 2)
        XCTAssertTrue(scoped.err.contains("the scope comes from the request"), scoped.err)
    }

    // MARK: - Read-only commands

    func testValidateAcceptsTheExampleAndRefusesABrokenPolicy() throws {
        let good = try run("validate", "--policy", Self.example)
        XCTAssertEqual(good.status, 0, good.err)
        XCTAssertTrue(good.out.hasPrefix("policy OK"), good.out)
        try #"{"version": 1}"#.write(toFile: path("bad.json"), atomically: true, encoding: .utf8)
        let bad = try run("validate", "--policy", path("bad.json"))
        XCTAssertEqual(bad.status, 2)
        XCTAssertTrue(bad.err.contains("clients: required"), bad.err)
    }

    func testCompareTellsATighteningFromALoosening() throws {
        let same = try run("compare", Self.example, "--policy", Self.example)
        XCTAssertEqual(same.status, 0, same.out + same.err)
        var looser = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: Fixtures.examplePolicy)) as? [String: Any])
        looser["windows"] = []
        try JSONSerialization.data(withJSONObject: looser).write(to: URL(fileURLWithPath: path("looser.json")))
        let loosened = try run("compare", path("looser.json"), "--policy", Self.example)
        XCTAssertEqual(loosened.status, 1, loosened.out + loosened.err)
        XCTAssertTrue(loosened.out.contains("looser"), loosened.out)
    }

    func testApplyWithoutCommitLoadsNothing() throws {
        let result = try run("apply", "--policy", Self.example, "--client", "laptop")
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertTrue(result.out.contains("dry run — nothing loaded"), result.out)
    }

    func testBlockingWithoutRootSaysItCannotTell() throws {
        try XCTSkipIf(getuid() == 0, "as root it reads pf for real")
        let result = try run("blocking")
        XCTAssertEqual(result.status, 2)
        XCTAssertTrue(result.out.hasPrefix("unknown"), result.out)
    }

    // MARK: - The unlock flow, in a test setup

    func testAnUnlockWaitsAndIsRecorded() throws {
        try writeExample(blockingAllDay: true)
        let request = try run(["unlock", "request", "--commit"] + testSetup)
        XCTAssertEqual(request.status, 0, request.err)
        XCTAssertTrue(request.out.hasPrefix("lock: waiting"), request.out)

        let early = try run(["unlock", "confirm", "--commit"] + testSetup)
        XCTAssertNotEqual(early.status, 0)
        XCTAssertTrue(early.err.contains("still waiting"), early.err)

        let emergency = try run(["unlock", "emergency"] + testSetup)
        XCTAssertTrue(emergency.out.hasPrefix("DRY RUN"), "no --commit, so nothing spent: \(emergency.out)")

        let ledger = try String(contentsOfFile: path("audit.jsonl"), encoding: .utf8)
        XCTAssertEqual(ledger.split(separator: "\n").count, 1, "only the request is recorded: \(ledger)")
        XCTAssertTrue(ledger.contains("unlock_requested"), ledger)
    }

    func testAnUnlockIsRefusedWhenNothingIsBlocked() throws {
        // E7: a wait served before the block starts would buy a free unlock.
        try writeExample(blockingAllDay: false)
        let request = try run(["unlock", "request", "--commit"] + testSetup)
        XCTAssertNotEqual(request.status, 0)
        XCTAssertTrue(request.err.contains("nothing this unlock would lift is blocked"), request.err)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path("audit.jsonl")), "nothing recorded")
    }
}
