// GateController — keeps the pf gate's two tables in step with the person at
// the Mac (docs/08 §6.1): open while they are present, closed while away,
// the local network open only on a trusted network.
//
// The daemon calls `step` every `pollSeconds`. Idle time is cheap to read and
// read every step, so the first key press after a quiet spell opens the gate
// before the click that follows it. Everything slower (attention, which
// router, settings) is read only when it can change the answer.

import Foundation

/// What the menu app, running in your login session, reports about the
/// screen: things a root daemon cannot see for itself (docs/09, M4, M5).
public struct UserState: Codable, Equatable, Sendable {
    public var screenLocked: Bool
    public var displayAsleep: Bool
    /// Microphone or camera in use: a call, even one holding no display
    /// assertion.
    public var microphoneOrCamera: Bool
    public var reportedAt: Date

    public init(screenLocked: Bool = false, displayAsleep: Bool = false,
                microphoneOrCamera: Bool = false, reportedAt: Date = Date()) {
        self.screenLocked = screenLocked
        self.displayAsleep = displayAsleep
        self.microphoneOrCamera = microphoneOrCamera
        self.reportedAt = reportedAt
    }

    /// The app reports every 10 s and on every change; three missed means
    /// it is not running, and idle time alone decides.
    public static let staleAfterSeconds = 30.0
}

/// What the controller reads. Live values in the daemon, fakes in tests.
public protocol GateSensors {
    func idleSeconds() -> Double?
    func attention() -> Bool
    func network() -> NetworkFingerprint?
    func settings() -> GateSettings
    func resolvers() -> [String]
    func userState() -> UserState?
    /// The screen is locked, read by root itself: the menu app reports it
    /// too, but malware running as the user can stop the menu app.
    func systemScreenLocked() -> Bool
    /// The DHCP server this network's lease named (PfRuleset.dhcpTable).
    func dhcpServers() -> [String]
    /// This Mac's own VMs' networks (PfRuleset.vmTable).
    func virtualMachineNetworks() -> [String]
}

public extension GateSensors {
    func systemScreenLocked() -> Bool { false }
    func dhcpServers() -> [String] { [] }
    func virtualMachineNetworks() -> [String] { [] }
}

public struct LiveGateSensors: GateSensors {
    private let reported: @Sendable () -> UserState?
    public init(userState: @escaping @Sendable () -> UserState? = { nil }) { reported = userState }
    public func idleSeconds() -> Double? { PresenceSensor.idleSeconds() }
    public func attention() -> Bool { PresenceRule.attention(PresenceSensor.assertions()) }
    public func network() -> NetworkFingerprint? { NetworkIdentity.current() }
    public func settings() -> GateSettings { GateSettings.load() }
    public func resolvers() -> [String] { NetworkIdentity.resolvers() }
    public func userState() -> UserState? { reported() }
    public func systemScreenLocked() -> Bool { PresenceSensor.screenLocked() }
    public func dhcpServers() -> [String] { NetworkIdentity.dhcpServers() }
    public func virtualMachineNetworks() -> [String] { NetworkIdentity.virtualMachineNetworks() }
}

public final class GateController: @unchecked Sendable {
    /// 0.1 s: a hand moves well over 0.1 s before it clicks, so the gate is
    /// open by the click. Reading idle time ten times a second costs
    /// microseconds.
    public static let pollSeconds = 0.1
    /// Settings, router and attention are re-read this often: 2 s is how long
    /// a newly trusted network or a turned-off gate may take to apply.
    public static let slowReadSeconds = 2.0
    /// After pf refuses a write (say the gate rules are not loaded yet), wait
    /// this long before trying again rather than ten times a second.
    public static let retrySeconds = 1.0

    public struct State: Equatable, Sendable {
        public var enabled = false
        public var presence: Presence = .away
        public var open = false
        public var trustedNetwork = false
        /// What <tidegate_dns> holds. Empty never: with no resolvers found,
        /// lookups are allowed anywhere rather than break every name.
        public var resolvers: [String] = []
        public var resolversUnknown = false
        /// When presence last turned to away; nil while present. "Work you
        /// started" must have started before this (ProcessAttribution).
        public var awaySince: Date?
        /// Strict (GateSettings.strictWhilePresent): the gate stays closed
        /// while you are here too, and opens server by server.
        public var strict = false
        /// The watch week (GateSettings.watchUntil): open even while away;
        /// what would have been stopped is only noted.
        public var watching = false
        public var remoteAccess = false
        public var dhcpServers: [String] = []
        public var virtualMachines: [String] = []

        public init() {}

        /// Every table the gate's rules read, and what it should hold. The
        /// gate's own first: a key press waits on it.
        public var tables: [(name: String, addresses: [String])] {
            [
                (PfRuleset.gateTable, open ? PfRuleset.gateOpenAddresses : []),
                (PfRuleset.lanTable, trustedNetwork ? PfRuleset.privateRanges : []),
                (PfRuleset.resolverTable, resolvers),
                (PfRuleset.dhcpTable, dhcpServers),
                (PfRuleset.vmTable, virtualMachines),
                (PfRuleset.remoteTable, remoteAccess ? PfRuleset.gateOpenAddresses : []),
            ]
        }

        /// What <tidegate_dns> holds for these resolvers. With none found,
        /// lookups may go anywhere rather than break every name.
        public static func resolverTable(_ found: [String]) -> [String] {
            found.isEmpty ? PfRuleset.gateOpenAddresses : found
        }
    }

    private let sensors: GateSensors
    private let gate: GateSwitch
    private let lock = NSLock()
    /// The daemon steps from its timer AND right after each rule reload, on
    /// different threads; the caches below assume one step at a time.
    private let stepping = NSLock()
    private var applied: State?
    private var current = State()
    private var reassert = true
    /// Bumped by each reload; a write clears `reassert` only if no reload
    /// came in while it ran (a reload mid-write would otherwise be missed).
    private var reloads = 0
    private var cachedSystemLock = false
    private var lastSlowRead: Date?
    private var cachedAttention = false
    private var wasIdleForLong = false
    private var lastFailure: Date?
    private var cachedNetwork: NetworkFingerprint?
    private var cachedSettings = GateSettings()
    private var cachedResolvers: [String] = []
    private var cachedDHCP: [String] = []
    private var cachedVMs: [String] = []

    public init(sensors: GateSensors = LiveGateSensors(), gate: GateSwitch) {
        self.sensors = sensors
        self.gate = gate
    }

    /// The daemon reloads the anchor every tick; a reload may empty the
    /// tables (docs/08 §11), so they are written again after each one.
    public func anchorWasReloaded() {
        lock.lock(); reassert = true; reloads += 1; lock.unlock()
    }

    public var state: State {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    /// One pass. Returns an error description if pf refused, so the daemon
    /// can log it; the tables then stay as they were, and an unknown state
    /// is retried on the next step.
    @discardableResult
    public func step(now: Date = Date()) -> String? {
        stepping.lock()
        defer { stepping.unlock() }
        let idle = sensors.idleSeconds()
        let slowDue = lastSlowRead.map { now.secondsForExpiry(since: $0) >= Self.slowReadSeconds } ?? true
        // Unknown idle time is "away": fail closed.
        let idleForLong = (idle ?? .infinity) >= PresenceRule.idleTimeoutSeconds
        if slowDue {
            cachedSettings = sensors.settings()
            cachedNetwork = sensors.network()
            cachedResolvers = sensors.resolvers()
            cachedSystemLock = sensors.systemScreenLocked()
            cachedDHCP = sensors.dhcpServers()
            cachedVMs = sensors.virtualMachineNetworks()
            lastSlowRead = now
        }
        // The menu app's report, if fresh: a locked screen or a sleeping
        // display is away at once; a call is presence without input.
        let report = sensors.userState().flatMap {
            now.secondsForExpiry(since: $0.reportedAt) < UserState.staleAfterSeconds ? $0 : nil
        }
        // Attention matters only once input has gone quiet; reading it then
        // costs a signature check per assertion holder, so not every 0.1 s.
        // Read at once at the crossing, though: waiting for the next slow
        // read would close the gate for up to 2 s in the middle of a film.
        if idleForLong && (slowDue || !wasIdleForLong) { cachedAttention = sensors.attention() }
        if !idleForLong { cachedAttention = false }
        wasIdleForLong = idleForLong
        // Audio and display-on assertions count only while the menu app
        // reports (G18): only it can say the display went to sleep, so
        // without it malware playing silent audio would keep the gate open
        // for good. Without the menu, input and the lock decide.
        let attended = report != nil && cachedAttention

        var next = State()
        next.enabled = cachedSettings.enabled
        let forcedAway = cachedSettings.forceAwayUntil.map { $0 > now } ?? false
        next.presence = forcedAway ? .away : PresenceRule.presence(
            idleSeconds: idle ?? .infinity,
            attention: attended || report?.microphoneOrCamera == true,
            screenLocked: cachedSystemLock || (report.map { $0.screenLocked || $0.displayAsleep } ?? false)
        )
        next.strict = cachedSettings.strictWhilePresent
        next.watching = cachedSettings.watching(at: now)
        // Strict keeps it closed even for you: each server is then opened on
        // demand, like while away, for the app in front (AwayGate.swift).
        // Watching keeps it open even while away; the daemon judges what
        // passes instead, and notes what it would have stopped.
        let openForYou = next.presence == .present && !next.strict
        next.open = next.enabled && (openForYou || next.watching)
        next.trustedNetwork = next.enabled && cachedSettings.trusts(cachedNetwork)
        next.resolversUnknown = cachedResolvers.isEmpty
        next.resolvers = State.resolverTable(cachedResolvers)
        next.remoteAccess = next.enabled && cachedSettings.remoteAccess
        next.dhcpServers = cachedDHCP
        next.virtualMachines = cachedVMs

        lock.lock()
        next.awaySince = next.presence == .present ? nil : (current.awaySince ?? now)
        let reloadsBefore = reloads
        // After a reload every table may be empty: write them all.
        let written = reassert ? nil : applied
        // Off loads no gate rules, so its tables do not exist; there is
        // nothing to write until it is on again.
        let mustWrite = next.enabled && (reassert || applied != next)
        let backingOff = lastFailure.map { now.secondsForExpiry(since: $0) < Self.retrySeconds } ?? false
        if !next.enabled { applied = nil }
        current = next
        lock.unlock()
        guard mustWrite, !backingOff else { return nil }

        do {
            let before = Dictionary(uniqueKeysWithValues: (written?.tables ?? []).map { ($0.name, $0.addresses) })
            for table in next.tables where before[table.name] != table.addresses {
                try gate.fill(table.name, with: table.addresses)
            }
            lock.lock()
            applied = next
            if reloads == reloadsBefore { reassert = false }
            lastFailure = nil
            lock.unlock()
            return nil
        } catch {
            // Unknown state: written again once the back-off passes.
            lock.lock(); applied = nil; lastFailure = now; lock.unlock()
            return "\(error)"
        }
    }
}
