import Darwin
import XCTest
@testable import TidegateCore

/// Real sockets, real kernel tables: a connection to an address nothing
/// answers waits in SYN_SENT, exactly like one pf dropped.
final class SocketScannerTests: XCTestCase {
    private var descriptors: [Int32] = []

    override func tearDown() {
        descriptors.forEach { close($0) }
        descriptors = []
    }

    /// Starts a TCP connection that cannot complete (10.255.255.1 is a
    /// reserved private address nothing here answers) and returns its port.
    private func pendingConnection() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        descriptors.append(fd)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(80).bigEndian
        inet_pton(AF_INET, "10.255.255.1", &address.sin_addr)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertTrue(result == 0 || errno == EINPROGRESS)
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return Int(UInt16(bigEndian: local.sin_port))
    }

    func testAPendingConnectionIsFoundWithItsOwner() throws {
        let port = try pendingConnection()
        let mine = SocketScanner.sockets(of: getpid())
        let found = try XCTUnwrap(mine.first { $0.localPort == port }, "own socket not listed")
        XCTAssertEqual(found.transport, .tcp)
        XCTAssertTrue(found.connecting, "a dropped connection waits in SYN_SENT")
        XCTAssertEqual(found.remoteAddress, "10.255.255.1")
        XCTAssertEqual(found.remotePort, 80)

        XCTAssertEqual(
            SocketScanner.owner(transport: .tcp, localPort: port, remoteAddress: "10.255.255.1", remotePort: 80),
            getpid(),
            "the whole-machine scan must find the owner, not just our own list"
        )
    }

    /// G15: malware hands a connection to a trusted program but keeps a
    /// copy. Any copy (a dup here; a copy in transit over a Unix socket sets
    /// the same kernel flag, measured in docs/01 §23) makes it nobody's.
    func testASharedConnectionHasNoOwner() throws {
        let port = try pendingConnection()
        let original = try XCTUnwrap(SocketScanner.sockets(of: getpid()).first { $0.localPort == port })
        XCTAssertFalse(original.shared, "a connection only we hold is not shared")

        let copy = dup(try XCTUnwrap(descriptors.last))
        XCTAssertGreaterThanOrEqual(copy, 0)
        descriptors.append(copy)
        let mine = SocketScanner.sockets(of: getpid()).filter { $0.localPort == port }
        XCTAssertTrue(mine.allSatisfy(\.shared), "the kernel marks every holder of a shared socket")
        XCTAssertNil(SocketScanner.owner(transport: .tcp, localPort: port, remoteAddress: "10.255.255.1",
                                         remotePort: 80, in: mine),
                     "someone else holds a copy, so letting it through would let them through")
    }

    func testAWrongRemoteAddressIsNotAMatch() throws {
        let port = try pendingConnection()
        XCTAssertNil(SocketScanner.owner(transport: .tcp, localPort: port, remoteAddress: "192.0.2.9",
                                         remotePort: 80, in: SocketScanner.sockets(of: getpid())))
        XCTAssertNil(SocketScanner.owner(transport: .tcp, localPort: port, remoteAddress: "10.255.255.1",
                                         remotePort: 443, in: SocketScanner.sockets(of: getpid())),
                     "the remote port must match too")
    }

    /// A UDP socket bound to `port`, never connected: it has no peer.
    private func unconnectedUDP() throws -> Int {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        descriptors.append(fd)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = INADDR_ANY
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return Int(UInt16(bigEndian: local.sin_port))
    }

    func testAnUnconnectedSocketIsNobodysConnection() throws {
        // A trusted app's socket bound "to anywhere" must not vouch for a
        // packet some other program sent from the same port (review, 2026-12-15).
        let port = try unconnectedUDP()
        let mine = SocketScanner.sockets(of: getpid())
        XCTAssertTrue(mine.contains { $0.localPort == port && $0.remoteAddress == nil })
        XCTAssertNil(SocketScanner.owner(transport: .udp, localPort: port, remoteAddress: "198.51.100.7",
                                         remotePort: 443, in: mine))
    }

    func testAPortTwoProcessesShareIsNobodys() {
        let shared = [41, 42].map {
            SocketEntry(pid: $0, transport: .udp, localPort: 5353, remoteAddress: "198.51.100.7",
                        remotePort: 443, connecting: false)
        }
        XCTAssertNil(SocketScanner.owner(transport: .udp, localPort: 5353, remoteAddress: "198.51.100.7",
                                         remotePort: 443, in: shared))
        XCTAssertEqual(SocketScanner.owner(transport: .udp, localPort: 5353, remoteAddress: "198.51.100.7",
                                           remotePort: 443, in: Array(shared.prefix(1))), 41)
    }

    func testAncestryReachesThisProcessesParent() {
        let chain = ProcessFacts.ancestry(of: getpid())
        XCTAssertEqual(chain.first, getpid())
        XCTAssertTrue(chain.contains(getppid()))
        XCTAssertFalse(chain.contains(1), "launchd is where the walk stops")
    }

    func testAScanOfTheWholeMachineIsCheap() {
        // Run on demand while away; must not cost a noticeable slice of CPU.
        let start = Date()
        _ = SocketScanner.all()
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
    }
}
