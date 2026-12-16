// MacAgent — the decisions Layer 1 makes: what to load, and whether it is
// loaded. Its I/O goes through injected pfctl and launchd inspectors, plus
// the lock, the ledger and its own heartbeat files.
//
// Kept apart from the CLI so the daemon and `tidegatectl` cannot drift into
// two different ideas of "is this Mac blocked" — the drift CLAUDE.md §3 warns
// about, where the block silently stops.
//
// WATCH OUT: the Mac has to be told WHICH client in the shared policy it is.
// Matching itself by MAC or IP would be cleverer and wrong: a laptop has
// several interfaces and its addresses change. An unknown key is a hard error,
// never "block nothing".

import Foundation

public enum Outcome: String, Sendable {
    case pass, warn, fail, skip
}

public struct AgentCheck: Sendable {
    public let name: String
    public let outcome: Outcome
    public let detail: String
    public let remedy: String

    public init(_ name: String, _ outcome: Outcome, _ detail: String, _ remedy: String = "") {
        self.name = name
        self.outcome = outcome
        self.detail = detail
        self.remedy = remedy
    }
}

public struct Applied: Sendable {
    public let mode: Mode
    public let ruleset: String
    public let committed: Bool
    /// Set when we could not apply what we wanted and loaded the panic
    /// ruleset instead. The CLI turns this into a non-zero exit.
    public let panickedWith: String?
    /// Set when the rules are loaded but pf is not filtering, so none of them
    /// are evaluated. Reported separately from `panickedWith` because the two
    /// have opposite causes: that one over-blocks, this one blocks nothing.
    public let notEnforcing: String?
    /// Set when an unlock, not the schedule, decided the mode. The log and
    /// the ruleset both say so: an `allow` that came from spending an
    /// emergency must never read like an ordinary open hour.
    public let unlockNote: String?
    /// Set when this apply had to put something back that had been taken away.
    /// Worth a log line every time: it means something on this machine is
    /// removing our enforcement.
    public let repaired: String?
    /// Set when our anchor held no rules although we had written rules down.
    /// A load is a full replacement, so this is the only moment the
    /// difference is visible — afterwards the anchor looks correct either way.
    public let tampered: String?
    /// True only when the quick pause is what made this ruleset block. A
    /// schedule that already blocks wins, and the menu must say so.
    public let quickPauseApplied: Bool
    /// The on-demand gate's rules are loaded (docs/08); whether it is open
    /// right now is the GateController's business, not this ruleset's.
    public let gateApplied: Bool

    init(
        mode: Mode,
        ruleset: String,
        committed: Bool,
        panickedWith: String? = nil,
        notEnforcing: String? = nil,
        repaired: String? = nil,
        tampered: String? = nil,
        unlockNote: String? = nil,
        quickPauseApplied: Bool = false,
        gateApplied: Bool = false
    ) {
        self.mode = mode
        self.ruleset = ruleset
        self.committed = committed
        self.panickedWith = panickedWith
        self.notEnforcing = notEnforcing
        self.repaired = repaired
        self.tampered = tampered
        self.unlockNote = unlockNote
        self.quickPauseApplied = quickPauseApplied
        self.gateApplied = gateApplied
    }

    public var ok: Bool { panickedWith == nil && notEnforcing == nil }
}

public struct MacAgent {
    public let policy: Policy
    public let clientKey: String
    public let pfctl: PfLoader
    /// Files this daemon obeys as root. A file someone else can write is that
    /// person's instruction — see FileTrust.
    public let trustedPaths: [String]
    /// The durable append-only record. Separate from the log file, which can
    /// be rotated or deleted: tampering has to outlive someone tidying up.
    public let ledger: Ledger?
    /// Asks launchd what is running. Injectable, so a test can say what is
    /// running instead of asking this Mac's launchd.
    public let services: ServiceInspector
    /// The commitment layer, when there is one. nil means "schedule only",
    /// which is what `validate` and the unit tests want.
    public let lock: LockKeeper?

    /// The installed locations. The CLI replaces the policy entry with the
    /// path it was actually given: on a developer's machine that is a file in
    /// the repo, and reporting it as untrusted is correct rather than noise.
    public static let defaultTrustedPaths = [
        InstallPaths.policy,
        InstallPaths.anchorFile,
        InstallPaths.plist,
        InstallPaths.watchdogPlist,
        InstallPaths.binary,
        // Whoever can write this can end a wait, which is the whole
        // commitment layer in one file.
        InstallPaths.lockState,
    ]

    public init(
        policy: Policy,
        clientKey: String,
        pfctl: PfLoader,
        trustedPaths: [String] = MacAgent.defaultTrustedPaths,
        services: ServiceInspector = Launchctl(),
        lock: LockKeeper? = nil,
        ledger: Ledger? = nil
    ) throws {
        guard policy.clients[clientKey] != nil else {
            let known = policy.clients.keys.sorted().joined(separator: ", ")
            throw PolicyError(
                "client: '\(clientKey)' is not in the policy. Known: \(known). "
                + "Refusing to run rather than guess which device this is."
            )
        }
        self.policy = policy
        self.clientKey = clientKey
        self.pfctl = pfctl
        self.trustedPaths = trustedPaths
        self.services = services
        self.lock = lock
        self.ledger = ledger
    }

    /// Why the mode is what it is. "allow because the schedule says so" and
    /// "allow because you spent an emergency" are very different facts, and a
    /// log that conflates them is the kind of dishonesty this project is
    /// supposed to avoid.
    public struct Decision: Sendable {
        public let mode: Mode
        public let scheduled: Mode
        /// Wall time the unlock runs out, if one is in force.
        public let unlockedUntil: Date?
        public let emergency: Bool

        public var isUnlocked: Bool { unlockedUntil != nil }
    }

    public func decision(at instant: Date = Date()) throws -> Decision {
        let scheduled = policy.effectiveMode(
            for: clientKey, at: try policy.localMoment(at: instant)
        )
        guard let lock else {
            return Decision(
                mode: scheduled, scheduled: scheduled, unlockedUntil: nil, emergency: false
            )
        }
        // Monotonic now, wall `instant`: a grant is measured in real elapsed
        // time while the schedule is clock time. With `--at` this answers
        // "what would the schedule say then, given the unlock I hold now",
        // which is the only honest reading of a hypothetical.
        let moment = Instant.now(wall: instant)
        let state = (try? lock.state(at: moment)) ?? LockState()
        let granted = Lock.grantedClients(
            state, at: moment, allClients: Set(policy.clients.keys)
        )
        guard granted.contains(clientKey) else {
            return Decision(
                mode: scheduled, scheduled: scheduled, unlockedUntil: nil, emergency: false
            )
        }
        return Decision(
            mode: .allow,
            scheduled: scheduled,
            unlockedUntil: Lock.deadline(state, at: moment),
            emergency: Lock.isEmergencyGrant(state, at: moment)
        )
    }

    public func mode(at instant: Date = Date()) throws -> Mode {
        try decision(at: instant).mode
    }

    public func ruleset(at instant: Date = Date()) throws -> String {
        PfRuleset.build(policy: policy, mode: try mode(at: instant))
    }

    /// The one place that decides which rules should be loaded, so `apply`
    /// and `doctor` cannot disagree. Strictest wins: a scheduled or locked
    /// block, then a quick pause, then the gate, then nothing.
    func intendedRules(
        at instant: Date, quickPause: Bool, gate: Bool = false, requestNote: String? = nil
    ) throws -> (mode: Mode, text: String, note: String?, quickPauseAddsBlock: Bool, gateApplies: Bool) {
        let decision = try decision(at: instant)
        let quickPauseAddsBlock = quickPause && decision.mode < .blockAll
        let gateApplies = gate && !quickPauseAddsBlock && decision.mode < .blockAll
        let mode: Mode = quickPauseAddsBlock ? .blockAll : decision.mode
        let note = quickPauseAddsBlock ? requestNote : MacAgent.unlockNote(decision)
        let text: String
        if quickPauseAddsBlock {
            text = PfRuleset.buildQuickPause(policy: policy, note: note)
        } else if gateApplies {
            text = PfRuleset.buildGate(policy: policy)
        } else {
            text = PfRuleset.build(policy: policy, mode: mode, note: note)
        }
        return (mode, text, note, quickPauseAddsBlock, gateApplies)
    }

    /// Load the rules for right now. Fails closed: if the intended ruleset
    /// cannot be loaded we load the panic one instead and say so, rather than
    /// leaving whatever happened to be there.
    public func apply(
        at instant: Date = Date(),
        commit: Bool,
        quickPause: Bool = false,
        gate: Bool = false,
        requestNote: String? = nil
    ) throws -> Applied {
        let intended = try intendedRules(
            at: instant, quickPause: quickPause, gate: gate, requestNote: requestNote
        )
        let (mode, text, note) = (intended.mode, intended.text, intended.note)
        let quickPauseAddsBlock = intended.quickPauseAddsBlock

        guard commit else {
            // Still syntax-checked: a dry run that skipped the check would
            // prove nothing, and checking needs no privilege.
            try pfctl.check(text)
            return Applied(mode: mode, ruleset: text, committed: false, unlockNote: note,
                           quickPauseApplied: quickPauseAddsBlock,
                           gateApplied: intended.gateApplies)
        }

        // Persist whatever the clocks forced on the lock (an expired grant, a
        // wait restarted by a reboot). Reads reconcile transiently; this is
        // the only thing that writes it down, so without it a pending wait
        // would never count down after a reboot.
        _ = try? lock?.tick(at: Instant.now(wall: instant))

        // Everything below runs on EVERY tick, not once at install. Each of
        // these states can appear at any moment and each leaves the rules
        // loaded and ignored, which is the failure this project forbids.
        var problems: [String] = []

        // 1. pf itself. macOS boots with it disabled and `pfctl -d` turns it
        // off at any time. Before the load, so the worst case is the ruleset
        // left over from boot — which errs towards blocked, the same reason
        // persist runs before load.
        //
        // Not fail-closed on failure: a panic ruleset is just as unevaluated
        // as the right one when pf is off, so there is nothing to close with.
        // Reported instead, and `ok` goes false.
        do {
            try pfctl.enableIfNeeded()
        } catch {
            problems.append("pf is not filtering: \(error)")
        }

        // 2. the anchor reference, which a flush removes without touching any
        // file.
        var repaired: String?
        switch repairAnchorReference() {
        case .nothingToDo: break
        case .repaired(let note): repaired = note
        case .failed(let note): problems.append(note)
        }

        let tampered = noticeIfOurRulesWereRemoved(repairedReference: repaired != nil,
                                                   pfIsHealthy: problems.isEmpty)

        // Fails closed: if the intended rules cannot be loaded, the panic
        // ruleset goes in instead, and the result says so.
        var loaded = text
        var panickedWith: String?
        // Asked before the attempt: persistThenLoad writes the intended rules
        // down before the load that fails.
        let wasFailedClosed = MacAgent.isFailedClosed(pfctl)
        let before = pfctl.persistedRuleset()
        do {
            try pfctl.persistThenLoad(text)
        } catch {
            panickedWith = "\(error)"
            loaded = PfRuleset.buildPanic()
            MacAgent.recordFailingClosed(ledger: ledger, reason: "\(error)", wasAlready: wasFailedClosed)
            do {
                try pfctl.persistThenLoad(loaded)
            } catch let second {
                throw PfctlError(
                    "could not load the ruleset (\(error)) and the fallback also "
                    + "failed (\(second)). Filtering state is unknown. "
                    + "Recover with: \(InstallPaths.recovery)"
                )
            }
        }
        let blocking = mode == .blockAll || panickedWith != nil
        if blocking && loaded != before {
            do {
                try pfctl.cutOpenConnections()
            } catch {
                problems.append("connections open before the block still carry data: \(error)")
            }
        }
        let notEnforcing = problems.isEmpty ? nil : problems.joined(separator: "; ")
        return Applied(
            mode: mode, ruleset: loaded, committed: true,
            panickedWith: panickedWith, notEnforcing: notEnforcing, repaired: repaired,
            tampered: tampered, unlockNote: note,
            quickPauseApplied: quickPauseAddsBlock && panickedWith == nil,
            gateApplied: intended.gateApplies && panickedWith == nil
        )
    }

    /// Did our rules disappear from the anchor since we last wrote them down?
    ///
    /// Compares the LIVE anchor against the PERSISTED file, not against the
    /// ruleset we are about to load, and that choice is the whole design:
    ///
    /// - In allow mode our ruleset has no rules at all, only comments, so an
    ///   empty anchor is correct and a flush is invisible. Nothing to bypass
    ///   then, so nothing is lost.
    /// - At an allow -> block change the anchor is legitimately still empty.
    ///   The persisted file holds the allow ruleset, which also has no rules,
    ///   so this stays quiet instead of crying wolf on every window boundary.
    ///
    /// Silent when the reference was just repaired (the anchor is expected to
    /// be empty then — that path reports itself) and when pf is unhealthy (we
    /// already know enforcement is not happening, and `pfctl -d` leaves the
    /// anchor unreadable rather than empty).
    ///
    /// GOTCHA: a boot where pf came up without loading our anchor file would
    /// also land here. The wording therefore reports what was seen and does
    /// not name a culprit. Which boot paths populate the anchor is measured
    /// in docs/03, step 14 — until then, treat a single entry after a restart
    /// as unexplained rather than as evidence.
    func noticeIfOurRulesWereRemoved(
        repairedReference: Bool, pfIsHealthy: Bool
    ) -> String? {
        guard !repairedReference, pfIsHealthy else { return nil }
        guard let written = pfctl.persistedRuleset(),
              !PfRuleset.ruleLines(written).isEmpty else { return nil }
        guard let live = try? pfctl.anchorRules() else { return nil }

        let note: String
        if PfRuleset.ruleLines(live).isEmpty {
            note = "our anchor held no rules although \(PfRuleset.ruleLines(written).count) "
                + "were written down. Restored by this apply. Something on this machine "
                + "removed them: `pfctl -a \(PfRuleset.anchor) -F rules`, a crash, or a "
                + "reboot that did not load our anchor file."
        } else if anchorWasReplaced(written: written, live: live) {
            note = "our anchor held rules other than the ones written down. Restored by "
                + "this apply. Something on this machine loaded its own: "
                + "`pfctl -a \(PfRuleset.anchor) -f …`."
        } else {
            return nil
        }
        ledger?.record(LedgerEvent.enforcementRestored, detail: ["detail": note])
        return note
    }

    /// Our ruleset as pf prints it (`-nv`) against pf's listing of the
    /// anchor (`-sr`): the same printer over the same rules, so only a real
    /// difference counts. Comparing our own text would raise the alarm on
    /// every tick ("port 68" lists as "port = 68"), and pf's printed form
    /// cannot even be parsed again (`flags S/SA` without `proto tcp`).
    ///
    /// VM-TEST: that `-sr` prints exactly what `-nv` does (docs/09 E4). In
    /// case it does not, each distinct listing is reported once per run of
    /// the service, so a printing difference cannot flood the ledger.
    func anchorWasReplaced(written: String, live: String) -> Bool {
        guard let expected = try? pfctl.normalized(written) else { return false }
        let actual = PfRuleset.ruleLines(live)
        guard expected != actual else { return false }
        return Self.replacedListings.firstTime(actual)
    }

    static let replacedListings = SeenOnce()

    /// The line that goes in the ruleset and the log when an unlock, rather
    /// than the schedule, decided the mode.
    public static func unlockNote(_ decision: Decision) -> String? {
        guard let until = decision.unlockedUntil else { return nil }
        let minutes = Lock.wholeMinutes(until.timeIntervalSinceNow)
        return "Not the schedule: the schedule says \(decision.scheduled.rawValue). "
            + "An\(decision.emergency ? " EMERGENCY" : "") unlock is in force for "
            + "another \(minutes) min."
    }

    enum AnchorRepair: Equatable {
        case nothingToDo
        case repaired(String)
        case failed(String)
    }

    /// Put back a reference that something took away.
    ///
    /// `pfctl -F all`, an installer, or an OS update reloading pf.conf can
    /// leave our rules sitting in an anchor the live ruleset no longer
    /// evaluates. Detecting that and carrying on would be the silent unblock
    /// with extra steps, so we reload the config that is already on disk.
    ///
    /// Only in that exact state: pf.conf still references us, the live ruleset
    /// does not. The main ruleset has then already been flushed, so a reload
    /// can only restore anchor points rather than destroy any — which is what
    /// makes a `-f` safe here and nowhere else.
    func repairAnchorReference() -> AnchorRepair {
        guard let live = try? pfctl.mainRulesetReferencesAnchor(), !live else {
            // Either it is fine, or we could not look (no root). Not our
            // business to guess.
            return .nothingToDo
        }
        guard let onDisk = try? pfctl.configReferencesAnchor(), onDisk else {
            return .failed(
                "the live ruleset does not evaluate our anchor and \(InstallPaths.pfConf) "
                + "does not either, so nothing is filtered. Run the installer."
            )
        }
        do {
            try pfctl.reloadMainConfig()
        } catch {
            return .failed("the live ruleset lost our anchor and the reload failed: \(error)")
        }
        // Believe the kernel, not the exit code.
        guard (try? pfctl.mainRulesetReferencesAnchor()) == true else {
            return .failed(
                "reloaded \(InstallPaths.pfConf) but the live ruleset still does not "
                + "evaluate our anchor, so nothing is filtered"
            )
        }
        return .repaired(
            "the live ruleset had lost our anchor; reloaded \(InstallPaths.pfConf)"
        )
    }

    /// Block everything, with no policy at all.
    ///
    /// The only enforcement path that works when the policy cannot be read.
    /// A policy we cannot read is not permission to stop blocking: without
    /// this, deleting /etc/tidegate/policy.json leaves the daemon
    /// crash-looping under KeepAlive with nothing blocked and everything still
    /// looking installed — a quieter unblock than flushing the rules.
    @discardableResult
    public static func failClosed(pfctl: PfLoader, ledger: Ledger? = nil, reason: String) throws
        -> String {
        let panic = PfRuleset.buildPanic()
        recordFailingClosed(ledger: ledger, reason: reason, wasAlready: isFailedClosed(pfctl))
        // Attempted, not required: if pf cannot be enabled there is nothing to
        // fall back to, and the caller reports that through its own checks.
        // Loading the rules is still worth doing — they bite the moment pf
        // comes back.
        _ = try? pfctl.enableIfNeeded()
        let wasAlready = isFailedClosed(pfctl)
        try pfctl.persistThenLoad(panic)
        // A block cuts what is already open, or it only stops new ones.
        if !wasAlready { try? pfctl.cutOpenConnections() }
        return panic
    }

    /// Is the panic ruleset the one written down? Read from the file, so it
    /// holds across processes: the watchdog is a new one every five minutes.
    static func isFailedClosed(_ pfctl: PfLoader) -> Bool {
        pfctl.persistedRuleset() == PfRuleset.buildPanic()
    }

    /// Into the ledger on the way in, not on every tick of the same failure:
    /// the daemon ticks every 30 seconds, and a line per tick would bury the
    /// events that matter. Called before the panic load, so a load that fails
    /// too still leaves the record. Same rule as the box.
    static func recordFailingClosed(ledger: Ledger?, reason: String, wasAlready: Bool) {
        guard !wasAlready else { return }
        ledger?.record(LedgerEvent.failedClosed, detail: ["reason": reason])
    }

    // MARK: - Diagnosis

    /// Is enforcement actually happening? Ordered cheapest-first, and every
    /// check that needs a privilege we lack reports `skip` rather than
    /// pretending to pass.
    public func checks(at instant: Date = Date(), quickPause: Bool = false) -> [AgentCheck] {
        [
            checkPfctlPresent(),
            checkRulesetParses(at: instant),
            checkPfEnabled(),
            checkConfigReference(),
            checkBootPersistence(),
            checkLiveReference(),
            checkNothingPassesFirst(),
            checkRulesFollowSchedule(at: instant, quickPause: quickPause),
            checkFileTrust(),
            checkWatchdog(),
            checkCommitmentLayer(),
            checkNoPendingSelfDestruct(),
            checkNoTampering(),
            checkSoftModeHonesty(at: instant),
        ]
    }

    /// A warning, not a failure: without the watchdog everything still
    /// blocks, but one switch in System Settings plus a reboot is enough to
    /// stop it. With it, that takes two.
    private func checkWatchdog() -> AgentCheck {
        MacAgent.watchdogVerdict(
            installed: FileManager.default.fileExists(atPath: InstallPaths.watchdogPlist),
            watchdogLoaded: try? services.isLoaded(label: InstallPaths.watchdogLabel),
            daemonRunning: MacAgent.daemonLiveness(services: services).working
        )
    }

    /// Is the daemon working, as both the watchdog and doctor ask it: what
    /// launchd says (nil: could not ask) and what daemonIsWorking makes of it.
    public static func daemonLiveness(services: ServiceInspector, now: Date = Date())
        -> (hasProcess: Bool?, working: Bool?) {
        let hasProcess = try? services.isRunning(label: InstallPaths.label)
        let working = daemonIsWorking(hasProcess: hasProcess, lastApplied: lastApplied(), now: now)
        return (hasProcess, working)
    }

    /// staleAfterSeconds, in the words both report it with.
    public static let staleDescription = "has a process but has not applied rules for three minutes"

    /// How long the daemon may go without applying before "it has a process"
    /// stops meaning "it is working": six of its 30-second ticks. A SIGSTOPped
    /// daemon keeps its pid, so the pid alone let a frozen daemon pass doctor
    /// and stand the watchdog down. Its anchor file is the heartbeat: every
    /// committed apply rewrites it (Pfctl.persist).
    public static let staleAfterSeconds: TimeInterval = 180

    /// Whether the daemon is doing its job. nil when launchd could not be
    /// asked, which must not read as either answer. A file not yet written
    /// (a fresh install) gets the benefit of the doubt.
    /// GOTCHA: the watchdog's own applies rewrite the file too, so for up to
    /// three minutes after one, a frozen daemon reads as working. The block
    /// holds meanwhile — the watchdog just applied it.
    public static func daemonIsWorking(hasProcess: Bool?, lastApplied: Date?, now: Date) -> Bool? {
        guard let hasProcess else { return nil }
        guard hasProcess else { return false }
        guard let lastApplied else { return true }
        // A future time is not fresh: `touch -t 2030...` on the file once
        // made a frozen daemon look alive forever. A minute's grace covers a
        // small clock step; the daemon rewrites the file every tick anyway.
        let age = now.timeIntervalSince(lastApplied)
        return age > -60 && age < staleAfterSeconds
    }

    public static func lastApplied() -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: InstallPaths.anchorFile)
        return attributes?[.modificationDate] as? Date
    }

    /// Split from the filesystem and from launchd so all three answers are
    /// testable. nil `daemonRunning` means we could not ask, which must not
    /// read as either answer.
    static func watchdogVerdict(
        installed: Bool, watchdogLoaded: Bool?, daemonRunning: Bool?
    ) -> AgentCheck {
        let name = "a second job enforces if the daemon stops"
        guard installed else {
            return AgentCheck(
                name, .warn,
                "\(InstallPaths.watchdogPlist) is not installed, so switching the "
                + "daemon off and rebooting would leave nothing filtering",
                "re-run ops/install.sh"
            )
        }
        guard let loaded = watchdogLoaded, let running = daemonRunning else {
            return AgentCheck(name, .skip, "installed, but could not ask launchd")
        }
        // The plist being on disk proves nothing: `launchctl bootout` removes
        // the job from launchd and leaves the file. This used to pass on the
        // file alone, so both jobs could be booted out with doctor all-ok.
        guard loaded else {
            return AgentCheck(
                name, .fail,
                "its plist is installed but launchd does not hold it"
                + (running ? "" : ", and the daemon is not running either — NOTHING follows the schedule"),
                "a reboot loads it again; so does: sudo launchctl bootstrap system "
                + InstallPaths.watchdogPlist
            )
        }
        // A daemon that is not running is a failure in itself, whatever the
        // watchdog is doing. It has KeepAlive, so launchd restarts it within
        // seconds; not running means something stopped it. And "loaded" is
        // not "will run": the Login Items switch keeps a job loaded and
        // refuses to start it (Launchctl.swift), so the watchdog may be
        // switched off by the same hand. An earlier version passed here,
        // reasoning that the watchdog was enforcing — which doctor cannot see.
        guard running else {
            return AgentCheck(
                name, .fail,
                "the daemon is NOT running (or \(MacAgent.staleDescription): stopped or "
                + "hung). The watchdog is loaded but may be "
                + "switched off the same way, so nothing may be following the schedule",
                "sudo launchctl kickstart -k system/" + InstallPaths.label
                + " — and check System Settings > General > Login Items & Extensions"
            )
        }
        // The watchdog itself is periodic: it exits between runs, so "not
        // running" is its normal state and tells us nothing.
        return AgentCheck(name, .pass, "loaded; the daemon it watches is running")
    }

    /// Does what is loaded match what the schedule wants now? The question the
    /// other checks circle without asking: they confirm pf is on and the
    /// anchor referenced, but if nothing has applied the schedule since it
    /// changed — both jobs stopped, the rules frozen at an open hour — every
    /// one of them passes while the block never arrives. Needs root.
    private func checkRulesFollowSchedule(at instant: Date, quickPause: Bool) -> AgentCheck {
        guard let live = try? pfctl.anchorRules() else {
            return AgentCheck(Self.scheduleCheckName, .skip, "needs root to read the live rules")
        }
        guard let wanted = try? intendedRules(at: instant, quickPause: quickPause) else {
            return AgentCheck(Self.scheduleCheckName, .fail, "could not work out what the schedule wants")
        }
        return MacAgent.scheduleVerdict(
            wantsBlock: PfRuleset.blocks(wanted.text), isBlocking: PfRuleset.blocks(live),
            mode: wanted.mode)
    }

    static let scheduleCheckName = "the loaded rules follow the schedule"

    /// Pure, so every combination is testable without pf.
    static func scheduleVerdict(wantsBlock: Bool, isBlocking: Bool, mode: Mode) -> AgentCheck {
        switch (wantsBlock, isBlocking) {
        case (true, true), (false, false):
            return AgentCheck(scheduleCheckName, .pass, "\(mode.rawValue), and that is what is loaded")
        case (true, false):
            return AgentCheck(
                scheduleCheckName, .fail,
                "the schedule says \(mode.rawValue) but NO block is loaded. Nothing has "
                + "applied the schedule since it changed",
                "is the daemon running? sudo launchctl kickstart -k system/" + InstallPaths.label
                + " — and see the watchdog check above. (Right at a window boundary this "
                + "can be one tick behind; if it persists, it is real.)"
            )
        case (false, true):
            return AgentCheck(
                scheduleCheckName, .fail,
                "a block is loaded but the schedule says \(mode.rawValue): you are blocked "
                + "when you should not be",
                "the daemon applies the schedule every tick, so this persisting means it is "
                + "not running and something else loaded these rules. Check the log: "
                + InstallPaths.log
            )
        }
    }

    /// The commitment layer, and whether its own history agrees with it.
    private func checkCommitmentLayer() -> AgentCheck {
        let name = "the unlock history agrees with the lock"
        guard let lock else {
            return AgentCheck(name, .skip, "no commitment layer in this run")
        }
        guard let state = try? lock.state() else {
            return AgentCheck(
                name, .fail, "cannot read \(lock.store.path)",
                "it is the one file that records what you committed to"
            )
        }
        let gap = lock.emergencyDiscrepancy(state)
        guard gap == 0 else {
            // The allowance is NOT refilled by this — LockKeeper.floored takes
            // the higher of the two counts and writes it back on the next
            // transition. So this reports an attempt, not a broken limit.
            return AgentCheck(
                name, .fail,
                "the ledger records \(gap) more emergency unlock(s) than "
                + "\(lock.store.path) admits to, so it was reset, replaced or damaged",
                "the limit still holds — the ledger's count is the one in force. "
                + "Compare `tidegatectl log` against the lock state; this did "
                + "not happen by itself"
            )
        }
        let used = state.emergenciesUsed
        let allowance = lock.settings.emergencyAllowance
        let phase = Lock.phase(of: state, at: .now())
        // As on the box: a zero-minute wait makes unlocking a toggle, which is
        // the one thing this layer exists not to be.
        guard lock.settings.unlockDelayMinutes > 0 else {
            return AgentCheck(
                name, .warn,
                "unlock_delay_minutes is 0, so unlocking is instant",
                "set a delay, or this is a toggle rather than a commitment"
            )
        }
        return AgentCheck(
            name, .pass,
            "\(phase.rawValue); \(used) of \(allowance) emergency unlocks used"
        )
    }

    private func checkPfctlPresent() -> AgentCheck {
        let name = "pfctl present"
        return pfctl.isAvailable
            ? AgentCheck(name, .pass, pfctl.executable)
            : AgentCheck(name, .fail, "\(pfctl.executable) is missing",
                         "pf is macOS/BSD only. This layer cannot run here.")
    }

    private func checkRulesetParses(at instant: Date) -> AgentCheck {
        let name = "ruleset syntax"
        guard pfctl.isAvailable else {
            return AgentCheck(name, .skip, "needs pfctl")
        }
        do {
            try pfctl.check(try ruleset(at: instant))
            return AgentCheck(name, .pass, "pf accepts the generated rules")
        } catch {
            return AgentCheck(
                name, .fail, "\(error)",
                "This is a bug in rule generation, not in your policy."
            )
        }
    }

    /// The one that nothing else can stand in for: pf off means every rule
    /// here is loaded and ignored, however correct it is. macOS boots this
    /// way, so it is the normal state until the daemon runs.
    private func checkPfEnabled() -> AgentCheck {
        let name = "pf is enabled"
        guard pfctl.isAvailable else {
            return AgentCheck(name, .skip, "needs pfctl")
        }
        do {
            return try pfctl.isEnabled()
                ? AgentCheck(name, .pass, "pf is filtering")
                : AgentCheck(
                    name, .fail,
                    "pf is DISABLED, so every rule below is loaded and ignored. "
                    + "macOS boots like this; nothing enables pf on its own.",
                    "sudo pfctl -E, or start the daemon — it does this on every tick."
                )
        } catch {
            return AgentCheck(
                name, .skip, "needs root to read pf's status",
                "Re-run with sudo to check this."
            )
        }
    }

    /// The silent-unblock trap, checked against the file: without this line,
    /// a reboot leaves the rules loaded and never evaluated.
    private func checkConfigReference() -> AgentCheck {
        let name = "anchor referenced in pf.conf"
        do {
            if try pfctl.configReferencesAnchor() {
                return AgentCheck(
                    name, .pass,
                    "\(InstallPaths.pfConf) evaluates the \(PfRuleset.anchor) anchor"
                )
            }
            return AgentCheck(
                name, .fail,
                "\(InstallPaths.pfConf) has no \(PfConf.anchorLine) line, so "
                + "the rules will be loaded but never evaluated after a reboot",
                "Run the installer, or add: \(PfConf.anchorLine)"
            )
        } catch {
            return AgentCheck(name, .fail, "\(error)",
                              "Cannot confirm enforcement without reading pf.conf.")
        }
    }

    /// Rules only survive a reboot if pf.conf loads the anchor file AND that
    /// file exists. Either one alone leaves the anchor empty from boot until
    /// the daemon's first tick.
    ///
    /// Even with both, a reboot is not fully covered: pf starts disabled, so
    /// nothing is filtered until the daemon enables it. `checkPfEnabled` is
    /// the one that catches that.
    private func checkBootPersistence() -> AgentCheck {
        let name = "rules reloaded at boot"
        let stored = pfctl.persistedRuleset()
        do {
            switch (try pfctl.configLoadsAnchorFile(), stored != nil) {
            case (true, true):
                return AgentCheck(
                    name, .pass,
                    "pf.conf loads \(InstallPaths.anchorFile) at boot"
                )
            case (true, false):
                return AgentCheck(
                    name, .warn,
                    "pf.conf loads \(InstallPaths.anchorFile) but the file is not "
                    + "there yet, so the anchor is empty until the first apply",
                    "Run: tidegatectl apply --commit"
                )
            case (false, _):
                return AgentCheck(
                    name, .fail,
                    "pf.conf has no `load \(PfConf.anchorLine)` line, so "
                    + "after a reboot the anchor is empty until the daemon starts",
                    "Run the installer to add it."
                )
            }
        } catch {
            return AgentCheck(name, .fail, "\(error)")
        }
    }

    /// And against the live ruleset, which is what is true right now. A reload
    /// or `pfctl -F all` can de-reference the anchor without touching the file.
    private func checkLiveReference() -> AgentCheck {
        let name = "anchor referenced right now"
        guard pfctl.isAvailable else {
            return AgentCheck(name, .skip, "needs pfctl")
        }
        do {
            return try pfctl.mainRulesetReferencesAnchor()
                ? AgentCheck(name, .pass,
                             "the live main ruleset evaluates our anchor")
                : AgentCheck(
                    name, .fail,
                    "the live main ruleset does not evaluate our anchor — "
                    + "nothing is being filtered, whatever the rules say",
                    "sudo pfctl -f \(InstallPaths.pfConf)"
                )
        } catch {
            // Needs root. Not a pass: we genuinely do not know.
            return AgentCheck(
                name, .skip,
                "needs root to read the main ruleset",
                "Re-run with sudo to check this."
            )
        }
    }

    /// Our block is `quick`, which pf treats as final — but only if pf
    /// reaches it. A `pass ... quick` evaluated before our anchor ends the
    /// decision first, and macOS services add anchors at runtime, so this can
    /// appear without anyone editing a file.
    private func checkNothingPassesFirst() -> AgentCheck {
        let name = "nothing passes before us"
        guard pfctl.isAvailable else {
            return AgentCheck(name, .skip, "needs pfctl")
        }
        do {
            let earlier = try pfctl.quickPassesBeforeAnchor()
            guard earlier.isEmpty else {
                return AgentCheck(
                    name, .warn,
                    "\(earlier.count) quick pass rule(s) are evaluated before our "
                    + "anchor and are final for the packets they match: "
                    + earlier.joined(separator: "; "),
                    "Check what added them; our rules cannot override a quick pass."
                )
            }
            return AgentCheck(
                name, .pass,
                "no quick pass rule precedes our anchor"
            )
        } catch {
            return AgentCheck(
                name, .skip,
                "needs root to read the main ruleset"
            )
        }
    }

    /// A root daemon reading a file that someone else can write takes its
    /// orders from them — a policy edit is an unlock with no password, no
    /// wait and no record.
    private func checkFileTrust() -> AgentCheck {
        let name = "only root can change what we obey"
        let problems = trustedPaths.flatMap(FileTrust.problems(with:))
        if let first = problems.first {
            // First one plus a count: a user-owned policy drags in every
            // directory above it, and six identical lines would bury the
            // next check. `tidegatectl trust` prints them all.
            let rest = problems.count - 1
            return AgentCheck(
                name, .fail,
                rest == 0 ? first.description
                    : "\(first) (and \(rest) more — see `tidegatectl trust`)",
                "sudo chown root:wheel <path> && sudo chmod go-w <path>"
            )
        }
        return AgentCheck(
            name, .pass,
            "\(trustedPaths.count) path(s) checked, with their parent directories"
        )
    }

    /// `install.sh --trial` arms a job that removes enforcement at a deadline.
    /// While one is armed this is a failure, not a note: being able to believe
    /// you are protected while a self-destruct is pending is the whole problem
    /// this project exists to avoid.
    private func checkNoPendingSelfDestruct() -> AgentCheck {
        let name = "no pending self-destruct"
        let disarm = "sudo rm \(InstallPaths.trialDeadline) "
            + "&& sudo launchctl bootout system/\(InstallPaths.trialLabel)"
        switch TrialExpiry.state() {
        case .none:
            return AgentCheck(name, .pass, "no trial expiry is armed")
        case .unreadable(let detail):
            return AgentCheck(name, .fail,
                              "something armed a trial expiry: \(detail)", disarm)
        case .armed(let deadline) where deadline > Date():
            let minutes = Int(deadline.timeIntervalSinceNow / 60)
            return AgentCheck(
                name, .fail,
                "a trial expiry is armed: enforcement will be REMOVED in "
                + "\(minutes) min, at \(deadline)",
                disarm
            )
        case .armed(let deadline):
            return AgentCheck(
                name, .fail,
                "the trial expiry at \(deadline) is past due and still armed, so "
                + "the removal job did not run — what is in force is unclear",
                "Check \(InstallPaths.log), then: \(disarm)"
            )
        }
    }

    /// Have our rules been emptied out of the anchor behind our back?
    ///
    /// A warning, never a failure: by the time anyone reads this the rules are
    /// back, so enforcement IS working and a red line would be wrong. But it
    /// must not be invisible either — `pfctl -a tidegate -F rules` buys
    /// traffic until the next tick, and before this existed it left nothing
    /// behind at all. Reads the ledger rather than the log file, because the
    /// log can be deleted by the person this is meant to inform.
    private func checkNoTampering() -> AgentCheck {
        let name = "rules removed behind our back"
        guard let ledger else {
            return AgentCheck(name, .skip, "no ledger in this run")
        }
        let times = ledger.count(of: LedgerEvent.enforcementRestored)
        guard times > 0 else { return AgentCheck(name, .pass, "never") }
        return AgentCheck(
            name, .warn,
            "\(times) time(s) — each was restored by the next apply",
            "If you did not do this, something else on this Mac did, or it "
            + "crashed. The gap is one tick wide; `log` shows when."
        )
    }

    private func checkSoftModeHonesty(at instant: Date) -> AgentCheck {
        let name = "soft mode"
        guard let mode = try? mode(at: instant) else {
            return AgentCheck(name, .skip, "mode unavailable")
        }
        guard mode == .soft else {
            return AgentCheck(name, .pass, "not in soft mode")
        }
        return AgentCheck(
            name, .warn,
            "the policy asks for soft (domain) blocking, which pf cannot do. "
            + "Nothing is being blocked on this Mac right now.",
            "Use block_all here, or run the domain list on the box."
        )
    }

    public static func worst(_ checks: [AgentCheck]) -> Outcome {
        for outcome in [Outcome.fail, .warn] where checks.contains(where: { $0.outcome == outcome }) {
            return outcome
        }
        return .pass
    }
}

/// Remembers what it has been shown, so a repeat is reported once.
final class SeenOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: Set<[String]> = []

    /// True the first time `value` is shown, false after.
    func firstTime(_ value: [String]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return seen.insert(value).inserted
    }
}
