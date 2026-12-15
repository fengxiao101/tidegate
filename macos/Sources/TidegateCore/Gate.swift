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

    public init(signer: Signer, startedByUser: Bool = false) {
        self.signer = signer
        self.startedByUser = startedByUser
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

    public init(app: Program, process: Program? = nil) {
        self.app = app
        self.process = process ?? app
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
        case inUse, userStarted, knownApp, systemEssential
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
        if app.signer.isVouched, context.knownApps.contains(app.signer.family) {
            if context.strictAway && context.presence == .away { return .deny(.awayStrict) }
            return .allow(.knownApp)
        }
        return .deny(.unknownProgram)
    }
}
