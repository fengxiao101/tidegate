import XCTest
@testable import TidegateCore

/// Same cases as the box's test_policy.py: the policy file is shared.
final class ClientFamilyCoverageTests: XCTestCase {
    private func client(_ selectors: [String: String]) throws -> Client {
        let document: [String: Any] = ["version": 1, "clients": ["x": selectors], "windows": []]
        return try XCTUnwrap(try Policy.parse(document).clients["x"])
    }

    func testAMacCoversBothFamilies() throws {
        XCTAssertNil(try client(["mac": "aa:bb:cc:dd:ee:ff"]).unmatchedFamily)
        XCTAssertNil(try client(["mac": "aa:bb:cc:dd:ee:ff", "ip": "192.168.1.2"]).unmatchedFamily)
    }

    func testIPv4OnlyLeavesIPv6Open() throws {
        XCTAssertEqual(try client(["ip": "192.168.1.2"]).unmatchedFamily, 6)
    }

    func testIPv6OnlyLeavesIPv4Open() throws {
        XCTAssertEqual(try client(["ip": "2001:db8::2"]).unmatchedFamily, 4)
    }
}
