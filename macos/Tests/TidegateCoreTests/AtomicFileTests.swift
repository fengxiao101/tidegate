import Foundation
import XCTest
@testable import TidegateCore

final class AtomicFileTests: XCTestCase {
    func testAStaleTemporaryFromACrashDoesNotBlockLaterWrites() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidegate-atomic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("status.json").path

        // What a crash between open and rename used to leave behind, under the
        // name this process would have chosen.
        let stale = directory.appendingPathComponent(".status.json.\(getpid()).tmp").path
        XCTAssertTrue(FileManager.default.createFile(atPath: stale, contents: Data()))

        XCTAssertNoThrow(try AtomicFile.write("fresh\n", to: target))
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "fresh\n")
    }
}
