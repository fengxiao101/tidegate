import Darwin
import XCTest
@testable import TidegateCore

/// Hand-built BPF reads of pflog, laid out as <net/bpf.h> on this SDK says
/// (bpf_hdr: caplen at byte 8, header length at 16) and as xnu's
/// if_pflog.h lays out pfloghdr (action at 2, anchor name at 20, dir at 60).
final class BlockedAttemptsTests: XCTestCase {
    private func bpfRecord(_ payload: [UInt8], headerLength: Int = 20) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: headerLength)
        let length = UInt32(payload.count)
        for i in 0..<4 { header[8 + i] = UInt8((length >> (8 * UInt32(i))) & 0xff) }   // caplen
        for i in 0..<4 { header[12 + i] = UInt8((length >> (8 * UInt32(i))) & 0xff) }  // datalen
        header[16] = UInt8(headerLength & 0xff)
        header[17] = UInt8(headerLength >> 8)
        var record = header + payload
        while record.count % 4 != 0 { record.append(0) }   // BPF_WORDALIGN
        return record
    }

    private func pflog(_ packet: [UInt8], family: Int32, action: UInt8 = 1, direction: UInt8 = 2,
                       anchor: String = "tidegate", length: UInt8 = 61) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 64)
        header[0] = length      // its own length, padded to 64 when skipped
        header[1] = UInt8(family)
        header[2] = action      // PF_PASS 0, PF_DROP 1
        for (index, byte) in anchor.utf8.enumerated() { header[20 + index] = byte }
        header[60] = direction  // PF_IN 1, PF_OUT 2
        return header + packet
    }

    private func record(_ bytes: [UInt8]) -> PflogRecord? {
        BlockedAttempts.records(in: bpfRecord(bytes)).first.flatMap(BlockedAttempts.record(fromPflog:))
    }

    /// A DNS query for `name` from this Mac to a resolver, over IPv4.
    private func dnsQuery(_ name: String) -> [UInt8] {
        var question: [UInt8] = []
        for label in name.split(separator: ".") { question += [UInt8(label.utf8.count)] + Array(label.utf8) }
        question += [0, 0, 1, 0, 1]   // end of name, type A, class IN
        let dns: [UInt8] = [0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0] + question
        let udp: [UInt8] = [0xe1, 0x10, 0, 53, 0, UInt8(8 + dns.count), 0, 0] + dns
        let ip: [UInt8] = [0x45, 0, 0, UInt8(20 + udp.count), 0, 0, 0, 0, 64, 17, 0, 0,
                           192, 168, 1, 126, 192, 168, 1, 1]
        return ip + udp
    }

    private func ipv4TCP(flags: UInt8) -> [UInt8] {
        var ip: [UInt8] = [0x45, 0, 0, 40, 0, 0, 0, 0, 64, 6, 0, 0,
                           192, 168, 1, 126,      // source: this Mac
                           93, 184, 216, 34]      // destination
        var tcp = [UInt8](repeating: 0, count: 20)
        tcp[0] = 0xd4; tcp[1] = 0xba           // source port 54458
        tcp[2] = 0x01; tcp[3] = 0xbb           // destination port 443
        tcp[13] = flags
        ip += tcp
        return ip
    }

    private func ipv6UDP() -> [UInt8] {
        var ip = [UInt8](repeating: 0, count: 40)
        ip[0] = 0x60; ip[6] = 17                // version 6, next header UDP
        ip[24] = 0x20; ip[25] = 0x01; ip[26] = 0x0d; ip[27] = 0xb8; ip[39] = 0x01  // 2001:db8::1
        let udp: [UInt8] = [0xc0, 0x00, 0x01, 0xbb, 0, 8, 0, 0]  // 49152 -> 443
        return ip + udp
    }

    func testARecordedConnectionOpenerIsRead() {
        let buffer = bpfRecord(pflog(ipv4TCP(flags: 0x02), family: AF_INET))
        let attempts = BlockedAttempts.records(in: buffer).compactMap { BlockedAttempts.record(fromPflog: $0)?.blockedAttempt }
        XCTAssertEqual(attempts, [BlockedAttempt(transport: .tcp, localAddress: "192.168.1.126", localPort: 54458,
                                                 remoteAddress: "93.184.216.34", remotePort: 443)])
    }

    func testSeveralRecordsInOneReadIncludingIPv6UDP() {
        let buffer = bpfRecord(pflog(ipv4TCP(flags: 0x02), family: AF_INET))
            + bpfRecord(pflog(ipv6UDP(), family: AF_INET6), headerLength: 18)
        let attempts = BlockedAttempts.records(in: buffer).compactMap { BlockedAttempts.record(fromPflog: $0)?.blockedAttempt }
        XCTAssertEqual(attempts.count, 2, "the second record starts after BPF's padding")
        XCTAssertEqual(attempts.last, BlockedAttempt(transport: .udp, localAddress: "::", localPort: 49152,
                                                     remoteAddress: "2001:db8::1", remotePort: 443))
    }

    func testOnlyOpeningPacketsCount() {
        for flags: UInt8 in [0x12, 0x10, 0x04, 0x11] {   // SYN-ACK, ACK, RST, FIN-ACK
            let buffer = bpfRecord(pflog(ipv4TCP(flags: flags), family: AF_INET))
            XCTAssertTrue(BlockedAttempts.records(in: buffer).compactMap { BlockedAttempts.record(fromPflog: $0)?.blockedAttempt }.isEmpty,
                          "flags \(flags) belong to a connection already decided")
        }
    }

    func testTruncatedOrForeignDataIsIgnoredNotACrash() {
        XCTAssertTrue(BlockedAttempts.records(in: [1, 2, 3]).isEmpty)
        XCTAssertNil(BlockedAttempts.record(fromPflog: [61]))
        XCTAssertNil(BlockedAttempts.packet(fromIP: [0x45, 0, 0]))
        let icmp: [UInt8] = [0x45, 0, 0, 28, 0, 0, 0, 0, 64, 1, 0, 0, 10, 0, 0, 1, 8, 8, 8, 8, 8, 0, 0, 0, 0, 0, 0, 0]
        XCTAssertNil(BlockedAttempts.packet(fromIP: icmp))
    }

    // MARK: what pf decided

    func testAPassedConnectionIsRecordedButIsNotABlockedAttempt() throws {
        let passed = try XCTUnwrap(record(pflog(ipv4TCP(flags: 0x02), family: AF_INET, action: 0)))
        XCTAssertEqual(passed.action, .pass)
        XCTAssertEqual(passed.direction, .outbound)
        XCTAssertEqual(passed.remoteAddress, "93.184.216.34")
        XCTAssertEqual(passed.localPort, 54458)
        XCTAssertNil(passed.blockedAttempt, "the away opener must not act on what already got through")
    }

    func testAnIncomingDropNamesTheOutsideAsTheRemoteEnd() throws {
        let inbound = try XCTUnwrap(record(pflog(ipv4TCP(flags: 0x02), family: AF_INET, direction: 1)))
        XCTAssertEqual(inbound.direction, .inbound)
        XCTAssertEqual(inbound.remoteAddress, "192.168.1.126", "the packet's source is the far end")
        XCTAssertEqual(inbound.remotePort, 54458)
        XCTAssertEqual(inbound.localPort, 443)
        XCTAssertNil(inbound.blockedAttempt)
    }

    func testAnotherAnchorsDropsAreNotOursToUndo() {
        XCTAssertNil(record(pflog(ipv4TCP(flags: 0x02), family: AF_INET, anchor: "com.apple"))?.blockedAttempt)
        XCTAssertNotNil(record(pflog(ipv4TCP(flags: 0x02), family: AF_INET))?.blockedAttempt)
    }

    func testAnUnknownHeaderLayoutIsIgnored() {
        // Without the signature we cannot tell a pass from a drop.
        XCTAssertNil(record(pflog(ipv4TCP(flags: 0x02), family: AF_INET, length: 60)))
        XCTAssertNil(record(pflog(ipv4TCP(flags: 0x02), family: AF_INET, action: 7)))
        XCTAssertNil(record(pflog(ipv4TCP(flags: 0x02), family: AF_INET, direction: 0)))
    }

    func testADnsQueryCarriesTheNameAskedFor() throws {
        let query = try XCTUnwrap(record(pflog(dnsQuery("News.BBC.co.uk"), family: AF_INET, action: 0)))
        XCTAssertEqual(query.dnsQuestion, "news.bbc.co.uk")
        XCTAssertEqual(query.remotePort, 53)
    }

    func testOnlyTheFirstFragmentOfADatagramIsRead() {
        var later = dnsQuery("example.com")
        later[6] = 0x00; later[7] = 0xb9   // fragment offset 185 (×8 bytes)
        XCTAssertNil(BlockedAttempts.packet(fromIP: later), "its 'ports' would be payload bytes")
        var first = dnsQuery("example.com")
        first[6] = 0x20                     // more fragments follow, offset 0
        XCTAssertEqual(BlockedAttempts.packet(fromIP: first)?.destinationPort, 53)
    }

    func testOddDnsPayloadsGiveNoName() {
        XCTAssertNil(BlockedAttempts.dnsQuestion([]))
        XCTAssertNil(BlockedAttempts.dnsQuestion([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0x61]),
                     "a label running past the packet")
        let compressed: [UInt8] = [0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xc0, 0x0c]
        XCTAssertNil(BlockedAttempts.dnsQuestion(compressed), "compression in a question is not a name")
        let control: [UInt8] = [0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 2, 0x61, 0x0a, 0]
        XCTAssertNil(BlockedAttempts.dnsQuestion(control), "a newline in a name would forge report lines")
        XCTAssertNil(BlockedAttempts.dnsQuestion([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0x61, 0]),
                     "no question")
    }
}
