// GateSettings — whether the on-demand gate is on, and which networks the
// user trusts. Root-owned, because turning the gate off opens the internet:
// a user-level process must not be able to write it (docs/08 §8).
//
// NetworkIdentity — which network this Mac is on: its router's hardware
// address, the Wi-Fi security, and the Wi-Fi name when macOS shows it
// (docs/08 §7). The address alone can be copied by any device (G20); a
// secured network's name and security also need its password to join.
//
// GOTCHA: macOS 15+ hides the Wi-Fi name from processes without Location
// permission ("<redacted>"). The security type is not hidden. Whether root
// sees the name is VM-TEST; if not, router and security decide.

import Darwin
import Foundation

public struct GateSettings: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version = GateSettings.currentVersion
    public var enabled: Bool
    public var trustedNetworks: [NetworkFingerprint]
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
    /// "Allow remote access": SSH and Screen Sharing may connect in from
    /// anywhere (PfRuleset.remoteTable). Off by default.
    public var remoteAccess: Bool
    /// Watching (docs/08 §6.7): until then the gate blocks nothing going out
    /// and only notes what it would have stopped while you were away.
    public var watchUntil: Date?
    /// When the first watch began. Set once, so only the first time the gate
    /// is turned on starts one.
    public var watchStarted: Date?

    /// A week: long enough to meet the weekly jobs (backups, updates, a
    /// Sunday sync), short enough that it is still remembered as "the start".
    public static let watchSeconds: TimeInterval = 7 * 24 * 3600

    public init(enabled: Bool = false, trustedNetworks: [NetworkFingerprint] = [], strictAway: Bool = false,
                strictWhilePresent: Bool = false, remoteAccess: Bool = false,
                watchUntil: Date? = nil, watchStarted: Date? = nil) {
        self.enabled = enabled
        self.trustedNetworks = trustedNetworks
        self.strictAway = strictAway
        self.strictWhilePresent = strictWhilePresent
        self.remoteAccess = remoteAccess
        self.watchUntil = watchUntil
        self.watchStarted = watchStarted
    }

    enum CodingKeys: String, CodingKey {
        case version, enabled, trustedNetworks, strictAway, forceAwayUntil, strictWhilePresent
        case remoteAccess, watchUntil, watchStarted
    }

    /// Written out so a file from before a setting existed still reads: a
    /// missing key is that setting's default, not damage (which reads as on).
    public init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        version = try keys.decode(Int.self, forKey: .version)
        enabled = try keys.decode(Bool.self, forKey: .enabled)
        // Files from before 2026-12-15 list `trustedRouters`, addresses only.
        // Those are dropped, not carried over: an address alone is the hole
        // G20 closes. The network is offered for trust again (stricter).
        trustedNetworks = try keys.decodeIfPresent([NetworkFingerprint].self, forKey: .trustedNetworks) ?? []
        strictAway = try keys.decode(Bool.self, forKey: .strictAway)
        forceAwayUntil = try keys.decodeIfPresent(Date.self, forKey: .forceAwayUntil)
        strictWhilePresent = try keys.decodeIfPresent(Bool.self, forKey: .strictWhilePresent) ?? false
        remoteAccess = try keys.decodeIfPresent(Bool.self, forKey: .remoteAccess) ?? false
        watchUntil = try keys.decodeIfPresent(Date.self, forKey: .watchUntil)
        watchStarted = try keys.decodeIfPresent(Date.self, forKey: .watchStarted)
    }

    /// Watching now: on, and the watch has not ended.
    public func watching(at now: Date) -> Bool {
        enabled && (watchUntil.map { $0 > now } ?? false)
    }

    /// Turn the gate on or off. The first time on starts the watch week, so
    /// a new install learns what this Mac does before it stops anything.
    public mutating func setEnabled(_ on: Bool, now: Date) {
        enabled = on
        guard on, watchStarted == nil else { return }
        watchStarted = now
        watchUntil = now.addingTimeInterval(Self.watchSeconds)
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

    public func trusts(_ network: NetworkFingerprint?) -> Bool {
        guard let network else { return false }
        return trustedNetworks.contains { $0.matches(network) }
    }

    /// Trust or stop trusting the network the Mac is on. Stopping removes
    /// every entry for its router: the stricter reading of "this network".
    public mutating func setTrust(_ trust: Bool, for network: NetworkFingerprint) {
        trustedNetworks.removeAll { $0.router == network.router }
        if trust { trustedNetworks.append(network) }
    }
}

/// What a trusted network must match.
public struct NetworkFingerprint: Codable, Hashable, Sendable {
    /// The router's hardware address, lower-case, zero-padded ("80:02:9c:…").
    public var router: String
    /// Wi-Fi security as macOS names it ("WPA2_PSK", "WPA3_SAE", "NONE"),
    /// or "wired".
    public var security: String
    /// The Wi-Fi name, when macOS shows it to this process.
    public var name: String?

    public static let wired = "wired"

    public init(router: String, security: String, name: String? = nil) {
        self.router = router
        self.security = security
        self.name = name
    }

    /// Same router and security, and the same name if one was recorded. A
    /// name recorded but unreadable now does not match: fail closed.
    public func matches(_ current: NetworkFingerprint) -> Bool {
        router == current.router && security == current.security
            && (name == nil || name == current.name)
    }
}

public enum NetworkIdentity {
    /// The network the Mac is on, or nil (no network, a VPN that owns the
    /// default route, or Wi-Fi whose security cannot be read: all untrusted).
    public static func current() -> NetworkFingerprint? {
        guard let (router, interface) = currentRouter() else { return nil }
        return fingerprint(router: router, summary: run("/usr/sbin/ipconfig", ["getsummary", interface]))
    }

    /// From `ipconfig getsummary IF`, whose top-level lines are indented two
    /// spaces: "  InterfaceType : WiFi", "  Security : WPA2_PSK",
    /// "  SSID : <redacted>".
    static func fingerprint(router: String, summary: String) -> NetworkFingerprint? {
        var fields: [String: String] = [:]
        for line in summary.split(separator: "\n") where line.hasPrefix("  ") && !line.hasPrefix("   ") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { fields[parts[0]] = parts[1] }
        }
        guard fields["InterfaceType"] == "WiFi" else {
            return NetworkFingerprint(router: router, security: NetworkFingerprint.wired)
        }
        guard let security = fields["Security"], !security.isEmpty else { return nil }
        let name = fields["SSID"].flatMap { $0.isEmpty || $0 == "<redacted>" ? nil : $0 }
        return NetworkFingerprint(router: router, security: security, name: name)
    }

    /// The default router's hardware address and the interface it is on.
    static func currentRouter() -> (router: String, interface: String)? {
        if let route = defaultGateway(fromRoute: run("/sbin/route", ["-n", "get", "default"])),
           // GOTCHA: the router's ARP entry is scoped to its interface;
           // `arp -n <ip>` without `-i` finds it only some of the time.
           let address = hardwareAddress(fromARP: run(
               "/usr/sbin/arp", ["-n", "-i", route.interface, route.gateway]
           )) {
            return (address, route.interface)
        }
        // GOTCHA: a process without macOS's Local Network permission sees an
        // empty ARP table (measured 2026-12-14: arp from a fresh binary said
        // "no entry" while the shell saw the router). The IPv6 routing table
        // is not hidden, and most routers' IPv6 address embeds their hardware
        // address, which gives the same identifier. Whether the root daemon is
        // affected at all: VM-TEST (docs/08 §11).
        let route6 = run("/sbin/route", ["-n", "get", "-inet6", "default"])
        guard let address = hardwareAddress(fromLinkLocal: linkLocalGateway(fromRoute: route6)),
              let interface = routeField("interface", in: route6),
              interface.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return (address, interface)
    }

    static func routeField(_ name: String, in output: String) -> String? {
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == name, !parts[1].isEmpty { return parts[1] }
        }
        return nil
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

    /// The DHCP server that gave the default interface its lease, as the
    /// lease names it (option 54, "server_identifier"). IPv4 only: DHCPv6
    /// answers come from link-local addresses, which always pass.
    public static func dhcpServers() -> [String] {
        guard let route = defaultGateway(fromRoute: run("/sbin/route", ["-n", "get", "default"])) else { return [] }
        let answer = run("/usr/sbin/ipconfig", ["getoption", route.interface, "server_identifier"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var v4 = in_addr()
        return inet_pton(AF_INET, answer, &v4) == 1 ? [answer] : []
    }

    /// Networks of this Mac's own virtual machines, from `ifconfig`.
    public static func virtualMachineNetworks() -> [String] {
        virtualMachineNetworks(fromIfconfig: run("/sbin/ifconfig", []))
    }

    /// A VM bridge's networks as CIDR ("192.168.64.0/24"), from `ifconfig`
    /// output. Only bridge100–103 whose members are all `vmenet` (a VM's
    /// end): Internet Sharing uses bridge100 too, with real devices as
    /// members, and those are strangers. Link-local is left out: it always
    /// passes.
    static func virtualMachineNetworks(fromIfconfig output: String) -> [String] {
        var networks: [String] = []
        for block in interfaceBlocks(output) where (100...103).map({ "bridge\($0)" }).contains(block.name) {
            let members = block.lines.compactMap { field("member:", in: $0) }
            guard !members.isEmpty, members.allSatisfy({ $0.hasPrefix("vmenet") }) else { continue }
            for line in block.lines {
                if let network = ipv4Network(line) ?? ipv6Network(line) { networks.append(network) }
            }
        }
        return networks
    }

    /// `ifconfig` output split per interface: a line starting in column 0
    /// ("bridge100: flags=…") begins one.
    private static func interfaceBlocks(_ output: String) -> [(name: String, lines: [String])] {
        var blocks: [(name: String, lines: [String])] = []
        for line in output.split(separator: "\n").map(String.init) {
            if let first = line.first, !first.isWhitespace, let colon = line.firstIndex(of: ":") {
                blocks.append((String(line[..<colon]), []))
            } else if !blocks.isEmpty {
                blocks[blocks.count - 1].lines.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        return blocks
    }

    /// The word after `label` on a line that starts with it.
    private static func field(_ label: String, in line: String) -> String? {
        let words = line.split(separator: " ")
        guard words.first.map(String.init) == label, words.count > 1 else { return nil }
        return String(words[1])
    }

    /// "inet 192.168.64.1 netmask 0xffffff00 …" -> "192.168.64.0/24".
    static func ipv4Network(_ line: String) -> String? {
        let words = line.split(separator: " ").map(String.init)
        guard words.first == "inet", words.count >= 4, words[2] == "netmask", words[3].hasPrefix("0x"),
              let mask = UInt32(words[3].dropFirst(2), radix: 16) else { return nil }
        var address = in_addr()
        guard inet_pton(AF_INET, words[1], &address) == 1 else { return nil }
        let network = UInt32(bigEndian: address.s_addr) & mask
        let bytes = [24, 16, 8, 0].map { String((network >> $0) & 0xff) }
        return bytes.joined(separator: ".") + "/\(mask.nonzeroBitCount)"
    }

    /// "inet6 fd2a:…:e632 prefixlen 64 …" -> "fd2a:d18d:f71a:6e4::/64".
    /// nil for link-local (fe80::/10, which always passes).
    static func ipv6Network(_ line: String) -> String? {
        let words = line.split(separator: " ").map(String.init)
        guard words.first == "inet6", words.count >= 4, words[2] == "prefixlen",
              let length = Int(words[3]), (8...128).contains(length) else { return nil }
        var address = in6_addr()
        let text = String(words[1].split(separator: "%").first ?? "")
        guard inet_pton(AF_INET6, text, &address) == 1 else { return nil }
        var bytes = withUnsafeBytes(of: address) { Array($0) }
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return nil }
        for index in bytes.indices {
            let keep = max(0, min(8, length - index * 8))
            bytes[index] &= keep == 8 ? 0xff : UInt8(truncatingIfNeeded: 0xff << (8 - keep))
        }
        withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: bytes) }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        let printed = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: printed, as: UTF8.self) + "/\(length)"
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
