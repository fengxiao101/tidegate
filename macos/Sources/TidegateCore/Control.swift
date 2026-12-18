// Control — how the menu bar app talks to the root daemon (docs/08 §8.1).
//
// XPC is Apple's process-to-process messaging. The daemon listens on a Mach
// service name that only launchd, for a root job, can register, so the app
// knows it reached the real daemon. The daemon accepts a caller only if:
//   - its code signature meets the requirement pinned at setup: for an
//     ad-hoc app that is its exact code hash, so a modified app is refused;
//   - it runs as the user at the screen (the console user).
//
// This replaces the request file in ~/Library that any program running as
// the user could write (docs/09, M1). Every state change is root's.

import Foundation
import SystemConfiguration

/// The daemon's side of the conversation. Replies carry nil on success, or
/// a sentence for the menu.
@objc public protocol TidegateControl {
    func setGate(_ on: Bool, reply: @escaping @Sendable (String?) -> Void)
    func trustCurrentNetwork(_ trust: Bool, reply: @escaping @Sendable (String?) -> Void)
    /// Strict: closed even while you are here, servers opened on demand.
    func setStrict(_ on: Bool, reply: @escaping @Sendable (String?) -> Void)
    /// endsAt: seconds since 1970, or 0 for "until resumed". `id` lets the
    /// menu match the daemon's confirmation in the status file.
    func setQuickPause(_ paused: Bool, endsAt: Double, id: String,
                       reply: @escaping @Sendable (String?) -> Void)
    /// The screen as the app sees it, plus the frontmost app's pid. The
    /// daemon identifies that pid itself rather than trust a name.
    func report(
        screenLocked: Bool, displayAsleep: Bool, microphoneOrCamera: Bool,
        frontmostPID: Int32, reply: @escaping @Sendable (String?) -> Void
    )
    /// One day's traffic report (AuditReport as JSON), or nil and a
    /// sentence. `day` is yyyy-MM-dd; anything else is refused.
    func auditReport(day: String, reply: @escaping @Sendable (Data?, String?) -> Void)
    /// "Allow remote access": SSH and Screen Sharing in from anywhere.
    func setRemoteAccess(_ on: Bool, reply: @escaping @Sendable (String?) -> Void)
    /// The watch week (docs/08 §6.7): on starts a new one, off ends it now.
    func setWatching(_ on: Bool, reply: @escaping @Sendable (String?) -> Void)
    /// "Stopped recently": [StoppedProgram] as JSON, newest first.
    func stoppedPrograms(reply: @escaping @Sendable (Data?, String?) -> Void)
    /// Let a listed, signed program through from now on: it joins the apps
    /// you use. `family` must be on the daemon's own list.
    func allowProgram(_ family: String, reply: @escaping @Sendable (String?) -> Void)
    /// Take a program off the list. It stays blocked.
    func dismissProgram(_ family: String, reply: @escaping @Sendable (String?) -> Void)
}

public enum ControlChannel {
    public static let machService = "app.tidegate.control"

    static var interface: NSXPCInterface { NSXPCInterface(with: TidegateControl.self) }

    /// The pinned requirement, written by setup from the installed app's
    /// designated requirement (`codesign -d -r-`). nil means none pinned,
    /// and then no caller is accepted: fail closed.
    public static func pinnedRequirement(path: String = InstallPaths.appRequirement) -> String? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let requirement = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Check it parses: a bad pin must refuse everyone, not crash.
        guard !requirement.isEmpty, CodeIdentity.requirement(requirement) != nil else { return nil }
        return requirement
    }

    /// The requirement when no app is pinned: the code-signing language's
    /// own "nothing satisfies this". Not an identifier nobody would pick:
    /// an ad-hoc program can sign itself with any identifier, and one signed
    /// "none" met the old `identifier "none" and !anchor apple` (measured).
    public static let refuseEveryone = "never"

    /// Whether `uid` is an administrator (group admin, gid 80): the people
    /// who could switch Tidegate off with sudo anyway.
    public static func isAdministrator(_ uid: uid_t) -> Bool {
        guard let account = getpwuid(uid) else { return false }
        var count: Int32 = 64
        var groups = [Int32](repeating: 0, count: Int(count))
        guard getgrouplist(account.pointee.pw_name, Int32(bitPattern: account.pointee.pw_gid),
                           &groups, &count) != -1 else { return false }
        return groups.prefix(Int(count)).contains(80)
    }

    /// uid of the user at the screen, or nil at the login window.
    public static func consoleUser() -> uid_t? {
        var uid: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil else { return nil }
        return uid
    }
}

/// Accepts connections for the daemon. The handler does the work.
public final class ControlListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener: NSXPCListener
    private let handler: TidegateControl
    private let consoleUser: () -> uid_t?

    /// `listener` is injectable so tests can use an anonymous one.
    public init(
        listener: NSXPCListener = NSXPCListener(machServiceName: ControlChannel.machService),
        handler: TidegateControl,
        requirement: String?,
        consoleUser: @escaping () -> uid_t? = ControlChannel.consoleUser
    ) {
        self.listener = listener
        self.handler = handler
        self.consoleUser = consoleUser
        super.init()
        // With no pin, a requirement nothing meets. The daemon does not even
        // listen then; this is the second line.
        listener.setConnectionCodeSigningRequirement(requirement ?? ControlChannel.refuseEveryone)
        listener.delegate = self
    }

    public func resume() { listener.resume() }

    public var endpoint: NSXPCListenerEndpoint { listener.endpoint }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The code-signing check has already run (setConnectionCodeSigning-
        // Requirement); this adds "the user at the screen", so another
        // account's session cannot drive this one's gate.
        guard let user = consoleUser(), connection.effectiveUserIdentifier == user else { return false }
        connection.exportedInterface = ControlChannel.interface
        connection.exportedObject = handler
        connection.resume()
        return true
    }
}

/// The app's side: one connection, rebuilt if the daemon restarts.
public final class ControlClient: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private let makeConnection: () -> NSXPCConnection

    public init(makeConnection: @escaping () -> NSXPCConnection = {
        NSXPCConnection(machServiceName: ControlChannel.machService, options: .privileged)
    }) {
        self.makeConnection = makeConnection
    }

    /// Run `call` on the daemon. A refused or broken connection answers
    /// with a sentence, never silence: the menu must not look as if it
    /// worked.
    /// `unreachable` runs only when the connection itself failed (the
    /// service refused this app's signature, or is not running), not when
    /// the service answered with a refusal: only then is pairing the cure.
    public func send(_ call: @escaping (TidegateControl, @escaping @Sendable (String?) -> Void) -> Void,
                     reply: @escaping @Sendable (String?) -> Void,
                     unreachable: @escaping @Sendable () -> Void = {}) {
        guard let control = daemon(onFailure: { reply($0); unreachable() }) else { return }
        call(control, reply)
    }

    /// "Stopped recently", decoded; or nil and a sentence. `unreachable` as
    /// for `send`: this is the first call a freshly updated app makes.
    public func stoppedPrograms(reply: @escaping @Sendable ([StoppedProgram]?, String?) -> Void,
                                unreachable: @escaping @Sendable () -> Void = {}) {
        fetch("list", { $0.stoppedPrograms(reply: $1) },
              decode: { try ReportJSON.decoder().decode([StoppedProgram].self, from: $0) },
              reply: reply, unreachable: unreachable)
    }

    /// One day's report, decoded; or nil and a sentence.
    public func auditReport(day: String, reply: @escaping @Sendable (AuditReport?, String?) -> Void) {
        fetch("report", { $0.auditReport(day: day, reply: $1) }, decode: AuditReport.decode, reply: reply)
    }

    /// One request answered with JSON. Unreadable is a failure with a
    /// sentence, like an unreachable service: never an empty answer.
    private func fetch<Value>(_ what: String,
                              _ call: (TidegateControl, @escaping @Sendable (Data?, String?) -> Void) -> Void,
                              decode: @escaping @Sendable (Data) throws -> Value,
                              reply: @escaping @Sendable (Value?, String?) -> Void,
                              unreachable: @escaping @Sendable () -> Void = {}) {
        guard let control = daemon(onFailure: { reply(nil, $0); unreachable() }) else { return }
        call(control) { data, message in
            guard let data, let value = try? decode(data) else {
                return reply(nil, message ?? "Tidegate's background service sent an unreadable \(what).")
            }
            reply(value, nil)
        }
    }

    private func daemon(onFailure: @escaping @Sendable (String) -> Void) -> TidegateControl? {
        let proxy = current().remoteObjectProxyWithErrorHandler { error in
            onFailure("Tidegate's background service did not accept the request: \(error.localizedDescription)")
        }
        guard let control = proxy as? TidegateControl else {
            onFailure("Tidegate's background service is not reachable.")
            return nil
        }
        return control
    }

    private func current() -> NSXPCConnection {
        lock.lock(); defer { lock.unlock() }
        if let connection { return connection }
        let fresh = makeConnection()
        fresh.remoteObjectInterface = ControlChannel.interface
        fresh.invalidationHandler = { [weak self] in
            self?.lock.lock(); self?.connection = nil; self?.lock.unlock()
        }
        fresh.resume()
        connection = fresh
        return fresh
    }
}

/// Who is calling, checked on every request, not only when the connection
/// opened: after a fast user switch the other account's app keeps its
/// connection, and must not keep driving this session's gate.
public struct Caller: Sendable {
    public var atScreen: Bool
    /// May weaken protection (off, trust a network, Strict off) and read the
    /// traffic history, which covers every account on this Mac.
    public var isAdministrator: Bool

    public init(atScreen: Bool, isAdministrator: Bool) {
        self.atScreen = atScreen
        self.isAdministrator = isAdministrator
    }

    /// The XPC caller of the request being handled. Outside XPC there is
    /// none, and nothing is allowed.
    @Sendable public static func current() -> Caller {
        guard let uid = NSXPCConnection.current()?.effectiveUserIdentifier else {
            return Caller(atScreen: false, isAdministrator: false)
        }
        return Caller(atScreen: uid == ControlChannel.consoleUser(),
                      isAdministrator: ControlChannel.isAdministrator(uid))
    }
}

/// The daemon's handling of control requests. Root-owned files only; every
/// change wakes the enforcement loop so it applies within a second.
public final class ControlHandler: NSObject, TidegateControl, @unchecked Sendable {
    public struct Paths: Sendable {
        public var gateSettings = InstallPaths.gateSettings
        public var quickPause = InstallPaths.quickPause
        public var knownApps = InstallPaths.knownApps
        public var stoppedPrograms = InstallPaths.stoppedPrograms
        public init() {}
    }

    private let paths: Paths
    private let wake: @Sendable () -> Void
    private let network: @Sendable () -> NetworkFingerprint?
    private let signer: @Sendable (pid_t) -> Signer?
    private let reports: @Sendable (String) -> AuditReport?
    private let lock = NSLock()
    private var latest: UserState?
    private var latestFrontmost: (signer: Signer, at: Date)?
    /// When the current frontmost app came to the front, for learning.
    private var inFrontSince: (family: String, at: Date)?
    private let idleSeconds: @Sendable () -> Double?
    private let caller: @Sendable () -> Caller
    private var known: KnownApps
    /// What the gate stopped lately; the daemon adds, the menu reads and
    /// allows (StoppedPrograms.swift).
    public let stopped: StoppedPrograms
    private let now: @Sendable () -> Date

    public init(
        paths: Paths = Paths(),
        wake: @escaping @Sendable () -> Void,
        network: @escaping @Sendable () -> NetworkFingerprint? = NetworkIdentity.current,
        signer: @escaping @Sendable (pid_t) -> Signer? = CodeIdentity.signer(pid:),
        reports: @escaping @Sendable (String) -> AuditReport? = { _ in nil },
        idleSeconds: @escaping @Sendable () -> Double? = PresenceSensor.idleSeconds,
        caller: @escaping @Sendable () -> Caller = Caller.current,
        stopped: StoppedPrograms? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.stopped = stopped ?? StoppedPrograms(path: paths.stoppedPrograms)
        self.now = now
        self.idleSeconds = idleSeconds
        self.caller = caller
        self.paths = paths
        self.wake = wake
        self.network = network
        self.signer = signer
        self.reports = reports
        self.known = KnownApps.load(from: paths.knownApps)
    }

    /// The app's last report, for the gate controller.
    public var userState: UserState? { lock.lock(); defer { lock.unlock() }; return latest }

    public var knownApps: Set<String> { lock.lock(); defer { lock.unlock() }; return known.families }

    /// The app in front, as last reported, if the report is fresh. Strict
    /// mode opens servers for it; a stale one (app quit) opens nothing.
    public func frontmost(now: Date = Date()) -> Signer? {
        lock.lock(); defer { lock.unlock() }
        guard let latestFrontmost, now.secondsForExpiry(since: latestFrontmost.at) < UserState.staleAfterSeconds
        else { return nil }
        return latestFrontmost.signer
    }

    /// nil if the caller may do this; else the sentence for the menu.
    /// `weakens`: turns protection down, which needs an administrator.
    private func refusal(weakens: Bool) -> String? {
        let who = caller()
        guard who.atScreen else { return "Only the person at the screen can change Tidegate." }
        guard !weakens || who.isAdministrator else {
            return "Only an administrator of this Mac can do that."
        }
        return nil
    }

    public func setStrict(_ on: Bool, reply: @escaping @Sendable (String?) -> Void) {
        if let refusal = refusal(weakens: !on) { return reply(refusal) }
        changeSettings(reply) { $0.strictWhilePresent = on }
    }

    public func setGate(_ on: Bool, reply: @escaping @Sendable (String?) -> Void) {
        if let refusal = refusal(weakens: !on) { return reply(refusal) }
        let time = now()
        changeSettings(reply) { $0.setEnabled(on, now: time) }
    }

    public func setRemoteAccess(_ on: Bool, reply: @escaping @Sendable (String?) -> Void) {
        if let refusal = refusal(weakens: on) { return reply(refusal) }
        changeSettings(reply) { $0.remoteAccess = on }
    }

    /// Ending the watch early protects sooner: anyone at the screen. A new
    /// watch lets everything out for a week: administrators only.
    public func setWatching(_ on: Bool, reply: @escaping @Sendable (String?) -> Void) {
        if let refusal = refusal(weakens: on) { return reply(refusal) }
        let until = on ? now().addingTimeInterval(GateSettings.watchSeconds) : nil
        changeSettings(reply) { $0.watchUntil = until }
    }

    public func stoppedPrograms(reply: @escaping @Sendable (Data?, String?) -> Void) {
        if let refusal = refusal(weakens: false) { return reply(nil, refusal) }
        reply(try? ReportJSON.encoder().encode(stopped.list), nil)
    }

    /// The program is looked up on the daemon's own list: the menu names
    /// it, but cannot make anything allowable that the gate did not stop.
    public func allowProgram(_ family: String, reply: @escaping @Sendable (String?) -> Void) {
        if let refusal = refusal(weakens: true) { return reply(refusal) }
        guard let entry = stopped.entry(family: family) else {
            return reply("Tidegate has no record of stopping that program.")
        }
        // Both: `allowable` is from the record, the prefix from the family
        // itself, so a damaged file cannot allow unsigned code or Apple's
        // general tools (StoppedPrograms.swift says why).
        guard entry.allowable, entry.family.hasPrefix("team:") else {
            return reply("\(entry.name) is not an app from a known developer, so letting it through "
                         + "would let any program use it. Run it from Terminal while you are here instead.")
        }
        // Saved first, kept second: an allow that did not reach the disk
        // must not be in force either.
        lock.lock()
        var next = known
        next.families.insert(entry.family)
        let saved = Result { try next.save(to: paths.knownApps) }
        if case .success = saved { known = next }
        lock.unlock()
        if case .failure(let error) = saved { return reply("Could not save the allowed app: \(error)") }
        stopped.remove(family: family)
        wake()
        reply(nil)
    }

    public func dismissProgram(_ family: String, reply: @escaping @Sendable (String?) -> Void) {
        if let refusal = refusal(weakens: false) { return reply(refusal) }
        stopped.remove(family: family)
        reply(nil)
    }

    public func trustCurrentNetwork(_ trust: Bool, reply: @escaping @Sendable (String?) -> Void) {
        if let refusal = refusal(weakens: trust) { return reply(refusal) }
        guard let network = network() else {
            return reply("This Mac is not on a network Tidegate can recognise.")
        }
        changeSettings(reply) { $0.setTrust(trust, for: network) }
    }

    public func setQuickPause(_ paused: Bool, endsAt: Double, id: String,
                              reply: @escaping @Sendable (String?) -> Void) {
        // Pausing and resuming your own pause: anyone at the screen.
        if let refusal = refusal(weakens: false) { return reply(refusal) }
        let request = QuickPauseRequest(
            paused: paused,
            endsAt: endsAt > 0 ? Date(timeIntervalSince1970: endsAt) : nil,
            id: UUID(uuidString: id) ?? UUID()
        )
        do {
            try request.write(to: paths.quickPause)
            wake()
            reply(nil)
        } catch {
            reply("Could not save the pause: \(error)")
        }
    }

    /// An app is learned as "one you use" (R5: it may sync while you are
    /// away) only after this long in front with your input during it. Any
    /// program can make itself frontmost for an instant, windowless; this
    /// makes it need you to type or move the mouse while it is there.
    public static let learnAfterSeconds = 5.0

    public func report(screenLocked: Bool, displayAsleep: Bool, microphoneOrCamera: Bool,
                       frontmostPID: Int32, reply: @escaping @Sendable (String?) -> Void) {
        report(screenLocked: screenLocked, displayAsleep: displayAsleep, microphoneOrCamera: microphoneOrCamera,
               frontmostPID: frontmostPID, now: Date(), reply: reply)
    }

    func report(screenLocked: Bool, displayAsleep: Bool, microphoneOrCamera: Bool,
                frontmostPID: Int32, now: Date, reply: @escaping @Sendable (String?) -> Void) {
        // Another account's app (fast user switching) must not speak for this
        // session: a stale "unlocked" from it would hold the gate open.
        if let refusal = refusal(weakens: false) { return reply(refusal) }
        // The frontmost app is identified here, from its pid, by its code
        // signature: the app could be told a name, but not this.
        let frontmost = frontmostPID > 0 ? signer(frontmostPID) : nil
        let idle = idleSeconds()
        lock.lock()
        let changed = latest.map {
            $0.screenLocked != screenLocked || $0.displayAsleep != displayAsleep
                || $0.microphoneOrCamera != microphoneOrCamera
        } ?? true
        latest = UserState(screenLocked: screenLocked, displayAsleep: displayAsleep,
                           microphoneOrCamera: microphoneOrCamera, reportedAt: now)
        latestFrontmost = frontmost.map { ($0, now) }
        if inFrontSince?.family != frontmost?.family {
            inFrontSince = frontmost.map { ($0.family, now) }
        }
        var learned = false
        if let frontmost, let since = inFrontSince?.at {
            let inFront = now.timeIntervalSince(since)
            // Input after it came to the front: idle time shorter than that.
            let usedWhileInFront = idle.map { $0 < inFront } ?? false
            // Behind a locked or sleeping screen nobody is choosing apps:
            // `open -a` from a script would otherwise teach it one.
            let screenInUse = !screenLocked && !displayAsleep
            if inFront >= Self.learnAfterSeconds && usedWhileInFront && screenInUse {
                let before = known.families.count
                Gate.remember(frontmost, in: &known.families)
                learned = known.families.count != before
            }
        }
        let snapshot = known
        lock.unlock()
        if learned { try? snapshot.save(to: paths.knownApps) }
        if changed { wake() }
        reply(nil)
    }

    public func auditReport(day: String, reply: @escaping @Sendable (Data?, String?) -> Void) {
        // The day becomes a file name: check it here as well as where the
        // file is opened, so no caller can walk out of the traffic folder.
        guard AuditReport.isDayName(day) else { return reply(nil, "Not a day: \(day)") }
        // The record covers every account on this Mac: a browsing history.
        if let refusal = refusal(weakens: true) { return reply(nil, refusal) }
        // Built off the connection's queue: a full day takes about a second,
        // and the menu's heartbeat and on/off would wait behind it.
        let reports = self.reports
        DispatchQueue.global(qos: .utility).async {
            guard let report = reports(day) else {
                return reply(nil, "Tidegate recorded nothing on \(day).")
            }
            reply(try? ReportJSON.encoder().encode(report), nil)
        }
    }

    private func changeSettings(_ reply: @Sendable (String?) -> Void,
                                _ change: (inout GateSettings) -> Void) {
        var settings = GateSettings.load(from: paths.gateSettings)
        change(&settings)
        do {
            try settings.save(to: paths.gateSettings)
            wake()
            reply(nil)
        } catch {
            reply("Could not save the setting: \(error)")
        }
    }
}
