// SubprocessTests — running a tool must give back every descriptor it took.
// The daemon runs several tools a tick for weeks; two leaked per run filled
// its table in about two hours and it failed closed (docs/09, E8).

import XCTest
@testable import TidegateCore

final class SubprocessTests: XCTestCase {
    /// Descriptors open in this process now. 4096 is past anything a test
    /// process holds; the count, not the numbers, is what matters.
    private func openDescriptors() -> Int {
        (0..<4096).filter { fcntl(Int32($0), F_GETFD) != -1 }.count
    }

    func testRunningAToolLeavesNoDescriptorOpen() throws {
        _ = try Subprocess.run("/bin/cat", [], input: "warm up")
        let before = openDescriptors()
        for _ in 0..<20 { _ = try Subprocess.run("/bin/cat", [], input: "x") }
        XCTAssertEqual(openDescriptors(), before, "each run must close its pipes")
    }

    func testOutputAndErrorsStillArrive() throws {
        let result = try Subprocess.run("/bin/sh", ["-c", "cat; echo oops >&2; exit 3"], input: "hello")
        XCTAssertEqual(result.stdout, "hello")
        XCTAssertEqual(result.stderr, "oops\n")
        XCTAssertEqual(result.status, 3)
    }
}
