// Probe tests against a socket we open ourselves.
//
// Deliberately not against the real internet: a test that fails when the
// café Wi-Fi drops teaches nothing, and one that passes because a captive
// portal answered teaches worse.

import Darwin
import XCTest
@testable import TidegateCore

/// A listener on an ephemeral port, so "reachable" has a known answer.
private final class LocalListener {
    let port: UInt16
    private let descriptor: Int32

    init() throws {
        // Locals throughout: Swift won't let a closure touch `self` until
        // every stored property is set, and bind/getsockname need closures.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("could not create a socket") }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes,
                   socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0            // let the kernel choose a free port
        address.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            Darwin.close(fd)
            throw XCTSkip("could not open a local listener")
        }

        var assigned = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &assigned) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &size)
            }
        }
        guard named == 0 else {
            Darwin.close(fd)
            throw XCTSkip("could not read the assigned port")
        }

        descriptor = fd
        port = UInt16(bigEndian: assigned.sin_port)
    }

    func close() { Darwin.close(descriptor) }
}

final class ConnectivityProbeTests: XCTestCase {
    func testReachesAListeningPort() throws {
        let listener = try LocalListener()
        defer { listener.close() }
        XCTAssertTrue(
            ConnectivityProbe.canReach(
                ProbeTarget(host: "127.0.0.1", port: listener.port), timeout: 2
            )
        )
    }

    func testDoesNotReachAClosedPort() throws {
        // Open then close, so the port is one nothing is listening on.
        let listener = try LocalListener()
        let port = listener.port
        listener.close()
        XCTAssertFalse(
            ConnectivityProbe.canReach(ProbeTarget(host: "127.0.0.1", port: port), timeout: 2)
        )
    }

    func testAnUnresolvableHostIsUnreachableRatherThanAnError() throws {
        XCTAssertFalse(
            ConnectivityProbe.canReach(
                ProbeTarget(host: "no-such-host.invalid", port: 443), timeout: 2
            )
        )
    }

    func testTimesOutRatherThanHanging() throws {
        // 192.0.2.0/24 is TEST-NET-1 (RFC 5737): reserved, routed nowhere, so
        // packets are dropped rather than refused. A blocking connect here
        // would sit for over a minute.
        let started = Date()
        let reachable = ConnectivityProbe.canReach(
            ProbeTarget(host: "192.0.2.1", port: 443), timeout: 1
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertFalse(reachable)
        XCTAssertLessThan(elapsed, 5, "the probe did not honour its timeout")
    }

    func testSurveyReportsEachTargetSeparately() throws {
        let listener = try LocalListener()
        defer { listener.close() }
        let results = ConnectivityProbe.survey(
            [
                ProbeTarget(host: "127.0.0.1", port: listener.port, label: "open"),
                ProbeTarget(host: "192.0.2.1", port: 443, label: "blackhole"),
            ],
            timeout: 1
        )
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results[0].reachable)
        XCTAssertFalse(results[1].reachable)
    }
}
