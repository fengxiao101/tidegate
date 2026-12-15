// AwayGate — level 3 of the gate (docs/08): while you are away, a program
// you trust gets exactly the server it asks for, and nothing else gets
// anything.
//
// The path for one dropped packet:
//   BlockedAttempts hears it → SocketScanner finds the owning process →
//   ProcessAttribution says who it is (signer, started by you?) →
//   Gate.decide rules → AwayOpener adds a rule for that ONE connection.
// The packet's own retry (about 1 s later, by the kernel) then goes through.
//
// One rule per connection, not per address (review, 2026-12-15): an address
// opened for Safari was open to every program, so malware could make Safari
// visit its server and then use the opening itself. Now it gets nothing.
// BYPASS: malware can still make a trusted app do the talking (docs/09, G16).

import Darwin
import Foundation

/// Who a connection is for: the process that made it, and the app it works
/// for. They differ for helpers: Safari's pages are fetched by WebKit's
/// networking process, which launchd starts, not Safari.
public struct Parties: Equatable, Sendable {
    public let app: Program
    public let process: Program

    public init(app: Program, process: Program) {
        self.app = app
        self.process = process
    }

    /// A process working for itself.
    public init(_ program: Program) { self.init(app: program, process: program) }
}

/// Who a process is, for the gate: its signer, and whether you started it.
public enum ProcessAttribution {
    /// The process and the app responsible for it (ProcessFacts.responsible).
    /// A helper the system started for an app (Safari's WebKit process,
    /// launched by launchd) is judged as that app. A CHILD of the app is
    /// not: it is judged as itself, so "work you started" (R4, with its
    /// was-anyone-here check) decides. Otherwise a script malware has
    /// Terminal run would count as Terminal (review, 2026-12-15).
    public static func parties(
        pid: pid_t,
        responsible: (pid_t) -> pid_t? = ProcessFacts.responsible(for:),
        ancestry: (pid_t) -> [pid_t] = { ProcessFacts.ancestry(of: $0) },
        identify: (pid_t) -> Program?
    ) -> Parties? {
        guard let process = identify(pid) else { return nil }
        guard let owner = responsible(pid), owner != pid, owner > 1,
              !ancestry(pid).contains(owner), let app = identify(owner) else {
            return Parties(process)
        }
        return Parties(app: app, process: process)
    }

    /// `knownApps`: families of apps you have used (Gate.remember). A
    /// process counts as started by you when one of its ancestors is such
    /// an app (Terminal for `git pull`, Xcode for a build) — not when only
    /// launchd is above it, which is how a LaunchAgent, the classic malware
    /// foothold, starts.
    ///
    /// `awaySince`: when the person left, if they have. Then the work must
    /// already have been running: the process itself or one of its parents
    /// below the app (Terminal itself does not count, it is always older).
    /// So `brew install` left running keeps going while the curl it starts
    /// for each package is new (measured in the VM, 2026-12-15: the old rule,
    /// the process itself, refused it). A script a LaunchAgent has Terminal
    /// run while nobody is there (`open -a Terminal x.command`) gets a new
    /// shell, all of it started after you left (review, 2026-12-15).
    /// BYPASS: a program the user has let control Terminal (macOS's
    /// Automation permission) can type into a shell that is already open.
    public static func program(
        pid: pid_t,
        knownApps: Set<String>,
        awaySince: Date? = nil,
        signer: (pid_t) -> Signer? = CodeIdentity.signer(pid:),
        ancestry: (pid_t) -> [pid_t] = { ProcessFacts.ancestry(of: $0) },
        startTime: (pid_t) -> Date? = ProcessFacts.startTime(of:),
        path: (pid_t) -> String? = ProcessFacts.path(of:)
    ) -> Program? {
        guard let own = signer(pid) else { return nil }
        let isSystemService = isSystemService(own, path: path(pid))
        let chain = ancestry(pid)   // pid first, then its parent, and so on
        let app = chain.dropFirst().firstIndex { ancestor in
            // isVouched as well as the list: the list is a file, and an
            // unsigned entry in it (damage, an older version) must not count.
            guard let ancestorSigner = signer(ancestor), ancestorSigner.isVouched else { return false }
            return knownApps.contains(ancestorSigner.family)
        }
        var startedByUser = app != nil
        if let app, let awaySince {
            let work = chain[chain.startIndex..<app]
            // Unknown start time: not provably yours.
            startedByUser = work.contains { startTime($0).map { $0 < awaySince } ?? false }
        }
        return Program(signer: own, startedByUser: startedByUser, isSystemService: isSystemService)
    }

    /// Apple-signed and in a sealed system folder. Both: the path alone is
    /// only where the process says it was loaded from.
    static func isSystemService(_ signer: Signer, path: String?) -> Bool {
        guard case .apple = signer, let path else { return false }
        return Gate.systemServiceFolders.contains { path.hasPrefix($0) }
    }
}

/// The apps you have brought to the front, remembered so they may sync in
/// the background (R5). Root-owned: a program that could add itself here
/// would be giving itself the internet.
public struct KnownApps: Codable, Equatable, Sendable {
    public var families: Set<String> = []

    public init(families: Set<String> = []) { self.families = families }

    public static func load(from path: String = InstallPaths.knownApps) -> KnownApps {
        guard let data = FileManager.default.contents(atPath: path),
              let known = try? JSONDecoder().decode(KnownApps.self, from: data) else {
            return KnownApps()   // forgetting is safe: an app is learned again when used
        }
        return known
    }

    public func save(to path: String = InstallPaths.knownApps) throws {
        // 0600: which apps this Mac's people use is nobody else's business,
        // and only the daemon reads it.
        try AtomicFile.writeJSON(self, to: path, mode: 0o600)
    }
}

/// One connection, as pf sees it: this Mac's address and port, the
/// server's address and port.
public struct OpenConnection: Hashable, Sendable {
    public let transport: SocketEntry.Transport
    public let localAddress: String
    public let localPort: Int
    public let remoteAddress: String
    public let remotePort: Int

    public init(_ attempt: BlockedAttempt) {
        transport = attempt.transport
        localAddress = attempt.localAddress
        localPort = attempt.localPort
        remoteAddress = attempt.remoteAddress
        remotePort = attempt.remotePort
    }
}

/// Lets single connections through pf for the programs the gate allows.
public protocol AwayRules: Sendable {
    /// Replace every connection rule with these (PfRuleset.connectionRule).
    func loadConnections(_ rules: [String]) throws
}

public final class AwayOpener: @unchecked Sendable {
    /// How long a connection's rule stays. Long enough for the kernel's
    /// retries of a dropped first packet (about 1, 3, 7 and 15 s later);
    /// the connection itself outlives its rule, since pf keeps its state.
    public static let holdSeconds = 30.0
    /// A cap on rules, so a flood of attempts cannot grow pf's sub-ruleset
    /// without bound. Oldest go first.
    public static let maximumOpen = 512
    /// At most this many machine-wide socket scans a second: anyone can send
    /// blocked packets, and each scan costs CPU.
    public static let scansPerSecond = 5.0

    public struct Outcome: Equatable, Sendable {
        public let attempt: BlockedAttempt
        public let verdict: GateVerdict?   // nil: no owner found (process gone)
        /// Who it was judged as, and the process that asked: for the menu's
        /// "Stopped recently" (StoppedPrograms). nil with no owner found.
        public let parties: Parties?
        public let pid: pid_t?

        public init(attempt: BlockedAttempt, verdict: GateVerdict?, parties: Parties? = nil, pid: pid_t? = nil) {
            self.attempt = attempt
            self.verdict = verdict
            self.parties = parties
            self.pid = pid
        }
    }

    private let rules: AwayRules
    private let lock = NSLock()
    private var opened: [OpenConnection: Date] = [:]
    private var lastScan: Date?
    /// pf refused the last load: try again at the next expiry.
    private var stale = false

    public init(rules: AwayRules) { self.rules = rules }

    /// Decide a batch of attempts with one socket scan. `scan` and
    /// `attribute` are injected so tests need no root.
    /// `watching`: the watch week. pf already let these through; they are
    /// only judged, so the menu can say what would have been stopped, and
    /// nothing is opened.
    public func handle(
        _ attempts: [BlockedAttempt],
        context: GateContext,
        watching: Bool = false,
        now: Date = Date(),
        scan: () -> [SocketEntry] = SocketScanner.all,
        attribute: (pid_t) -> Parties?
    ) -> [Outcome] {
        let fresh = Array(Set(attempts)).filter { !isOpen(OpenConnection($0)) }
        guard !fresh.isEmpty, takeScanSlot(now) else { return [] }
        let sockets = scan()

        var outcomes: [Outcome] = []
        var allowed: [OpenConnection] = []
        for attempt in fresh {
            guard let pid = SocketScanner.owner(
                transport: attempt.transport, localPort: attempt.localPort,
                remoteAddress: attempt.remoteAddress, remotePort: attempt.remotePort, in: sockets
            ), let parties = attribute(pid) else {
                outcomes.append(Outcome(attempt: attempt, verdict: nil))
                continue
            }
            let flow = Flow(app: parties.app, process: parties.process,
                            destination: Destination.of(attempt.remoteAddress))
            let verdict = Gate.decide(flow, context)
            outcomes.append(Outcome(attempt: attempt, verdict: verdict, parties: parties, pid: pid))
            if verdict.allowed && !watching { allowed.append(OpenConnection(attempt)) }
        }
        if !allowed.isEmpty {
            lock.lock()
            allowed.forEach { opened[$0] = now }
            lock.unlock()
            expire(now: now, force: true)   // keeps the cap, and loads the rules
        }
        return outcomes
    }

    /// Drop rules whose time has passed, keep within the cap, and load the
    /// result into pf if anything changed (or the last load failed).
    public func expire(now: Date = Date(), force: Bool = false) {
        lock.lock()
        var gone = opened.filter { now.secondsForExpiry(since: $0.value) >= Self.holdSeconds }.map(\.key)
        let overflow = opened.count - gone.count - Self.maximumOpen
        if overflow > 0 {
            gone += opened.filter { !gone.contains($0.key) }
                .sorted { $0.value < $1.value }.prefix(overflow).map(\.key)
        }
        gone.forEach { opened[$0] = nil }
        let mustLoad = force || stale || !gone.isEmpty
        lock.unlock()
        if mustLoad { load() }
    }

    /// Every rule goes when the gate turns off. Called often; costs nothing
    /// when there are none.
    public func closeAll() {
        lock.lock(); let had = !opened.isEmpty; opened = [:]; lock.unlock()
        if had { load() }
    }

    /// No rules, whatever this process remembers: at startup (a previous run's rules
    /// would otherwise stay with no expiry) and when it turns on.
    public func reset() {
        lock.lock(); opened = [:]; lock.unlock()
        load()
    }

    /// Load the current rules again: after the main ruleset is reloaded,
    /// in case that emptied ours.
    public func reassert() { load() }

    private func load() {
        lock.lock()
        let text = opened.keys.map(PfRuleset.connectionRule).sorted()
        lock.unlock()
        let failed = (try? rules.loadConnections(text)) == nil
        lock.lock(); stale = failed; lock.unlock()
    }

    private func isOpen(_ connection: OpenConnection) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return opened[connection] != nil
    }

    /// Whether `handle` may scan now. The daemon asks first and leaves the
    /// attempts queued if not: dropping them would make a connection miss
    /// the kernel's first retry (1 s) and wait for the next (3 s).
    public func scanSlotFree(now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return lastScan.map { now.secondsForExpiry(since: $0) >= 1 / Self.scansPerSecond } ?? true
    }

    private func takeScanSlot(_ now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let lastScan, now.secondsForExpiry(since: lastScan) < 1 / Self.scansPerSecond { return false }
        lastScan = now
        return true
    }
}
