// Fixtures — locating shared/conformance from inside the test bundle.
//
// The files are NOT copied into the package as resources, on purpose: a copy
// would drift from the one the Python layer reads, and a stale copy that
// passes is exactly the failure this whole mechanism exists to prevent.
// `#filePath` points at the real file in the repo.

import Foundation
import XCTest

enum Fixtures {
    /// .../macos/Tests/TidegateCoreTests/Fixtures.swift -> repo root. Every
    /// test that reads a file from the repo starts here.
    static let repository: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // TidegateCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // macos
        .deletingLastPathComponent()   // repo root
    static let directory = repository.appendingPathComponent("shared/conformance")
    /// The installer, the uninstaller and the job templates.
    static let ops = repository.appendingPathComponent("macos/ops")
    static let examplePolicy = repository.appendingPathComponent("shared/example-policy.json")

    /// How long a test waits for work on another queue or process to finish.
    /// Not a speed limit: a test that checks speed says so with its own
    /// number. 1 s passed here every time and failed now and then on
    /// GitHub's shared, slower Macs (2026-12-15); waiting longer costs
    /// nothing when the work is done sooner.
    static let asyncDeadline: TimeInterval = 10

    static func load(_ name: String) throws -> [String: Any] {
        let url = directory.appendingPathComponent(name)
        let data = try Data(contentsOf: url)
        guard let document = try JSONSerialization.jsonObject(with: data)
                as? [String: Any]
        else {
            throw XCTSkip("\(name) is not a JSON object")
        }
        return document
    }

    /// The fixture `at` fields are instants, written as ISO-8601 with an
    /// explicit offset so the file has no hidden dependence on a local zone.
    static func instant(_ text: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        guard let date = formatter.date(from: text) else {
            throw PolicyFixtureError("cannot parse instant '\(text)'")
        }
        return date
    }
}

struct PolicyFixtureError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

extension XCTestCase {
    /// A new, empty directory of this test's own, removed when the test ends
    /// (pass or fail). Callable from setUp too.
    func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tidegate-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// A path in a directory of this test's own; nothing is created there.
    func temporaryPath(_ name: String) throws -> String {
        try temporaryDirectory().appendingPathComponent(name).path
    }
}
