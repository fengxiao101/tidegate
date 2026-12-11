// Policy — the single description of who is blocked when.
//
// This is the second implementation of a schema the Python tidegate already
// implements, which CLAUDE.md calls the repetition trap. It is duplicated on
// purpose: the box and the Mac must enforce the same rules while sharing no
// runtime. The safeguard is shared/conformance/*.json, which both read.
//
// WATCH OUT: parsing is hand-written rather than Codable because the error
// messages are part of the contract — policy-errors.json asserts on them.
// Codable's own messages name Swift types, which tells the owner nothing
// about the policy file they have to fix.

import Foundation

public struct PolicyError: Error, CustomStringConvertible, Equatable {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// How a client is recognised on the wire. `mac` survives a DHCP lease
/// change; `ip` does not, which is why MAC is preferred where available.
public struct Selector: Hashable, Sendable {
    public let kind: String
    public let value: String
    /// 4 or 6 for `ip`; nil for `mac`, which is layer 2 and has no family.
    public let family: Int?
}

/// A destination range. Kept separate from `Selector` because a client is one
/// device and a destination may be a whole subnet.
public struct Network: Hashable, Sendable {
    public let value: String
    public let family: Int
}

public struct Client: Hashable, Sendable {
    public let label: String
    public let selectors: [Selector]

    /// The IP family (4 or 6) this client's traffic would escape the BOX's
    /// block in, or nil if both are covered. The Mac blocks itself whole and
    /// never uses selectors; this is here because the policy file is shared,
    /// and people validate it on the Mac before copying it to a box. Same
    /// rule as the box's Client.unmatched_family(): a MAC is matched below
    /// IP and covers both families.
    public var unmatchedFamily: Int? {
        if selectors.contains(where: { $0.kind == "mac" }) { return nil }
        let missing = Set([4, 6]).subtracting(selectors.compactMap(\.family))
        return missing.min()
    }
}

public struct Window: Hashable, Sendable {
    public let name: String
    public let mode: Mode
    /// 0 = Monday, matching the Python layer. See Weekday.swift.
    public let days: Set<Int>
    /// Inclusive.
    public let startMinute: Int
    /// Exclusive, so back-to-back windows never both claim the boundary.
    public let endMinute: Int
    /// nil means every client. An empty set is rejected at parse time, since
    /// "applies to nobody" is always a mistake rather than an intent.
    public let clientKeys: Set<String>?

    public var crossesMidnight: Bool { startMinute > endMinute }

    public func applies(to clientKey: String) -> Bool {
        clientKeys == nil || clientKeys!.contains(clientKey)
    }
}

public struct LockSettings: Hashable, Sendable {
    public var unlockDelayMinutes = 15
    public var confirmWindowMinutes = 5
    public var unlockDurationMinutes = 30
    public var emergencyAllowance = 5
    public init() {}
}

extension LockSettings {
    /// One row per setting: its key in the policy file, the least value that
    /// keeps the lock usable (a zero-length confirm window would expire the
    /// instant it opened), and whether a LOWER value makes an unlock cheaper.
    /// The parser and the strictness check both read this, so a new setting
    /// is one line that neither can forget. Computed rather than stored:
    /// WritableKeyPath is not Sendable, and Swift 6 rejects it in a static let.
    static var fields: [(key: String, field: WritableKeyPath<LockSettings, Int>,
                         minimum: Int, cheaperWhenLower: Bool)] {
        [
            ("unlock_delay_minutes", \.unlockDelayMinutes, 0, true),
            ("confirm_window_minutes", \.confirmWindowMinutes, 1, false),
            ("unlock_duration_minutes", \.unlockDurationMinutes, 1, false),
            ("emergency_allowance", \.emergencyAllowance, 0, false),
        ]
    }
}

public struct Policy: Sendable {
    public let timezone: String
    public let clients: [String: Client]
    public let windows: [Window]
    public let lock: LockSettings
    public let blockedDomains: [String]
    public let exemptDestinations: [Network]
    /// Legal but probably not what was meant; `validate` prints them. Made by
    /// the parser, which alone knows what was defaulted, and pinned to the
    /// box's by shared/conformance/policy-warnings.json.
    public var warnings: [String] = []
}

// MARK: - Typed field reading

/// Mirrors the Python `_field` reader: one place that produces "where in the
/// file" messages, so no call site hand-rolls a path string.
struct Fields {
    let raw: [String: Any]
    let path: String

    private func where_(_ key: String) -> String {
        path.isEmpty ? key : "\(path).\(key)"
    }

    /// JSONSerialization bridges `true` to an NSNumber that casts cleanly to
    /// Int, so a bool would silently pass as a count. Catch it by type id.
    private static func isBoolean(_ value: Any) -> Bool {
        CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
    }

    /// A key this file does not know is a mistake, not an extra. They used to
    /// be ignored, so `unlock_delay_minute` silently meant the default while
    /// validate said OK. Keys starting with "_" are comments. Same rule and
    /// wording as the box (shared/conformance/policy-errors.json).
    func rejectUnknownKeys(_ known: [String]) throws {
        for key in raw.keys.sorted() where !key.hasPrefix("_") && !known.contains(key) {
            throw PolicyError(
                "\(where_(key)): unknown key. Known here: \(known.joined(separator: ", "))")
        }
    }

    /// `null` is refused rather than read as "missing": it used to slip the
    /// default in silently (`"timezone": null` became UTC with no warning),
    /// and the box refuses it. Leave the key out to get the default.
    func value(_ key: String) throws -> Any? {
        guard let found = raw[key] else { return nil }
        if found is NSNull {
            throw PolicyError("\(where_(key)): null is not allowed. Leave the key out instead")
        }
        return found
    }

    func string(_ key: String, default fallback: String? = nil) throws -> String {
        guard let found = try value(key) else {
            if let fallback { return fallback }
            throw PolicyError("\(where_(key)): required")
        }
        guard let text = found as? String else {
            throw PolicyError("\(where_(key)): expected a string")
        }
        try refuseUnsafeText(text, at: where_(key))
        return text
    }

    func int(_ key: String, default fallback: Int? = nil) throws -> Int {
        guard let found = try value(key) else {
            if let fallback { return fallback }
            throw PolicyError("\(where_(key)): required")
        }
        // 15.0 bridges to Int 15 too; the box refuses it, so this does.
        let isFloat = (found as? NSNumber).map { CFNumberIsFloatType($0 as CFNumber) } ?? false
        guard !Fields.isBoolean(found), !isFloat, let number = found as? Int else {
            throw PolicyError("\(where_(key)): expected a whole number")
        }
        return number
    }

    func object(_ key: String, default fallback: [String: Any]? = nil) throws -> [String: Any] {
        guard let found = try value(key) else {
            if let fallback { return fallback }
            throw PolicyError("\(where_(key)): required")
        }
        guard let dictionary = found as? [String: Any] else {
            throw PolicyError("\(where_(key)): expected an object")
        }
        return dictionary
    }

    func array(_ key: String, default fallback: [Any]? = nil) throws -> [Any] {
        guard let found = try value(key) else {
            if let fallback { return fallback }
            throw PolicyError("\(where_(key)): required")
        }
        guard let list = found as? [Any] else {
            throw PolicyError("\(where_(key)): expected a list")
        }
        return list
    }
}

// MARK: - Address validation

enum Address {
    private static let macPattern = try! NSRegularExpression(
        pattern: "^[0-9a-f]{2}(:[0-9a-f]{2}){5}$", options: .caseInsensitive
    )

    static func parseMAC(_ text: String, path: String) throws -> Selector {
        let range = NSRange(text.startIndex..., in: text)
        guard macPattern.firstMatch(in: text, range: range) != nil else {
            throw PolicyError(
                "\(path): expected aa:bb:cc:dd:ee:ff, got '\(text)'"
            )
        }
        return Selector(kind: "mac", value: text.lowercased(), family: nil)
    }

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

    /// The widest range allowed anywhere a network is accepted. A /8 is a
    /// whole private network such as 10.0.0.0/8; wider is a typo, or an
    /// exemption so large the block means little. Same limits on the box.
    static let widestPrefix = [4: 8, 6: 16]

    static func parseNetwork(_ text: String, path: String) throws -> Network {
        // Not split(separator:), which drops empty pieces: "" gave no parts
        // and crashed on parts[0] — the daemon and the watchdog both, since
        // they read the same policy — and "192.168.1.0/" gave one part and
        // reached pf verbatim, which rejected the whole ruleset.
        let parts = text.components(separatedBy: "/")
        guard parts.count <= 2, !text.contains("%") else {
            throw PolicyError("\(path): not a valid IP address or CIDR ('\(text)')")
        }
        let host = parts[0]
        guard let family = family(ofBareAddress: host) else {
            throw PolicyError("\(path): not a valid IP address or CIDR ('\(text)')")
        }
        guard parts.count == 2 else { return Network(value: host, family: family) }
        let maximum = family == 4 ? 32 : 128
        guard parts[1].allSatisfy({ ("0"..."9").contains($0) }),
              let prefix = Int(parts[1]), (0...maximum).contains(prefix),
              let network = Self.network(host, family: family, prefix: prefix)
        else {
            throw PolicyError(
                "\(path): prefix length must be 0-\(maximum) for IPv\(family), got '\(text)'"
            )
        }
        // Width first, so the advice can never be "write the whole internet".
        if let widest = widestPrefix[family], prefix < widest {
            throw PolicyError(
                "\(path): '\(text)' covers too much to be an exception to a block "
                + "(the widest allowed is /\(widest)). For one address, write '\(host)'")
        }
        // Then strict, like the box: "192.168.8.5/24" is refused rather than
        // read as the whole /24. Reading it leniently also read
        // "192.168.8.1/0" as everything, and this layer passed the text to pf
        // unchanged — so `pass out quick inet from any to 192.168.8.1/0`
        // exempted the whole internet while validate said OK.
        guard network.hostBitsClear else {
            throw PolicyError(
                "\(path): '\(text)' has host bits set. Write '\(network.address)/\(prefix)' "
                + "for the whole network, or '\(host)' for one address")
        }
        // One address written as a /32 or /128 is rendered bare, as the box
        // renders it, so both layers mean and print the same thing.
        let isOneAddress = prefix == maximum
        return Network(value: isOneAddress ? network.address : "\(network.address)/\(prefix)",
                       family: family)
    }

    /// The network part of `host`/`prefix`, and whether masking changed it.
    private static func network(_ host: String, family: Int, prefix: Int)
        -> (address: String, hostBitsClear: Bool)? {
        guard let original = Address.bytes(of: host, family: family) else { return nil }
        let bytes = Address.masked(original, toPrefix: prefix)
        var text = [CChar](repeating: 0, count: 64)
        let af = family == 4 ? AF_INET : AF_INET6
        guard inet_ntop(af, bytes, &text, socklen_t(text.count)) != nil else { return nil }
        let address = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                             as: UTF8.self)
        return (address, bytes == original)
    }

    /// A client is one device. A range here is almost always a copy-paste from
    /// the exemption list, so say so rather than silently matching nothing.
    static func parseClientIP(_ text: String, path: String) throws -> Selector {
        if text.contains("/") {
            throw PolicyError(
                "\(path): expected a single address, got the range '\(text)'. "
                + "Use exempt_destinations for ranges."
            )
        }
        // A zone index ("fe80::1%eth0") names an interface on one machine;
        // the box's nft refuses it, so both layers do.
        guard !text.contains("%"), let family = family(ofBareAddress: text) else {
            throw PolicyError("\(path): not a valid IP address or CIDR ('\(text)')")
        }
        return Selector(kind: "ip", value: text, family: family)
    }
}
