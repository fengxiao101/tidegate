// Daemon — `tidegatectl run` and `watchdog`: the root service launchd keeps
// running. It applies the schedule every tick, runs the on-demand gate
// (GateController, ten times a second), reads pf's log for the gate's
// openings and the daily report, and answers the menu app over XPC.
//
// Moved out of main.swift, which keeps the commands a person types.

import Darwin
import Foundation
import TidegateCore

/// Timestamped so launchd's log is readable. No logging framework: this
/// writes to stdout and launchd captures it, which is all a daemon needs.
func log(_ message: String) {
    print("\(stamp(Date()))  \(message)")
    // Line-buffered when piped to a file, so a crash doesn't lose the last
    // thing we said before it.
    fflush(stdout)
}

/// A time as the log writes it; "nil" for none.
func stamp(_ date: Date?) -> String {
    date.map { ISO8601DateFormatter().string(from: $0) } ?? "nil"
}

/// The A10 attribution trace (docs/09): on while its flag file exists, so
/// a VM run can turn it on without restarting the service.
var debuggingAttribution: Bool {
    FileManager.default.fileExists(atPath: InstallPaths.debugAttribution)
}

/// Is this machine set up to enforce? Decides what a missing policy means.
///
/// The installed path, plus a pf.conf that references our anchor, says someone
/// installed this and it was working. A policy that then goes missing means
/// block everything (MacAgent.failClosed says why).
///
/// A path somebody typed is a different thing entirely. Blocking a machine
/// because of a typo on a command line would be its own disaster, so there we
/// refuse to start and say why.
func isConfiguredToEnforce(_ options: Options) -> Bool {
    guard options.policyPath == InstallPaths.policy else { return false }
    return (try? Pfctl().configReferencesAnchor()) == true
}

/// One enforcement tick, logged only when something changed.
/// Returns the state string so the caller can tell change from repetition.
struct TickResult {
    let state: String
    let applied: Applied?
}

func tick(
    _ agent: MacAgent,
    at instant: Date = Date(),
    commit: Bool,
    quickPause: QuickPauseRequest? = nil,
    gate: Bool = GateSettings.load().enabled
) -> TickResult {
    do {
        let active = quickPause?.isActive(at: instant) ?? false
        let applied = try agent.apply(
            at: instant,
            commit: commit,
            quickPause: active,
            gate: gate,
            requestNote: active ? "Quick pause requested from the menu bar." : nil
        )
        // Always logged, never deduplicated: a repair means something on this
        // machine is removing our enforcement, and how often it happens is the
        // interesting part.
        if let note = applied.repaired { log("REPAIRED  \(note)") }
        // Louder than REPAIRED: that one means a reference was missing, this
        // one means the rules themselves were gone. Also in the ledger, so
        // deleting this log does not erase it.
        if let note = applied.tampered { log("TAMPERED  \(note)") }
        var state = applied.mode.rawValue
        // Part of the state, not an aside: if this line said only "allow" we
        // could not tell an open hour from a spent emergency when reading the
        // log later.
        if let note = applied.unlockNote { state += " — \(note)" }
        if let reason = applied.panickedWith { state = "FAILED CLOSED (\(reason))" }
        if let reason = applied.notEnforcing { state += " — NOT ENFORCING: \(reason)" }
        return TickResult(state: state, applied: applied)
    } catch {
        return TickResult(state: "ERROR  tick failed: \(error)", applied: nil)
    }
}

/// With the daemon down nobody tracks presence, and an empty gate table
/// would leave the internet closed while you are at the Mac (docs/09, M6).
/// So the watchdog opens it: still on for incoming (nothing connects in), no
/// longer closing when you leave. The menu shows the service not responding.
func degradeGate() {
    let pf = Pfctl()
    let settings = GateSettings.load()
    var state = GateController.State()
    state.enabled = true
    state.open = true
    state.trustedNetwork = settings.trusts(NetworkIdentity.current())
    state.resolvers = GateController.State.resolverTable(NetworkIdentity.resolvers())
    state.remoteAccess = settings.remoteAccess
    state.dhcpServers = NetworkIdentity.dhcpServers()
    state.virtualMachines = NetworkIdentity.virtualMachineNetworks()
    do {
        for table in state.tables { try pf.fill(table.name, with: table.addresses) }
        log("WATCHDOG  gate held open: the daemon that tracks presence is not running; incoming stays blocked")
    } catch {
        log("WATCHDOG  could not open the gate's table (\(error)): the internet may be closed until the daemon returns")
    }
}

/// Whether the menu's pause is on, for commands that load or check rules by
/// hand. The daemon is told the path; these find it in its plist.
func quickPauseInForce(_ options: Options, at instant: Date = Date()) -> Bool {
    var located = options
    located.quickPausePath = options.quickPausePath ?? InstallPaths.installedQuickPause()
    return RequestReader(located).read().request?.isActive(at: instant) ?? false
}

/// Reads the menu's request without letting it stall enforcement.
///
/// The file is root's now (/var/db/tidegate), but `--quick-pause` can name
/// any path, and a path on a network share whose server never answers would
/// freeze the root daemon on an ordinary read. So the read runs off the loop
/// with a deadline, and at most one can be stuck at once.
/// An unreadable request keeps the last good one, so damaging the file
/// cannot lift a pause.
final class RequestReader: @unchecked Sendable {
    static let timeoutSeconds = 2.0  // a local file read takes microseconds

    private let path: String?
    private let lock = NSLock()
    private var stuck = false
    private var lastGood: QuickPauseRequest?

    init(_ options: Options) { path = options.quickPausePath }

    func read() -> (request: QuickPauseRequest?, error: String?) {
        guard let path else { return (nil, nil) }
        lock.lock()
        let previousStillStuck = stuck
        if !previousStillStuck { stuck = true }
        let fallback = lastGood
        lock.unlock()
        guard !previousStillStuck else {
            return (fallback, "the previous read of \(path) has not returned")
        }

        let done = DispatchSemaphore(value: 0)
        let result = ReadResult()
        DispatchQueue.global().async {
            result.set(Result { try QuickPauseRequest.read(from: path) })
            self.lock.lock(); self.stuck = false; self.lock.unlock()
            done.signal()
        }
        guard done.wait(timeout: .now() + Self.timeoutSeconds) == .success,
              let outcome = result.get() else {
            return (fallback, "reading \(path) took longer than \(Self.timeoutSeconds) s")
        }
        switch outcome {
        case .success(let request):
            lock.lock(); lastGood = request; lock.unlock()
            return (request, nil)
        case .failure(let error):
            return (fallback, "\(error)")
        }
    }

    private final class ReadResult: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<QuickPauseRequest?, Error>?
        func set(_ value: Result<QuickPauseRequest?, Error>) { lock.lock(); self.value = value; lock.unlock() }
        func get() -> Result<QuickPauseRequest?, Error>? { lock.lock(); defer { lock.unlock() }; return value }
    }
}

/// The menu bar app's only source of truth. Committed runs only: a dry run
/// as root would overwrite the live daemon's status with one that applied
/// nothing.
func recordServiceStatus(
    applied: Applied?,
    summary: String,
    request: (request: QuickPauseRequest?, error: String?),
    gate: GateController.State,
    blockedUnknown: Int
) {
    let status = ServiceStatus.after(
        tick: applied,
        tickSummary: summary,
        request: request.request,
        requestError: request.error,
        gate: ServiceStatus.GateReport(
            open: gate.open, trustedNetwork: gate.trustedNetwork, blockedUnknown: blockedUnknown
        )
    )
    do {
        try status.write()
    } catch {
        log("WARNING  could not write menu bar status: \(error)")
    }
}

/// Blocked attempts heard by the BPF thread, waiting for the gate's timer:
/// a burst of retries becomes one socket scan.
final class AttemptQueue: @unchecked Sendable {
    /// A flood of blocked packets must not grow memory: past this, newer
    /// attempts are dropped (their own retries come round again).
    static let capacity = 256
    private let lock = NSLock()
    private var pending: [BlockedAttempt] = []

    func add(_ attempt: BlockedAttempt) {
        lock.lock(); defer { lock.unlock() }
        if pending.count < Self.capacity { pending.append(attempt) }
    }

    func drain() -> [BlockedAttempt] {
        lock.lock(); defer { lock.unlock() }
        let taken = pending
        pending = []
        return taken
    }
}

/// Logs the gate's changes once each, not every 0.1 s.
final class GateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lastError: String?
    private var lastState: GateController.State?
    private var _blockedUnknown = 0

    /// Unknown programs refused while away, since the daemon started: the
    /// menu shows it, so the gate's work is visible without any prompt.
    var blockedUnknown: Int { lock.lock(); defer { lock.unlock() }; return _blockedUnknown }

    /// Lines a minute before the log only counts. A program sending blocked
    /// packets to thousands of addresses would otherwise fill the disk with
    /// "refused" lines (review, 2026-12-15); the report has the detail.
    static let linesPerMinute = 60
    private var minute = Date.distantPast
    private var linesThisMinute = 0
    private var unlogged = 0

    func record(_ outcomes: [AwayOpener.Outcome], present: Bool, awaySince: Date? = nil, now: Date = Date()) {
        // "strict" while you are here, "away" otherwise.
        let mode = present ? "strict" : "away"
        let debugging = debuggingAttribution
        for outcome in outcomes {
            if debugging { log("ATTRIB gate " + Self.attribution(outcome, awaySince: awaySince)) }
            guard let verdict = outcome.verdict else { continue }
            if !verdict.allowed { lock.lock(); _blockedUnknown += 1; lock.unlock() }
            guard mayLog(now) else { continue }
            let target = "\(outcome.attempt.remoteAddress):\(outcome.attempt.remotePort)"
            log("GATE  \(mode): \(verdict.allowed ? "opened" : "refused") \(target) (\(verdict.reason.rawValue))")
        }
    }

    /// The watch week's judging, under the same debug flag. VM runs 4 to 7
    /// never saw a would-have-stopped note, with no trace of why.
    func traceWatch(_ attempts: Int, _ outcomes: [AwayOpener.Outcome], awaySince: Date?) {
        guard debuggingAttribution else { return }
        log("ATTRIB watch \(attempts) passed connections, \(outcomes.count) judged")
        for outcome in outcomes { log("ATTRIB watch " + Self.attribution(outcome, awaySince: awaySince)) }
    }

    /// Who the gate judged an attempt as, for comparing with the report's
    /// label of the same connection (docs/09 A10).
    static func attribution(_ outcome: AwayOpener.Outcome, awaySince: Date?) -> String {
        let attempt = outcome.attempt
        func side(_ program: Program) -> String {
            "\(program.signer.family)[\(program.startedByUser ? "you" : "background")]"
        }
        let parties = outcome.parties.map { "app=\(side($0.app)) process=\(side($0.process))" } ?? "no owner"
        return "\(attempt.transport) :\(attempt.localPort) -> \(attempt.remoteAddress):\(attempt.remotePort) "
            + "pid=\(outcome.pid.map(String.init) ?? "none") \(parties) "
            + "verdict=\(outcome.verdict.map { "\($0.allowed ? "open" : "refuse") \($0.reason.rawValue)" } ?? "none") "
            + "awaySince=\(stamp(awaySince))"
    }

    private func mayLog(_ now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if now.timeIntervalSince(minute) >= 60 || now < minute {
            if unlogged > 0 { log("GATE  … and \(unlogged) more openings and refusals not logged") }
            minute = now
            linesThisMinute = 0
            unlogged = 0
        }
        linesThisMinute += 1
        if linesThisMinute > Self.linesPerMinute { unlogged += 1; return false }
        return true
    }

    /// True when what the menu should show has changed.
    func changed(error: String?, state: GateController.State) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let error, error != lastError { log("GATE  could not update pf: \(error)") }
        lastError = error
        guard state != lastState else { return false }
        if state.enabled {
            log("GATE  \(state.open ? "open" : "closed") (\(state.presence == .present ? "present" : "away"), "
                + "network \(state.trustedNetwork ? "trusted" : "not trusted"))"
                + (state.resolversUnknown ? "; this network's name servers are unknown, so name "
                    + "lookups may go to any server until they are" : ""))
        }
        let menuVisible = lastState.map {
            $0.open != state.open || $0.trustedNetwork != state.trustedNetwork || $0.enabled != state.enabled
        } ?? true
        lastState = state
        return menuVisible
    }
}

/// Whether pf is running the gate's rules (not a pause, schedule or panic
/// ruleset), and when the gate is switched on.
final class GateRulesLoaded: @unchecked Sendable {
    private let lock = NSLock()
    private var _loaded = false
    private var wasOn = false

    var loaded: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _loaded }
        set { lock.lock(); _loaded = newValue; lock.unlock() }
    }

    /// True once, when `on` goes from false to true.
    func turnedOn(_ on: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let turned = on && !wasOn
        wasOn = on
        return turned
    }
}

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func set() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

func runDaemon(_ options: Options) throws -> Int32 {
    guard options.commit != options.dryRun else {
        throw Failure(
            "run needs exactly one of --commit or --dry-run. Refusing to guess: "
            + "a daemon that is quietly not enforcing is worse than none."
        )
    }
    if options.commit {
        let problems = policyTrustProblems(options)
        guard problems.isEmpty else {
            throw Failure(
                "refusing to enforce a policy that only root should be able to "
                + "change: " + problems.map(\.description).joined(separator: "; ")
                + ". Editing it would lift a block with no password and no wait. "
                + "Install it with ops/install.sh, or chown root:wheel the file."
            )
        }
    }

    let wake = DispatchSemaphore(value: 0)
    let requests = RequestReader(options)
    let stop = StopFlag()
    // Default disposition off first, or the process dies before the source
    // ever sees the signal.
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let sources = [SIGTERM, SIGINT].map { number -> DispatchSourceSignal in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler {
            stop.set()
            wake.signal()
        }
        source.resume()
        return source
    }
    defer { sources.forEach { $0.cancel() } }

    // A click in the menu wakes the loop now instead of at the next tick.
    var listener: QuickPauseRequest.Listener?
    if options.quickPausePath != nil {
        listener = QuickPauseRequest.listen { wake.signal() }
        if listener == nil {
            log("WARNING  could not listen for menu clicks; they will wait for the next tick")
        }
    }
    defer { listener?.cancel() }

    // The on-demand gate (docs/08 §6.1): its own timer, because opening on a
    // key press cannot wait for the 30 s tick. A change in what it shows the
    // menu (open, closed, trusted) wakes the loop to rewrite the status.
    //
    // The menu talks to the daemon over XPC (Control.swift); a dry run is
    // not launchd's job, so it has no Mach service and no listener.
    // The daily traffic report (AuditReport.swift): pf logs each connection,
    // the collector finds its program, the recorder keeps the day.
    // A dry run records nothing: it changes no files.
    let recorder = TrafficRecorder()
    let traffic = TrafficCollector(recorder: recorder)
    defer { if options.commit { recorder.save() } }
    // A dry run keeps the list in memory: it changes no files.
    let stopped = StoppedPrograms(path: options.commit ? InstallPaths.stoppedPrograms : nil)
    let control = ControlHandler(wake: { wake.signal() },
                                 reports: { AuditReport.forDay($0, recorder: recorder) },
                                 stopped: stopped)
    var controlListener: ControlListener?
    if options.commit {
        // No pin, no listener: nobody can be checked against nothing.
        if let requirement = ControlChannel.pinnedRequirement() {
            controlListener = ControlListener(handler: control, requirement: requirement)
            controlListener?.resume()
        } else {
            log("CONTROL  no app is pinned (run Set Up, or tidegatectl pin-app): the menu cannot reach this service")
        }
    }
    defer { _ = controlListener }

    let pf = Pfctl(dryRun: !options.commit)
    let gate = GateController(sensors: LiveGateSensors(userState: { control.userState }), gate: pf)
    let away = AwayOpener(rules: pf)
    let attempts = AttemptQueue()
    // The watch week's connections made while away, judged but not held.
    let watched = AttemptQueue()
    let gateLog = GateLog()
    let gateRules = GateRulesLoaded()
    if options.commit {
        // A previous run's opened addresses would stay open with no expiry.
        away.reset()
        // While you are away, known apps get single servers (docs/08, level
        // 3), and the same log is the daily report's only source. If reading
        // it fails, try again: apps would wait until you are back, and the
        // report would go blank.
        Thread.detachNewThread {
            BlockedAttempts.createInterface()
            while true {
                do {
                    try BlockedAttempts.listen({ record in
                        if let attempt = record.blockedAttempt {
                            attempts.add(attempt)
                        } else if gate.state.watching, let attempt = record.watchedAttempt {
                            watched.add(attempt)
                        }
                        // Our anchor's records only: another program's logged
                        // rules are not this gate's traffic.
                        guard PfRuleset.isOurs(ruleset: record.ruleset) else { return }
                        // Presence, not "closed": Strict is closed while you are here.
                        traffic.add(record, away: gate.state.presence == .away)
                    }, dropped: { traffic.lost($0) })
                } catch {
                    log("GATE  cannot read pf's log (\(error)); retrying in 5 s. Until then apps you use "
                        + "wait until you are back, and the daily report has a gap")
                    Thread.sleep(forTimeInterval: 5)
                }
            }
        }
    }
    let retries = RetryFilter()
    let gateTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "tidegate.gate"))
    gateTimer.schedule(deadline: .now(), repeating: .milliseconds(Int(GateController.pollSeconds * 1000)))
    /// Judge a batch as the gate would now. Closed while present means
    /// strict mode: the app in front gets its servers too (docs/08 §6.5).
    func judge(_ batch: [BlockedAttempt], _ state: GateController.State, watching: Bool) -> [AwayOpener.Outcome] {
        let known = control.knownApps
        let context = GateContext(
            presence: state.presence,
            frontmost: state.presence == .present ? control.frontmost() : nil,
            knownApps: known, strictAway: GateSettings.load().strictAway
        )
        return away.handle(batch, context: context, watching: watching) { pid in
            ProcessAttribution.parties(pid: pid) {
                ProcessAttribution.program(pid: $0, knownApps: known, awaySince: state.awaySince)
            }
        }
    }
    gateTimer.setEventHandler {
        let error = gate.step()
        let state = gate.state
        if gateRules.turnedOn(state.enabled) { away.reset() }
        let judgingWatch = state.enabled && state.watching && state.presence == .away
        if state.enabled && !state.open && away.scanSlotFree() {
            let batch = attempts.drain()
            if !batch.isEmpty {
                // Each refused connection counted once, not once per retry.
                let outcomes = retries.firstTries(judge(batch, state, watching: false))
                traffic.gateOpened(outcomes)
                gateLog.record(outcomes, present: state.presence == .present, awaySince: state.awaySince)
                stopped.note(outcomes, wouldHave: false)
            }
        } else if judgingWatch && away.scanSlotFree() {
            let batch = watched.drain()
            if !batch.isEmpty {
                let outcomes = judge(batch, state, watching: true)
                gateLog.traceWatch(batch.count, outcomes, awaySince: state.awaySince)
                stopped.note(outcomes, wouldHave: true)
            }
        } else if !state.enabled || state.open {
            _ = attempts.drain()   // open or off: nothing was blocked for long
        }   // else: no scan slot yet; the attempts wait for the next one (0.2 s)
        if !judgingWatch { _ = watched.drain() }
        if !state.enabled { away.closeAll() }
        away.expire()
        if gateLog.changed(error: error, state: state) { wake.signal() }
    }
    gateTimer.resume()
    defer { gateTimer.cancel() }

    // Once a second: who made the connections pf logged (one socket scan),
    // and time on and closed for the report.
    let trafficTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "tidegate.traffic"))
    trafficTimer.schedule(deadline: .now() + 1, repeating: .seconds(1))
    trafficTimer.setEventHandler {
        guard options.commit else { return }
        let state = gate.state
        // Time "on" only while the gate's rules are what pf is running: a
        // pause or a schedule replaces them, and records nothing.
        recorder.tick(enabled: state.enabled && gateRules.loaded, open: state.open, at: Date())
        let known = control.knownApps
        // A10 debugging: the report's side of each label, beside the gate's.
        if debuggingAttribution {
            let suffix = " known=\(known.count) awaySince=\(stamp(state.awaySince))"
            traffic.trace = { line in log("ATTRIB report " + line + suffix) }
        } else {
            traffic.trace = nil
        }
        traffic.flush { ProgramLabel.of(pid: $0, knownApps: known, awaySince: state.awaySince) }
    }
    trafficTimer.resume()
    defer { trafficTimer.cancel() }

    /// Loaded once and never replaced. Re-reading the policy every tick would
    /// make editing the file a one-step unlock, so the only way to change it
    /// is to restart the daemon — which needs root.
    var agent: MacAgent?
    var lastState: String?
    var lastPolicyError: String?
    var hasAnnouncedStart = false
    /// Compared against a clock nobody can set, every tick. See ClockWatch.
    var lastClock = ClockWatch.reading()

    while true {
        let clock = ClockWatch.reading()
        if let complaint = ClockWatch.complaint(from: lastClock, to: clock) {
            log("CLOCK  \(complaint)")
        }
        lastClock = clock

        if agent == nil {
            do {
                let loaded = try makeAgent(options)
                agent = loaded
                recordPolicyInForce(options)
                if !hasAnnouncedStart {
                    hasAnnouncedStart = true
                    log("started: client=\(loaded.clientKey) "
                        + "interval=\(options.intervalSeconds)s "
                        + "mode=\(options.commit ? "enforcing" : "dry run")")
                    // Report the anchor situation once at startup. Rules in an
                    // unreferenced anchor are never evaluated, so starting up
                    // quietly in that state would be the silent unblock we
                    // have promised not to ship.
                    // Warnings too, not only failures: a missing watchdog
                    // blocks fine today and turns one switch into an unblock,
                    // which is exactly the kind of thing nobody goes looking
                    // for in a log that never mentioned it.
                    for check in loaded.checks()
                    where check.outcome == .fail || check.outcome == .warn {
                        let label = check.outcome == .fail ? "PROBLEM" : "WARNING"
                        log("\(label)  \(check.name): \(check.detail)")
                        if !check.remedy.isEmpty { log("         -> \(check.remedy)") }
                    }
                }
                if lastPolicyError != nil {
                    log("the policy is readable again — back to the schedule")
                    lastPolicyError = nil
                    lastState = nil
                }
            } catch {
                // Refusing to start is right when somebody pointed us at a bad
                // path; it is wrong when the machine was already enforcing.
                guard options.commit, isConfiguredToEnforce(options) else { throw error }
                let message = "\(error)"
                if message != lastPolicyError {
                    log("PROBLEM  cannot use \(options.policyPath): \(message)")
                    log("         blocking everything until it is readable — a policy "
                        + "we cannot read is not permission to stop blocking")
                    lastPolicyError = message
                }
                do {
                    try MacAgent.failClosed(pfctl: Pfctl(), ledger: makeLedger(options),
                                            reason: message)
                } catch {
                    log("ERROR  could not even fail closed: \(error). "
                        + "Recover with: \(InstallPaths.recovery)")
                }
            }
        }

        // One instant for deciding AND for planning the next wake: mixing
        // instants let a boundary inside a slow tick go unnoticed (DaemonTick).
        let decidedAt = Date()
        let request = requests.read()
        // Without an agent we failed closed above; the menu must say so
        // rather than go quiet and look merely stale.
        var applied: Applied?
        var summary = "FAILED CLOSED (\(lastPolicyError ?? "policy unreadable"))"
        // `selftest` has its block loaded: re-applying now would lift it and
        // fail the test (E3). The lease ends by itself within two minutes.
        let selfTesting = options.commit && SelfTestLease.isHeld(at: decidedAt)
        if selfTesting, lastState != "selftest" {
            log("state: selftest running, ticks paused")
            lastState = "selftest"
        }
        if let agent, !selfTesting {
            let result = tick(
                agent, at: decidedAt, commit: options.commit, quickPause: request.request
            )
            // Refill the gate's tables straight after the reload that may have
            // emptied them, not on the next poll: a 0.1 s closed window every
            // tick would occasionally make a click wait for a retry.
            if result.applied?.gateApplied == true {
                gate.anchorWasReloaded()
                gate.step()
                away.reassert()   // the reload may have emptied the connection rules
            }
            gateRules.loaded = result.applied?.gateApplied == true
            // Only on change: a line every 30 seconds would bury the events
            // that matter.
            if result.state != lastState {
                log("state: \(result.state)")
                lastState = result.state
            }
            applied = result.applied
            summary = result.state
        }
        if options.commit, !selfTesting {
            recordServiceStatus(applied: applied, summary: summary, request: request,
                                gate: gate.state, blockedUnknown: gateLog.blockedUnknown)
        }

        // Wake for the next window boundary, pause end or unlock end, if one
        // comes before the interval.
        var minutesUntilChange: Int?
        var deadlines: [Date] = []
        if let agent {
            minutesUntilChange = try? agent.policy.minutesUntilModeChange(
                for: agent.clientKey, at: decidedAt
            )
            if let unlockEnds = try? agent.decision(at: decidedAt).unlockedUntil {
                deadlines.append(unlockEnds)
            }
        }
        if let pauseEnds = request.request?.endsAt, request.request?.paused == true {
            deadlines.append(pauseEnds)
        }
        let seconds = DaemonTick.secondsToSleep(
            decidedAt: decidedAt, now: Date(), minutesUntilChange: minutesUntilChange,
            deadlines: deadlines, intervalSeconds: options.intervalSeconds
        )
        // Wall time: a DispatchTime deadline stops counting while the Mac
        // sleeps, so the first tick after waking could be a full interval late.
        _ = wake.wait(wallTimeout: .now() + .seconds(seconds))
        if stop.get() { break }
        // Anyone can post the wake notification. Pause briefly and fold every
        // signal that arrived into this one tick, so a flood of posts costs
        // one tick a second at most instead of a queued backlog of them.
        let pause = DaemonTick.pauseBeforeTick(decidedAt: decidedAt, now: Date())
        if pause > 0 { usleep(useconds_t(pause * 1_000_000)) }
        while wake.wait(timeout: .now()) == .success {}
        if stop.get() { break }
    }

    // Deliberately leaves the rules loaded: dropping enforcement because the
    // daemon stopped would be a one-command unblock.
    log("stopped (pf rules left in place; the watchdog keeps enforcing. "
        + "To free the Mac: \(InstallPaths.recovery))")
    return 0
}

/// Enforce if the main daemon isn't.
///
/// This exists because of what the research turned up: a system LaunchDaemon
/// can be switched off in System Settings > Login Items & Extensions, possibly
/// without a password, and macOS boots with pf disabled — so one switch plus a
/// reboot is an unblock. A second job on a timer makes that two switches, and
/// if only the daemon is off the block comes back within one watchdog
/// interval.
///
/// It stands down while a trial expiry is armed. A safety mechanism that the
/// watchdog could out-vote would not be one.
func runWatchdog(_ options: Options) throws -> Int32 {
    guard options.commit != options.dryRun else {
        throw Failure("watchdog needs exactly one of --commit or --dry-run")
    }
    guard case .none = TrialExpiry.state() else {
        log("WATCHDOG  standing down: a trial expiry is armed")
        return 0
    }
    let (hasProcess, working) = MacAgent.daemonLiveness(services: Launchctl())
    if working == true {
        // Quiet on the happy path. A line every few minutes would bury the one
        // time this mattered.
        return 0
    }

    let why = hasProcess == true ? "\(MacAgent.staleDescription) (stopped or hung)" : "is not running"
    log("WATCHDOG  \(InstallPaths.label) \(why) — enforcing in its place")
    guard options.commit else {
        // Say what it WOULD apply, not just that it did nothing. The question a
        // dry run has to answer here is whether the watchdog would re-block a
        // Mac that is legitimately unlocked — and "nothing loaded" does not
        // answer it.
        if let agent = try? makeAgent(options) {
            let request = RequestReader(options).read()
            log("WATCHDOG  dry run, would apply: "
                + tick(agent, commit: false, quickPause: request.request).state)
        } else {
            log("WATCHDOG  dry run, and \(options.policyPath) is unreadable — "
                + "would block everything")
        }
        // Non-zero for the same reason as the commit path below: the exit code
        // is the only thing launchd records, and "the daemon was missing" is
        // worth recording whether or not we were allowed to act on it.
        return 1
    }
    do {
        let agent = try makeAgent(options)
        let request = RequestReader(options).read()
        let result = tick(agent, commit: true, quickPause: request.request)
        log("WATCHDOG  state: " + result.state)
        if result.applied?.gateApplied == true { degradeGate() }
    } catch {
        // Same rule as the daemon: a policy we cannot read is not permission
        // to stop blocking.
        guard isConfiguredToEnforce(options) else { throw error }
        log("WATCHDOG  cannot use \(options.policyPath) (\(error)) — blocking everything")
        try MacAgent.failClosed(pfctl: Pfctl(), ledger: makeLedger(options),
                                reason: "watchdog: \(error)")
    }
    return 1  // non-zero: this ran because something else was not running
}
