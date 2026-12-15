// BlockedAttempts — reads what pf logs: the packets the gate drops (so a
// known app's connection can be let through before its retry, docs/08
// level 3) and the connections it lets through (for the daily traffic
// report, TrafficRecord.swift).
//
// pf copies every packet a `log` rule matches to a pflog interface, a
// virtual network interface that carries only logged packets. For a rule
// that keeps state, only the packet that creates the state is logged, so
// one connection is one record. Reading it takes BPF (Berkeley Packet
// Filter, the kernel's raw packet interface, /dev/bpf*), as tcpdump does.
// Root only.
//
// GOTCHA: the pflog header (struct pfloghdr) is not in the macOS SDK. Its
// layout is from xnu's bsd/net/if_pflog.h (docs/01 §19). Its first byte,
// 61, doubles as a layout signature: a record without it is ignored.
// WATCH OUT: none of the live path has run; it needs root (docs/09, L3-b).

import Darwin
import Foundation

/// One outgoing packet the gate dropped.
public struct BlockedAttempt: Hashable, Sendable {
    public let transport: SocketEntry.Transport
    /// This Mac's address it was sent from: part of the one connection the
    /// gate may let through (PfRuleset.connectionRule).
    public let localAddress: String
    public let localPort: Int
    public let remoteAddress: String
    public let remotePort: Int
}

/// One packet pf logged, with what pf decided about it.
public struct PflogRecord: Equatable, Sendable {
    public enum Action: Sendable { case pass, drop }
    public enum Direction: Sendable { case inbound, outbound }

    public let action: Action
    public let direction: Direction
    /// The anchor whose rule logged it; "" for the main ruleset.
    public let ruleset: String
    public let transport: SocketEntry.Transport
    public let source: String
    public let sourcePort: Int
    public let destination: String
    public let destinationPort: Int
    /// A TCP SYN without ACK, or any UDP packet: the first of a new flow.
    public let opensConnection: Bool
    /// The name asked for, when this is a DNS query (UDP to port 53).
    public let dnsQuestion: String?

    /// The far end: the destination going out, the source coming in.
    public var remoteAddress: String { direction == .outbound ? destination : source }
    public var remotePort: Int { direction == .outbound ? destinationPort : sourcePort }
    public var localPort: Int { direction == .outbound ? sourcePort : destinationPort }
    public var localAddress: String { direction == .outbound ? source : destination }

    /// A new connection out that OUR gate dropped: the only records the away
    /// opener acts on. Another anchor's logged drops are not ours to undo.
    public var blockedAttempt: BlockedAttempt? {
        action == .drop ? newConnectionOut : nil
    }

    /// In the watch week: a new connection out that the gate passed and
    /// would have judged had it been closed, so it can be judged anyway.
    /// Name lookups and local destinations are left out: their own rules
    /// pass them whether the gate is open or not.
    /// GOTCHA: on an untrusted network the local network IS gated, so
    /// leaving it out means the watch under-reports there.
    public var watchedAttempt: BlockedAttempt? {
        guard action == .pass, remotePort != 53 else { return nil }
        switch Destination.of(destination) {
        // A VPN's shared range is gated like the internet (not in
        // PfRuleset.privateRanges), so it is watched like it.
        case .internet, .appleNetwork, .sharedAddressSpace: return newConnectionOut
        case .loopback, .linkLocal, .localNetwork: return nil
        }
    }

    /// A new connection out, logged by our own anchor (another anchor's
    /// logged rules are not this gate's to act on).
    private var newConnectionOut: BlockedAttempt? {
        guard direction == .outbound, opensConnection, ruleset == PfRuleset.anchor else { return nil }
        return BlockedAttempt(transport: transport, localAddress: source, localPort: sourcePort,
                              remoteAddress: destination, remotePort: destinationPort)
    }
}

public enum BlockedAttempts {
    /// The default pflog interface. Our rule says plain `log`, not
    /// `log (to pflog1)`: a rule naming an interface that does not exist yet
    /// might fail to load at boot, before the daemon creates it, and a failed
    /// load is an open firewall. Plain `log` with no pflog0 logs nowhere.
    /// Other software logging to pflog0 is read too, and told apart by the
    /// record's anchor name.
    public static let interface = "pflog0"

    // ioctl codes from <net/bpf.h>, computed with the C compiler on this
    // SDK (Swift cannot import the _IOW macros). 2026-12-14.
    static let setInterface: UInt = 0x8020_426c   // BIOCSETIF
    static let immediate: UInt = 0x8004_4270      // BIOCIMMEDIATE
    static let bufferLength: UInt = 0x4004_4266   // BIOCGBLEN
    static let setBufferLength: UInt = 0xc004_4266  // BIOCSBLEN
    static let statistics: UInt = 0x4008_426f     // BIOCGSTATS: bpf_stat { recv, drop }
    /// Asked of the kernel before attaching: the default 4 KB holds a
    /// handful of packets, and every gate rule logs, so a burst of page
    /// loads overflowed it and the kernel dropped records (review,
    /// 2026-12-15). 512 KB is this kernel's maximum (debug.bpf_maxbufsize).
    static let wantedBufferBytes: UInt32 = 512 * 1024

    // MARK: parsing (pure, tested)

    /// Split a read() of BPF into its records. Each is a bpf_hdr (caplen at
    /// byte 8, header length at byte 16) then the captured bytes, padded to
    /// 4 bytes (BPF_ALIGNMENT).
    public static func records(in buffer: [UInt8]) -> [[UInt8]] {
        var records: [[UInt8]] = []
        var offset = 0
        while offset + 20 <= buffer.count {
            let captured = Int(uint32(buffer, offset + 8))
            let headerLength = Int(uint16(buffer, offset + 16))
            let start = offset + headerLength
            guard captured > 0, headerLength >= 18, start + captured <= buffer.count else { break }
            records.append(Array(buffer[start..<start + captured]))
            offset += align(headerLength + captured)
        }
        return records
    }

    /// pfloghdr facts, from xnu's if_pflog.h: its length without padding
    /// (also our layout check), and where `action`, `ruleset` and `dir` sit.
    static let pflogHeaderLength = 61
    static let actionOffset = 2, rulesetOffset = 20, rulesetLength = 16, directionOffset = 60
    /// pf's own numbers: PF_PASS/PF_DROP and PF_IN/PF_OUT (pfvar.h).
    static let actions: [UInt8: PflogRecord.Action] = [0: .pass, 1: .drop]
    static let directions: [UInt8: PflogRecord.Direction] = [1: .inbound, 2: .outbound]

    /// One pflog record (pflog header, then the IP packet). nil for a layout
    /// we do not recognise, or anything but TCP or UDP over IPv4 or IPv6.
    public static func record(fromPflog bytes: [UInt8]) -> PflogRecord? {
        guard bytes.count > 64, Int(bytes[0]) == pflogHeaderLength,
              let action = actions[bytes[actionOffset]],
              let direction = directions[bytes[directionOffset]] else { return nil }
        let name = bytes[rulesetOffset..<rulesetOffset + rulesetLength].prefix { $0 != 0 }
        guard let packet = packet(fromIP: Array(bytes[align(pflogHeaderLength)...])) else { return nil }
        return PflogRecord(
            action: action, direction: direction, ruleset: String(decoding: name, as: UTF8.self),
            transport: packet.transport, source: packet.source, sourcePort: packet.sourcePort,
            destination: packet.destination, destinationPort: packet.destinationPort,
            opensConnection: packet.opens, dnsQuestion: packet.dnsQuestion
        )
    }

    struct Packet {
        let transport: SocketEntry.Transport
        let source: String, sourcePort: Int
        let destination: String, destinationPort: Int
        let opens: Bool
        let dnsQuestion: String?
    }

    static func packet(fromIP packet: [UInt8]) -> Packet? {
        guard let first = packet.first else { return nil }
        let version = first >> 4
        let proto: UInt8
        let transportStart: Int
        let source: String, destination: String
        if version == 4 {
            let headerLength = Int(first & 0x0f) * 4
            guard headerLength >= 20, packet.count >= headerLength + 4 else { return nil }
            // Only a datagram's first fragment has its ports; later ones
            // would read as garbage ports (false "port scans").
            let fragmentOffset = (Int(packet[6]) & 0x1f) << 8 | Int(packet[7])
            guard fragmentOffset == 0 else { return nil }
            proto = packet[9]
            transportStart = headerLength
            source = format(Array(packet[12..<16]), family: AF_INET)
            destination = format(Array(packet[16..<20]), family: AF_INET)
        } else if version == 6 {
            guard packet.count >= 44 else { return nil }
            // Next header straight after the fixed header; extension headers
            // on a connection's first packet are rare and are skipped.
            proto = packet[6]
            transportStart = 40
            source = format(Array(packet[8..<24]), family: AF_INET6)
            destination = format(Array(packet[24..<40]), family: AF_INET6)
        } else {
            return nil
        }
        let sourcePort = Int(uint16BE(packet, transportStart))
        let destinationPort = Int(uint16BE(packet, transportStart + 2))
        switch proto {
        case UInt8(IPPROTO_TCP):
            guard packet.count >= transportStart + 14 else { return nil }
            let flags = packet[transportStart + 13]
            let syn: UInt8 = 0x02, ack: UInt8 = 0x10
            // A SYN without ACK opens a connection; anything else belongs to
            // one already decided.
            let opens = flags & syn != 0 && flags & ack == 0
            return Packet(transport: .tcp, source: source, sourcePort: sourcePort,
                          destination: destination, destinationPort: destinationPort,
                          opens: opens, dnsQuestion: nil)
        case UInt8(IPPROTO_UDP):
            let payload = Array(packet.dropFirst(transportStart + 8))
            let question = destinationPort == 53 ? dnsQuestion(payload) : nil
            return Packet(transport: .udp, source: source, sourcePort: sourcePort,
                          destination: destination, destinationPort: destinationPort,
                          opens: true, dnsQuestion: question)
        default:
            return nil
        }
    }

    /// The first question of a DNS query, as a lowercase name: 12 bytes of
    /// header, then length-prefixed labels ending in a zero byte (RFC 1035
    /// §4.1). Anything odd (compression, non-printable bytes, over-long)
    /// gives nil rather than a name we would have to guess at.
    static func dnsQuestion(_ payload: [UInt8]) -> String? {
        guard payload.count > 12, uint16BE(payload, 4) >= 1 else { return nil }
        var labels: [String] = []
        var offset = 12
        var length = 0
        while offset < payload.count {
            let size = Int(payload[offset])
            if size == 0 { return labels.isEmpty ? "." : labels.joined(separator: ".").lowercased() }
            guard size <= 63, offset + 1 + size <= payload.count else { return nil }
            let label = payload[(offset + 1)...(offset + size)]
            guard label.allSatisfy({ $0 > 0x20 && $0 < 0x7f && $0 != UInt8(ascii: ".") }) else { return nil }
            length += size + 1
            guard length <= 255 else { return nil }
            labels.append(String(decoding: label, as: UTF8.self))
            offset += size + 1
        }
        return nil
    }

    // MARK: live (root)

    /// Create our pflog interface. Idempotent: "already exists" is fine.
    public static func createInterface() {
        _ = try? Subprocess.run("/sbin/ifconfig", [interface, "create"])
    }

    /// Read logged packets until the process ends, on the calling thread.
    /// Throws if BPF cannot be opened or attached; the gate then falls back
    /// to its timer-only behaviour and the daemon logs why.
    /// `dropped`: how many packets the kernel discarded since the last call
    /// (its buffer was full), so the report can say it is incomplete.
    public static func listen(_ handle: (PflogRecord) -> Void, dropped: (Int) -> Void) throws -> Never {
        let fd = try openBPF()
        defer { close(fd) }
        var size: UInt32 = 0
        guard ioctl(fd, bufferLength, &size) == 0, size > 0 else {
            throw PfctlError("BPF would not say its buffer size: \(String(cString: strerror(errno)))")
        }
        var buffer = [UInt8](repeating: 0, count: Int(size))
        var droppedSoFar: UInt32 = 0
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw PfctlError("reading \(interface) failed: \(String(cString: strerror(errno)))")
            }
            for bytes in records(in: Array(buffer.prefix(count))) {
                if let record = record(fromPflog: bytes) { handle(record) }
            }
            var stats = (received: UInt32(0), dropped: UInt32(0))
            if ioctl(fd, statistics, &stats) == 0, stats.dropped > droppedSoFar {
                dropped(Int(stats.dropped - droppedSoFar))
                droppedSoFar = stats.dropped
            }
        }
    }

    private static func openBPF() throws -> Int32 {
        // The first free /dev/bpfN; busy ones say EBUSY.
        for number in 0..<256 {
            let fd = open("/dev/bpf\(number)", O_RDONLY)
            if fd < 0 { if errno == EBUSY { continue } else { break } }
            var request = ifreq()
            withUnsafeMutableBytes(of: &request.ifr_name) { name in
                for (index, byte) in interface.utf8.prefix(name.count - 1).enumerated() { name[index] = byte }
            }
            var on: UInt32 = 1
            // Before attaching: the kernel fixes the size at BIOCSETIF. A
            // refusal leaves the default, which still works, only smaller.
            var length = wantedBufferBytes
            _ = ioctl(fd, setBufferLength, &length)
            guard ioctl(fd, setInterface, &request) == 0, ioctl(fd, immediate, &on) == 0 else {
                let reason = String(cString: strerror(errno))
                close(fd)
                throw PfctlError("cannot read \(interface): \(reason) (is it created, and are we root?)")
            }
            return fd
        }
        throw PfctlError("no free /dev/bpf device")
    }

    // MARK: bytes

    private static func align(_ value: Int) -> Int { (value + 3) & ~3 }

    private static func uint32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        // bpf_hdr is in host byte order (little-endian on Apple Silicon).
        UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
    }

    private static func uint16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8
    }

    private static func uint16BE(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        guard at + 1 < bytes.count else { return 0 }
        return UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1])
    }

    private static func format(_ address: [UInt8], family: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        var raw = address
        guard inet_ntop(family, &raw, &buffer, socklen_t(buffer.count)) != nil else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
