// The shared ledger fixtures (shared/conformance/ledger-cases.json). The box
// runs the same file in test_ledger_conformance.py: the ledger floors the
// lifetime emergency count, so the two layers must read it identically.
import Foundation
import XCTest
@testable import TidegateCore

final class LedgerConformanceTests: XCTestCase {
    func testEveryCase() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("shared/conformance/ledger-cases.json")
        let spec = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: fixtures)) as? [String: Any])
        let kind = try XCTUnwrap(spec["kind"] as? String)
        var failures: [String] = []
        for case let item as [String: Any] in try XCTUnwrap(spec["cases"] as? [Any]) {
            let name = item["name"] as? String ?? "?"
            let bytes = try XCTUnwrap(Data(base64Encoded: item["bytes_base64"] as? String ?? ""))
            let expected = try XCTUnwrap(item["expect_count"] as? Int)
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("ledger-\(UUID().uuidString).jsonl").path
            FileManager.default.createFile(atPath: path, contents: bytes)
            defer { try? FileManager.default.removeItem(atPath: path) }
            let got = Ledger(path: path).count(of: kind)
            if got != expected { failures.append("\(name): expected \(expected), got \(got)") }
        }
        XCTAssertEqual(failures, [])
    }
}
