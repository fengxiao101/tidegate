// Address — IP addresses as bytes and back again, for the policy, the gate,
// the socket scan and the report. One definition, so every part of the Mac
// layer reads and prints an address the same way.
//
// inet_pton and inet_ntop, not string handling: they accept and print
// exactly what the system does (192.168.1.300 is refused; IPv6 is
// compressed the standard way).

import Darwin

extension Address {
    /// Raw IP bytes, for masking and comparing networks. inet_pton parses,
    /// so this accepts exactly what the system does.
    static func bytes(of text: String, family: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: family == 4 ? 4 : 16)
        let af = family == 4 ? AF_INET : AF_INET6
        return inet_pton(af, text, &bytes) == 1 ? bytes : nil
    }

    /// `bytes` with every bit after the first `prefix` cleared.
    static func masked(_ bytes: [UInt8], toPrefix prefix: Int) -> [UInt8] {
        bytes.indices.map { index in
            let keep = max(0, min(8, prefix - index * 8))
            let mask: UInt8 = keep == 0 ? 0 : UInt8(truncatingIfNeeded: 0xFF << (8 - keep))
            return bytes[index] & mask
        }
    }

    /// Family of a bare address, or nil if it is not one. `inet_pton` rather
    /// than a regex: it rejects 192.168.1.300, which a regex often waves past.
    static func family(ofBareAddress text: String) -> Int? {
        var v4 = in_addr()
        if text.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 { return 4 }
        var v6 = in6_addr()
        if text.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 { return 6 }
        return nil
    }

    /// The system's spelling of 4 (IPv4) or 16 (IPv6) bytes; nil otherwise.
    static func text(_ bytes: [UInt8]) -> String? {
        let af: Int32
        switch bytes.count {
        case 4: af = AF_INET
        case 16: af = AF_INET6
        default: return nil
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(af, bytes, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// fe80::/10: this link only, never routed, and always passed.
    static func isLinkLocalV6(_ bytes: [UInt8]) -> Bool {
        bytes.count == 16 && bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80
    }
}
