// GateSettings — whether the on-demand gate is on, and which networks the
// user trusts. Root-owned, because turning the gate off opens the internet:
// a user-level process must not be able to write it (docs/08 §8).
//
// NetworkIdentity — which network this Mac is on, by its router's hardware
// address. Not the Wi-Fi name: anyone can name a hotspot "Home", and macOS
// 14+ hides Wi-Fi names from background services anyway.

import Darwin
import Foundation

public struct GateSettings: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version = GateSettings.currentVersion
    public var enabled: Bool
    /// Router hardware addresses, lower-case and zero-padded ("80:02:9c:…").
    public var trustedRouters: [String]
    /// docs/08 §12: hold back even known apps while you are away.
    public var strictAway: Bool
    /// Testing only (`tidegatectl gate away MINUTES`, root): treat the Mac as
    /// away until then, so level 3 can be exercised without walking off.
    /// It can only make the gate stricter, so it is no way around it.
    public var forceAwayUntil: Date?
    /// "Strict" (docs/08 §6.5): closed even while you are here, each new
    /// connection let through on demand for what you are using. Costs about
    /// a second on each new connection, which the menu warns about first.
    public var strictWhilePresent: Bool

    public init(enabled: Bool = false, trustedRouters: [String] = [], strictAway: Bool = false,
                strictWhilePresent: Bool = false) {
        self.enabled = enabled
        self.trustedRouters = trustedRouters
        self.strictAway = strictAway
        self.strictWhilePresent = strictWhilePresent
    }

    enum CodingKeys: String, CodingKey {
        case version, enabled, trustedRouters, strictAway, forceAwayUntil, strictWhilePresent
    }

    /// Written out so a file from before a setting existed still reads: a
    /// missing key is that setting's default, not damage (which reads as on).
    public init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        version = try keys.decode(Int.self, forKey: .version)
        enabled = try keys.decode(Bool.self, forKey: .enabled)
        trustedRouters = try keys.decode([String].self, forKey: .trustedRouters)
        strictAway = try keys.decode(Bool.self, forKey: .strictAway)
        forceAwayUntil = try keys.decodeIfPresent(Date.self, forKey: .forceAwayUntil)
        strictWhilePresent = try keys.decodeIfPresent(Bool.self, forKey: .strictWhilePresent) ?? false
    }

    /// Missing means never set up: the gate is off, which is also what the
    /// Mac was like before Tidegate. A damaged file is NOT off, because
    /// damaging it would then be a way to open the internet: it reads as on,
    /// trusting nothing.
    public static func load(from path: String = InstallPaths.gateSettings) -> GateSettings {
        guard FileManager.default.fileExists(atPath: path) else { return GateSettings() }
        guard let data = FileManager.default.contents(atPath: path),
              let settings = try? JSONDecoder().decode(GateSettings.self, from: data),
              settings.version == currentVersion else {
            return GateSettings(enabled: true)
        }
        return settings
    }

    public func save(to path: String = InstallPaths.gateSettings) throws {
        // 644: the menu app reads it to show the switch; only root writes.
        try AtomicFile.writeJSON(self, to: path, mode: 0o644)
    }

    public func trusts(router: String?) -> Bool {
        guard let router else { return false }
        return trustedRouters.contains(router)
    }
}

public enum NetworkIdentity {
    /// The current default router's hardware address, or nil (no network,
    /// or a VPN that owns the default route: both untrusted).
    public static func currentRouter() -> String? {
        if let route = defaultGateway(fromRoute: run("/sbin/route", ["-n", "get", "default"])),
           // GOTCHA: the router's ARP entry is scoped to its interface;
           // `arp -n <ip>` without `-i` finds it only some of the time.
           let address = hardwareAddress(fromARP: run(
               "/usr/sbin/arp", ["-n", "-i", route.interface, route.gateway]
           )) {
            return address
        }
        // GOTCHA: a process without macOS's Local Network permission sees an
        // empty ARP table (measured 2026-12-14: arp from a fresh binary said
        // "no entry" while the shell saw the router). The IPv6 routing table
        // is not hidden, and most routers' IPv6 address embeds their hardware
        // address, which gives the same identifier. Whether the root daemon is
        // affected at all: VM-TEST (docs/08 §11).
        let route6 = run("/sbin/route", ["-n", "get", "-inet6", "default"])
        return hardwareAddress(fromLinkLocal: linkLocalGateway(fromRoute: route6))
    }

    /// The name servers macOS is using now, from `scutil --dns`. Addresses
    /// only (a scoped "%en0" suffix dropped), each once.
    public static func resolvers() -> [String] {
        resolvers(fromScutil: run("/usr/sbin/scutil", ["--dns"]))
    }

    static func resolvers(fromScutil output: String) -> [String] {
        var found: [String] = []
        for line in output.split(separator: "\n") where line.contains("nameserver[") {
            guard let value = line.split(separator: ":", maxSplits: 1).last?
                .trimmingCharacters(in: .whitespaces)
                .split(separator: "%").first.map(String.init),
                  !value.isEmpty, !found.contains(value),
                  // A real address only: these become pfctl arguments as
                  // root, and pfctl looks up anything else as a host name.
                  isAddress(value) else { continue }
            found.append(value)
        }
        return found
    }

    static func isAddress(_ text: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
    }

    /// "gateway: fe80::8202:9cff:fe66:9eee%en0" from the IPv6 default route.
    static func linkLocalGateway(fromRoute output: String) -> String? {
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if parts.count == 2, parts[0] == "gateway", parts[1].lowercased().hasPrefix("fe80:") {
                return String(parts[1].split(separator: "%").first ?? "")
            }
        }
        return nil
    }

    /// Recover a hardware address from an EUI-64 link-local address: the
    /// interface ID is the MAC with ff:fe inserted in the middle and the
    /// universal/local bit (0x02 of the first byte) flipped. nil for
    /// privacy-style random IDs, which do not embed one.
    static func hardwareAddress(fromLinkLocal address: String?) -> String? {
        guard let address else { return nil }
        let groups = address.lowercased().split(separator: ":", omittingEmptySubsequences: false)
        guard groups.count >= 4 else { return nil }
        let id = groups.suffix(4).map { String(repeating: "0", count: max(0, 4 - $0.count)) + $0 }
        guard id.allSatisfy({ $0.count == 4 && $0.allSatisfy(\.isHexDigit) }) else { return nil }
        let bytes = id.joined().chunked(2).compactMap { UInt8($0, radix: 16) }
        guard bytes.count == 8, bytes[3] == 0xff, bytes[4] == 0xfe else { return nil }
        let mac = [bytes[0] ^ 0x02, bytes[1], bytes[2], bytes[5], bytes[6], bytes[7]]
        return mac.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// "gateway: 192.168.1.1" and "interface: en0" from
    /// `route -n get default`. Only an IPv4 address counts as a gateway: a VPN
    /// that owns the default route shows its interface there instead.
    static func defaultGateway(fromRoute output: String) -> (gateway: String, interface: String)? {
        var fields: [String: String] = [:]
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if parts.count == 2 { fields[parts[0]] = parts[1] }
        }
        guard let gateway = fields["gateway"], let interface = fields["interface"],
              !gateway.isEmpty, gateway.allSatisfy({ $0.isNumber || $0 == "." }),
              !interface.isEmpty, interface.allSatisfy({ $0.isLetter || $0.isNumber })
        else { return nil }
        return (gateway, interface)
    }

    /// "? (192.168.1.1) at 80:2:9c:66:9e:ee on en0 …", normalised to
    /// "80:02:9c:66:9e:ee". arp drops leading zeros; a trust list compared
    /// as text must not depend on that.
    static func hardwareAddress(fromARP output: String) -> String? {
        let words = output.split(separator: " ")
        guard let at = words.firstIndex(of: "at"), at + 1 < words.count else { return nil }
        let octets = words[at + 1].split(separator: ":")
        guard octets.count == 6,
              octets.allSatisfy({ (1...2).contains($0.count) && $0.allSatisfy(\.isHexDigit) })
        else { return nil }
        return octets.map { $0.count == 1 ? "0\($0)" : String($0) }.joined(separator: ":").lowercased()
    }

    fileprivate static func run(_ executable: String, _ arguments: [String]) -> String {
        // A tool that will not run reads as "no answer": untrusted, no router.
        (try? Subprocess.run(executable, arguments))?.stdout ?? ""
    }
}

private extension String {
    /// "8202" -> ["82", "02"].
    func chunked(_ size: Int) -> [String] {
        stride(from: 0, to: count, by: size).map {
            let start = index(startIndex, offsetBy: $0)
            return String(self[start..<(index(start, offsetBy: size, limitedBy: endIndex) ?? endIndex)])
        }
    }
}
