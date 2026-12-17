// Gate — decides whether a program may make a new connection while the gate
// is closed (away, or Strict): the program rules R3–R6 of docs/08 §3.
//
// Only these. Local plumbing (R1), a trusted network (R2), name lookups and
// incoming connections are decided by the pf rules themselves
// (PfRuleset.buildGate) and never reach this function. An earlier copy of
// them here was reached only by tests: a second source of truth that could
// drift from the one enforcing (cleanup, 2026-12-15).
//
// WATCH OUT: a wrong "deny" here is a visible breakage, which the product
// forbids; a wrong "allow" is a hole. Change a rule only with its test.

import Darwin

/// Who signed a program, as far as the gate cares.
public enum Signer: Hashable, Sendable {
    /// Apple's own code: platform binaries and Apple apps, by identifier.
    case apple(identifier: String)
    /// A Developer ID or App Store signature, which Apple can revoke.
    case developer(team: String, identifier: String)
    /// Ad-hoc, unsigned, or a signature that no longer validates. Nobody
    /// vouches for it, which is what most malware looks like, and also what
    /// an app a developer runs from Xcode looks like. `identifier` is the
    /// code's own claim (or its path), so it is trusted only to match the
    /// frontmost app, never to earn background access.
    case unvouched(identifier: String)

    /// Programs that belong together: an app and its helpers share a team.
    /// Apple's apps are told apart by identifier, since they share a team.
    /// The prefixes keep an unvouched program from claiming another's family.
    public var family: String {
        switch self {
        case .apple(let identifier): "apple:\(identifier)"
        case .developer(let team, _): "team:\(team)"
        case .unvouched(let identifier): "unvouched:\(identifier)"
        }
    }

    /// Someone Apple can hold to account signed it.
    public var isVouched: Bool {
        if case .unvouched = self { return false }
        return true
    }
}

/// A program as seen at the moment it asks for a connection.
public struct Program: Hashable, Sendable {
    public let signer: Signer
    /// Launched from an app or terminal the user was using, and still
    /// running: a build, a download, an export. Worked out by whoever builds
    /// this value (process ancestry), not here.
    public let startedByUser: Bool
    /// Apple-signed and installed in macOS's sealed system folders
    /// (`Gate.systemServiceFolders`): a daemon or helper of macOS itself,
    /// not a general tool like `curl` in /usr/bin.
    public let isSystemService: Bool

    public init(signer: Signer, startedByUser: Bool = false, isSystemService: Bool = false) {
        self.signer = signer
        self.startedByUser = startedByUser
        self.isSystemService = isSystemService
    }
}

public enum Presence: Sendable {
    /// Using the Mac, or attending to it without input (video, a call).
    case present
    case away
}

/// A new connection, by who it is for.
public struct Flow: Sendable {
    /// The app the connection is for.
    public let app: Program
    /// The process doing the work, when it differs from `app`: WebKit for
    /// Safari. The same as `app` otherwise.
    public let process: Program
    public let destination: Destination

    public init(app: Program, process: Program? = nil, destination: Destination = .internet) {
        self.app = app
        self.process = process ?? app
        self.destination = destination
    }
}

public struct GateContext: Sendable {
    public var presence: Presence
    public var frontmost: Signer?
    /// Families of vouched apps the user has brought to the front at least
    /// once. Build it with `Gate.remember`, which refuses unvouched ones.
    public var knownApps: Set<String>
    /// Apple daemons that keep the Mac safe and findable, by identifier.
    public var essentials: Set<String>
    /// Optional stricter mode: known apps may not sync while you are away.
    public var strictAway: Bool

    public init(
        presence: Presence,
        frontmost: Signer? = nil,
        knownApps: Set<String> = [],
        essentials: Set<String> = Gate.defaultEssentials,
        strictAway: Bool = false
    ) {
        self.presence = presence
        self.frontmost = frontmost
        self.knownApps = knownApps
        self.essentials = essentials
        self.strictAway = strictAway
    }
}

public struct GateVerdict: Equatable, Sendable {
    public enum Reason: String, Sendable {
        // Allowed
        case inUse, userStarted, knownApp, systemEssential, appleService
        // Denied
        case unknownProgram, awayStrict
    }

    public let allowed: Bool
    public let reason: Reason

    static func allow(_ reason: Reason) -> GateVerdict { GateVerdict(allowed: true, reason: reason) }
    static func deny(_ reason: Reason) -> GateVerdict { GateVerdict(allowed: false, reason: reason) }
}

public enum Gate {
    /// macOS daemons whose traffic keeps the Mac updated, on time and
    /// findable. By signing identifier, so `curl` and `python`, which are
    /// also Apple-signed, are never on it: general tools are how malware
    /// lives off the land. VM-TEST: confirm each identifier and the hosts
    /// it uses (docs/08 §11).
    public static let defaultEssentials: Set<String> = [
        "com.apple.softwareupdated",
        "com.apple.mobileassetd",       // XProtect and other security data
        "com.apple.timed",
        "com.apple.apsd",               // Apple push: messages, Find My, iCloud
        "com.apple.findmydeviced",
        "com.apple.cloudd",
        // BYPASS: background downloads macOS runs for an app (docs/09, G7).
        // Allowed, because blocking them breaks app updates and downloads
        // while you are away; any program can ask it for one, malware too.
        "com.apple.nsurlsessiond",
        "com.apple.trustd",             // certificate revocation checks
    ]

    /// Where macOS keeps its own programs. Both are on the sealed, read-only
    /// system volume, so nothing can add a program there; with an Apple
    /// signature as well, a program found there is part of macOS.
    /// General tools (`curl`, `python3`, `osascript`) live in /usr/bin.
    public static let systemServiceFolders = ["/System/Library/", "/usr/libexec/"]

    /// Developers whose background helpers (updaters, sync) may connect
    /// while you are away before you have opened any of their apps, which
    /// R5 otherwise needs. By team, as `codesign -dv` printed it from their
    /// apps on 2026-12-15 (docs/01 §26). A team is a company, and only it
    /// can sign as it; a short list, because each entry is trust given
    /// without asking.
    /// BYPASS: the whole team passes while away, so a trojaned app of
    /// theirs would too, as it would once opened anyway (docs/09, W5).
    public static let wellKnownTeams: [String: String] = [
        "EQHXZ8M8AV": "Google",
        "UBF8T346G9": "Microsoft",
        "BJ4HAAB9B3": "Zoom",
    ]

    /// R5: an app you have used, or one from a well-known developer.
    static func isKnown(_ signer: Signer, _ context: GateContext) -> Bool {
        guard signer.isVouched else { return false }
        if case .developer(let team, _) = signer, wellKnownTeams[team] != nil { return true }
        return context.knownApps.contains(signer.family)
    }

    /// Learn an app the user brought to the front (R5's list). Unvouched
    /// code is never remembered: it works while in front, never behind.
    public static func remember(_ frontmost: Signer, in known: inout Set<String>) {
        guard frontmost.isVouched else { return }
        known.insert(frontmost.family)
    }

    /// R3–R6 of docs/08 §3, most specific first.
    public static func decide(_ flow: Flow, _ context: GateContext) -> GateVerdict {
        let app = flow.app, process = flow.process
        if case .apple(let identifier) = process.signer, context.essentials.contains(identifier) {
            return .allow(.systemEssential)
        }
        // macOS's own services may reach Apple's network (G14, 2026-12-15):
        // iCloud, Messages and push keep working while you are away. Until
        // then 17.0.0.0/8 was open to every program, malware's iCloud
        // uploads included.
        // BYPASS: a system service can still be asked to fetch from Apple's
        // network for another program, as with nsurlsessiond (G7).
        if flow.destination == .appleNetwork, case .apple = process.signer, process.isSystemService {
            return .allow(.appleService)
        }
        // What you are looking at must work. Only Strict asks this (present
        // and not Strict is fully open), and there a signature is required:
        // any program can make itself "frontmost" for an instant, with no
        // window. Unsigned code you started yourself still passes, as R4.
        // BYPASS: signed malware can do the same (docs/09, S5).
        if context.presence == .present, app.signer.isVouched,
           app.signer.family == context.frontmost?.family {
            return .allow(.inUse)
        }
        if app.startedByUser || process.startedByUser {
            return .allow(.userStarted)
        }
        if isKnown(app.signer, context) {
            if context.strictAway && context.presence == .away { return .deny(.awayStrict) }
            return .allow(.knownApp)
        }
        return .deny(.unknownProgram)
    }
}

/// Where a connection goes, in the gate's terms.
public enum Destination: Sendable {
    case loopback
    /// 169.254/16, fe80::/10: cannot leave the local link.
    case linkLocal
    /// Private ranges: printers, NAS, the router, other devices.
    case localNetwork
    /// 100.64.0.0/10, the shared address space of RFC 6598: peers on a VPN
    /// such as Tailscale, or a provider's carrier-grade NAT. Not the open
    /// internet, not quite your local network either.
    case sharedAddressSpace
    /// Apple's own address blocks: 17.0.0.0/8, and its three IPv6 /32s
    /// (`appleIPv6Blocks`). Push, iCloud, time, Find My. Apple also serves
    /// from CDNs such as Akamai, shared with everyone, which this does not
    /// cover: there macOS's services wait until you are back.
    case appleNetwork
    case internet
}

public extension Destination {
    /// Apple's IPv6 allocations, one from each regional registry, as the
    /// first four bytes of each /32 (registry records, docs/01 §24 and §30).
    /// Missing the Asian one refused macOS's services there while you were
    /// away (the demo recording, 2026-12-17).
    static let appleIPv6Blocks: [[UInt8]] = [
        [0x26, 0x20, 0x01, 0x49],   // 2620:149::/32, ARIN: Apple Inc.
        [0x24, 0x03, 0x03, 0x00],   // 2403:300::/32, APNIC: Apple South Asia
        [0x2a, 0x01, 0xb7, 0x40],   // 2a01:b740::/32, RIPE: Apple Distribution International
    ]

    /// Where an address points, in the gate's terms.
    static func of(_ address: String) -> Destination {
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            let b = withUnsafeBytes(of: v4.s_addr) { Array($0) }  // network order
            switch (b[0], b[1]) {
            case (127, _): return .loopback
            case (169, 254): return .linkLocal
            case (10, _), (192, 168): return .localNetwork
            case (172, 16...31): return .localNetwork
            case (17, _): return .appleNetwork
            case (100, 64...127): return .sharedAddressSpace
            default: return .internet
            }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, address, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            if b.prefix(15).allSatisfy({ $0 == 0 }) && b[15] == 1 { return .loopback }
            if b[0] == 0xfe && b[1] & 0xc0 == 0x80 { return .linkLocal }
            if b[0] & 0xfe == 0xfc { return .localNetwork }   // fc00::/7
            if appleIPv6Blocks.contains(Array(b[0...3])) { return .appleNetwork }
            return .internet
        }
        return .internet
    }

    /// Both IPv6 and in the same /64: a neighbour on this Mac's own network,
    /// even with a global address (docs/09 A8). Never true for IPv4.
    static func sameIPv6Network(_ first: String, _ second: String) -> Bool {
        var a = in6_addr(), b = in6_addr()
        guard inet_pton(AF_INET6, first, &a) == 1, inet_pton(AF_INET6, second, &b) == 1 else { return false }
        let prefixA = withUnsafeBytes(of: a) { Array($0.prefix(8)) }
        let prefixB = withUnsafeBytes(of: b) { Array($0.prefix(8)) }
        return prefixA == prefixB
    }
}
