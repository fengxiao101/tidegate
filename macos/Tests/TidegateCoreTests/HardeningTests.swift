// Tests for the two things that decide whether root-only enforcement is real:
// which files the daemon will obey, and whether a self-destruct is armed.
//
// The rule is tested twice over. Once as pure logic, because the cases that
// matter most (a root-owned world-writable file) need root to create; and once
// against real paths, because logic fed the wrong numbers is just as wrong —
// the sticky-bit case below is exactly that risk.

import XCTest
@testable import TidegateCore

final class FileTrustRuleTests: XCTestCase {
    private func verdict(owner: Int, mode: Int, directory: Bool = false) -> String? {
        FileTrust.verdict(
            path: "/example", owner: owner, ownerName: owner == 0 ? "root" : "grace",
            mode: mode, isDirectory: directory
        )?.detail
    }

    func testRootOwnedAndRootWritableOnlyIsFine() {
        XCTAssertNil(verdict(owner: 0, mode: 0o644))
        XCTAssertNil(verdict(owner: 0, mode: 0o755, directory: true))
        XCTAssertNil(verdict(owner: 0, mode: 0o600))
    }

    func testAnotherOwnerIsTheFirstThingWeSay() {
        // Ownership beats mode: an owner can change the mode whenever they
        // like, so a 0644 file owned by the user is not protected by its mode.
        XCTAssertEqual(verdict(owner: 501, mode: 0o644), "is owned by grace, not root")
    }

    func testGroupAndWorldWritableAreBothCaught() throws {
        XCTAssertEqual(
            verdict(owner: 0, mode: 0o664),
            "is mode 664, so its group can write it"
        )
        XCTAssertEqual(
            verdict(owner: 0, mode: 0o666),
            "is mode 666, so anyone can write it"
        )
    }

    func testStickyDirectoriesAreAllowedButOnlyDirectories() {
        // /tmp is 1777: others may add files, but cannot replace root's.
        XCTAssertNil(verdict(owner: 0, mode: 0o1777, directory: true))
        // The same bits on a file mean nothing protective, so they still count.
        XCTAssertNotNil(verdict(owner: 0, mode: 0o1777, directory: false))
        // And a non-sticky world-writable directory is the real hole.
        XCTAssertNotNil(verdict(owner: 0, mode: 0o777, directory: true))
    }
}

final class FileTrustPathTests: XCTestCase {
    func testAStockSystemBinaryIsTrusted() {
        // If this fails, the plumbing is wrong rather than the machine.
        XCTAssertEqual(FileTrust.problems(with: "/sbin/pfctl").map(\.description), [])
    }

    func testTmpIsNotFlaggedForItsStickyBit() {
        // The regression this guards: if attributesOfItem dropped the sticky
        // bit, /private/tmp (1777) would look like a hole and every real
        // finding would be buried in false alarms.
        XCTAssertEqual(FileTrust.problems(with: "/private/tmp").map(\.description), [])
    }

    func testAFileWeOwnIsNotTrusted() throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("trust.\(UUID().uuidString)")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let problems = FileTrust.problems(with: file.path)
        // NSTemporaryDirectory is the per-user /var/folders/... directory, so
        // its parents are ours too and are reported as well. That is the
        // point: the file is only as safe as the path to it.
        XCTAssertTrue(problems.contains { $0.path == file.path.standardizingSymlinks })
        XCTAssertTrue(problems.allSatisfy { $0.detail.contains("not root") }, "\(problems)")
    }

    func testTheDirectoriesAboveAreCheckedToo() throws {
        // Whoever can write the directory can replace the file inside it, so
        // checking only the file would miss the easier attack.
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("trustdir.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("policy.json")
        try "{}".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: directory) }

        let paths = FileTrust.problems(with: file.path).map(\.path)
        XCTAssertTrue(paths.contains(file.path))
        XCTAssertTrue(paths.contains(directory.path.standardizingSymlinks))
    }

    func testAMissingFileIsJudgedByTheDirectoryItWouldAppearIn() throws {
        // A file that isn't there yet can still be planted, so absence is
        // never itself the finding — the directory is.
        XCTAssertEqual(
            FileTrust.problems(with: "/etc/tidegate-does-not-exist").map(\.description), [],
            "nobody but root can plant a file under /etc"
        )
        let plantable = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("missing.\(UUID().uuidString)")
        let problems = FileTrust.problems(with: plantable.path)
        XCTAssertFalse(problems.isEmpty, "a missing file in a directory we own is a hole")
        XCTAssertFalse(
            problems.contains { $0.path == plantable.path.standardizingSymlinks },
            "the absent file itself should not be reported"
        )
    }
}

private extension String {
    /// /var -> /private/var, so a path built from NSTemporaryDirectory can be
    /// compared with one FileTrust has resolved.
    var standardizingSymlinks: String { (self as NSString).resolvingSymlinksInPath }
}

final class TrialExpiryTests: XCTestCase {
    private func write(_ contents: String) throws -> String {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("trial.\(UUID().uuidString)")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.path
    }

    func testNoFileMeansNothingIsArmed() {
        XCTAssertEqual(TrialExpiry.state(at: "/nonexistent/trial"), .none)
    }

    func testADeadlineIsRead() throws {
        let path = try write("1796637600\n")
        XCTAssertEqual(
            TrialExpiry.state(at: path),
            .armed(Date(timeIntervalSince1970: 1796637600))
        )
    }

    func testAnUnparseableFileIsNotTreatedAsDisarmed() throws {
        // Something wrote it. "I cannot read the deadline" must never collapse
        // into "there is no deadline" — that is the direction that lets a
        // self-destruct hide.
        let path = try write("tomorrow please")
        guard case .unreadable(let detail) = TrialExpiry.state(at: path) else {
            return XCTFail("expected .unreadable, got \(TrialExpiry.state(at: path))")
        }
        XCTAssertTrue(detail.contains("not a unix timestamp"))
    }
}

final class SelfTestLeakTests: XCTestCase {
    private let target = ProbeTarget(host: "192.0.2.1", port: 443, label: "blackhole")

    func testNothingReachableMeansNoLeak() {
        XCTAssertEqual(
            SelfTest.leaks(during: [(target, false)], other: .unreachable(exitCode: 7)),
            []
        )
    }

    func testOurOwnSocketGettingOutIsALeak() {
        XCTAssertEqual(
            SelfTest.leaks(during: [(target, true)], other: .unreachable(exitCode: 7)),
            ["blackhole"]
        )
    }

    func testAnotherProcessGettingOutIsALeakEvenWhenOursIsBlocked() {
        // The shape of the reported macOS 15 pf bug: our sockets stop, some
        // other process's do not. An in-process probe alone would have called
        // this proven.
        XCTAssertEqual(
            SelfTest.leaks(during: [(target, false)], other: .reachable),
            ["another process (curl)"]
        )
    }

    func testNotBeingAbleToAskIsNotCountedAsBlocked() {
        // ...but it is not counted as a leak either. It simply is not evidence,
        // which is why the verdict never rests on it alone.
        XCTAssertEqual(
            SelfTest.leaks(during: [(target, false)], other: .unavailable("no curl")),
            []
        )
    }
}

final class FileTrustRealPathTests: XCTestCase {
    func testTheRealDirectoriesAreCheckedNotTheLinksToThem() {
        // /etc and /var are symlinks into /private; the walk must check the
        // directories they point to.
        XCTAssertEqual(FileTrust.realPath("/etc/pf.conf"), "/private/etc/pf.conf")
        XCTAssertEqual(FileTrust.realPath("/var/db/tidegate/not-yet/x.json"), "/private/var/db/tidegate/not-yet/x.json")
    }
}
