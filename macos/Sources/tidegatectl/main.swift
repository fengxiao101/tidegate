// tidegatectl — the hands-on face of Layer 1.
//
// Thin on purpose: every decision lives in TidegateCore so the daemon and
// this tool cannot disagree about whether the Mac is blocked.
//
// Argument parsing is hand-rolled rather than swift-argument-parser. The
// daemon runs as root and unattended, so a dependency is a liability for the
// same reason the box sticks to Python's standard library.

import Darwin
import Foundation
import TidegateCore

// MARK: - Options

struct Options {
    var policyPath = InstallPaths.policy
    var client: String?
    var commit = false
    var modeOverride: Mode?
    var help = false
    /// `run` demands one of --commit / --dry-run explicitly. A daemon that
    /// silently isn't enforcing is the exact failure this project forbids,
    /// so the plist has to say which it means.
    var dryRun = false
    var intervalSeconds = 30
    /// Read-only commands only. Time travel on `apply` would be a one-flag
    /// unlock: ask for a moment outside the window and the block comes off.
    var at: Date?
    /// Positional arguments. `trust` takes paths; `unlock` takes an action.
    var paths: [String] = []
    /// `unlock request` / `unlock emergency`: limit the unlock to these
    /// clients. Empty means every client in the policy.
    var clients: [String] = []
    /// `log`: how many events to show.
    var count = 20
    /// Every flag given, under its long name. Only for refusing a flag the
    /// command would ignore (commandSpecificFlags).
    var given: Set<String> = []
    /// Where the commitment layer keeps its state and its history.
    /// Overridable so the whole thing can be exercised without root. Not a
    /// way around the lock: the daemon reads the installed files every tick,
    /// and `run --commit` names any that are not root's alone at start-up.
    var lockStatePath = InstallPaths.lockState
    var ledgerPath = InstallPaths.ledger
    /// User-writable request consumed by the root service. It can add a
    /// voluntary block but never make a scheduled or locked block weaker.
    var quickPausePath: String?
}

func parse(_ arguments: [String]) throws -> (command: String, options: Options) {
    var remaining = arguments
    var options = Options()
    guard let command = remaining.first, !command.hasPrefix("-") else {
        switch remaining.first {
        case "--help": return ("help", options)
        case "--version": return ("version", options)
        default: return ("", options)
        }
    }
    remaining.removeFirst()

    while let flag = remaining.first {
        remaining.removeFirst()
        if flag.hasPrefix("-") {
            let longNames = ["-n": "--count", "-h": "--help"]
            options.given.insert(longNames[flag] ?? flag)
        }
        func value(_ name: String) throws -> String {
            guard let next = remaining.first, !next.hasPrefix("--") else {
                throw Failure("\(name) needs a value")
            }
            remaining.removeFirst()
            return next
        }
        switch flag {
        case "--policy": options.policyPath = try value("--policy")
        case "--client": options.client = try value("--client")
        case "--commit": options.commit = true
        case "--dry-run": options.dryRun = true
        case "--at":
            let raw = try value("--at")
            guard let moment = ISO8601DateFormatter().date(from: raw) else {
                throw Failure("--at needs an ISO-8601 instant, e.g. 2026-12-07T10:00:00Z")
            }
            options.at = moment
        case "--interval":
            let raw = try value("--interval")
            guard let seconds = Int(raw), seconds >= 1, seconds <= 3600 else {
                throw Failure("--interval must be 1-3600 seconds")
            }
            options.intervalSeconds = seconds
        case "--lock-state": options.lockStatePath = try value("--lock-state")
        case "--ledger": options.ledgerPath = try value("--ledger")
        case "--quick-pause": options.quickPausePath = try value("--quick-pause")
        case "--clients":
            // Greedy, like the box's argparse `nargs="+"`: everything up to
            // the next flag. One client is the common case; several is how you
            // unlock the laptop but not the phone.
            while let next = remaining.first, !next.hasPrefix("-") {
                options.clients.append(next)
                remaining.removeFirst()
            }
            guard !options.clients.isEmpty else {
                throw Failure("--clients needs at least one client key")
            }
        case "-n", "--count":
            let raw = try value("--count")
            guard let number = Int(raw), number >= 1, number <= 10_000 else {
                throw Failure("--count must be 1-10000")
            }
            options.count = number
        case "--help", "-h": options.help = true
        case "--mode":
            let raw = try value("--mode")
            guard let mode = Mode(rawValue: raw) else {
                throw Failure("--mode must be one of: \(Mode.wireNames)")
            }
            options.modeOverride = mode
        default:
            guard !flag.hasPrefix("-") else { throw Failure("unknown option \(flag)") }
            options.paths.append(flag)
        }
    }
    return (command, options)
}

/// Refuse an invocation that misleads or reaches the installed state
/// sideways: a flag this command would ignore, or a committed change made
/// with another policy, ledger or client than the installed ones.
func refuseUnsafeInvocation(_ command: String, _ options: Options) throws {
    if let refusal = CommandFlags.refusal(command: command, given: options.given) {
        throw Failure(refusal)
    }
    if let refusal = CommandFlags.foreignPolicyRefusal(
        commit: options.commit, lockStatePath: options.lockStatePath,
        policyPath: options.policyPath, ledgerPath: options.ledgerPath
    ) {
        throw Failure(refusal)
    }
    guard CommandFlags.changesInstalledState(
        command: command, commit: options.commit, lockStatePath: options.lockStatePath
    ) else { return }
    if let refusal = CommandFlags.otherClientRefusal(
        given: options.client, installed: InstallPaths.installedClient()) {
        throw Failure(refusal)
    }
    if let refusal = CommandFlags.editedPolicyRefusal(
        installed: FileManager.default.contents(atPath: InstallPaths.policy),
        inForce: FileManager.default.contents(atPath: InstallPaths.policyInForce)) {
        throw Failure(refusal)
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

let usage = """
tidegatectl \(Release.version) — macOS enforcement for the internet blocker
(--version prints just the version)

  validate   check the policy file and show what it means
  status     what this Mac's mode is right now
  rules      print the pf rules for right now
  apply      load them. Dry run unless --commit
  doctor     is enforcement actually happening? exit 1 on FAIL, 3 without root
  probe      can this machine reach the internet?
  selftest   prove the rules stop packets. --commit needs root and
             briefly cuts the network
  run        scheduler loop, for launchd. Needs --commit or --dry-run
  paths      where the installer puts things (KEY=value)
  trust      can anyone but root change the files we obey? [PATH...]
  pfconf     print a pf.conf with our lines added or removed (add|remove FILE)
  blocking   is a block in force? exit 0 yes, 1 no, 2 needs root
  presence   what the gate sees: idle time, attention, and the verdict
  report [simple|technical|json] [DAY]  the daily traffic report (root):
             DAY is yyyy-MM-dd, default yesterday. Today's file is up to a
             minute behind the daemon
  pin-app APP  allow only this app bundle (in /Applications) to control the
             daemon; restarts it. Dry run unless --commit
  pause on|off [MINUTES]  go offline now, as the menu does (root). Dry run
             unless --commit
  gate ACTION  the on-demand gate: status | on | off | trust | untrust |
             strict on|off (closed even while you are here; each new
             connection waits about 1 s) |
             away MINUTES (testing: treat the Mac as away; stricter only)
             (trust/untrust: this network's router). Dry run unless --commit
  compare NEW  is NEW at least as strict as --policy, everywhere? exit 0 yes, 1 no
  record-forced  note a forced install|uninstall in the ledger (--commit)
  watchdog   enforce if the main daemon is not running. For launchd
  unlock     the commitment layer: status | request | confirm | cancel |
             emergency, with --clients KEY... on request and emergency
  log        recent lock events from the audit ledger [-n COUNT]

Options:
  --policy PATH   policy file (default \(InstallPaths.policy))
  --client KEY    which client in the policy this Mac is
  --commit        actually change the firewall
  --mode MODE     for `rules`: ignore the schedule and show this mode
  --clients KEY.. for `unlock request` / `unlock emergency`
  --lock-state P  commitment-layer state (default \(InstallPaths.lockState))
  --ledger PATH   audit ledger (default \(InstallPaths.ledger))
  --quick-pause P the pause file (run/watchdog; installed: \(InstallPaths.quickPause))
  --at INSTANT    for `status` and `rules` only: evaluate at this ISO-8601
                  moment instead of now. Refused elsewhere — on `apply` it
                  would be a one-flag unlock.
  --dry-run       for `run`: evaluate and log, change nothing
  --interval N    for `run`: seconds between ticks (default 30)

Exit: 0 fine, 1 something is wrong, 2 bad usage or policy.
      selftest also uses 3 for "could not determine" (dry run, or the
      machine was already offline) — exit 0 there means proven, only.
"""

// MARK: - Loading

func loadPolicy(_ options: Options) throws -> Policy {
    let url = URL(fileURLWithPath: options.policyPath)
    guard FileManager.default.fileExists(atPath: url.path) else {
        throw Failure("no policy at \(url.path). Pass --policy.")
    }
    return try Policy.load(contentsOf: url)
}

func makeAgent(_ options: Options) throws -> MacAgent {
    guard let client = options.client else {
        throw Failure(
            "--client is required: the Mac has to be told which client in the "
            + "policy it is. Guessing from its addresses would be wrong on a "
            + "laptop with several interfaces."
        )
    }
    let policy = try loadPolicy(options)
    return try MacAgent(
        policy: policy,
        clientKey: client,
        pfctl: Pfctl(),
        trustedPaths: trustedPaths(options),
        lock: makeLock(policy, options),
        ledger: makeLedger(options)
    )
}

/// The commitment layer, reading the settings from the policy so there is one
/// definition of what an unlock costs.
func makeLock(_ policy: Policy, _ options: Options) -> LockKeeper {
    LockKeeper(
        settings: policy.lock,
        store: LockStore(path: options.lockStatePath, dryRun: !options.commit),
        ledger: makeLedger(options),
        restrictedAt: { policy.restrictedClients(at: $0) }
    )
}

/// One ledger, one path, built in one place. The lock and the agent both
/// write to it — appending to a file cannot disagree with itself, but two
/// different *paths* could, which is the mistake this prevents.
func makeLedger(_ options: Options) -> Ledger {
    Ledger(path: options.ledgerPath, dryRun: !options.commit)
}

/// The files an enforcing run obeys: the policy path we were GIVEN, plus the
/// installed locations. The file this process actually reads is the one that
/// has to be beyond the user's reach, whatever path it came from.
///
/// One list, shared by the agent's own check and by `trust`, so the two can
/// never disagree about what was examined.
func trustedPaths(_ options: Options) -> [String] {
    let installed = Set([InstallPaths.policy, InstallPaths.lockState])
    var paths = MacAgent.defaultTrustedPaths.filter { !installed.contains($0) }
    // The paths this run actually uses, not the ones it would have used.
    paths.insert(options.policyPath, at: 0)
    paths.append(options.lockStatePath)
    return paths
}

/// Anything that enforces has to know the policy cannot be edited by the
/// person being blocked. Editing it is otherwise an unlock with no password,
/// no wait and no record — the cheapest bypass this layer has.
func policyTrustProblems(_ options: Options) -> [FileTrust.Problem] {
    FileTrust.problems(with: options.policyPath)
}

func describe(_ results: Survey) -> String {
    results
        .map { "\($0.target.label) \($0.reachable ? "reachable" : "unreachable")" }
        .joined(separator: ", ")
}

// MARK: - Commands

func runValidate(_ options: Options) throws -> Int32 {
    let policy = try loadPolicy(options)
    print("policy OK — timezone \(policy.timezone)")
    print("\(policy.clients.count) client(s):")
    for key in policy.clients.keys.sorted() {
        let client = policy.clients[key]!
        let how = client.selectors.map { "\($0.kind)=\($0.value)" }.joined(separator: " ")
        print("  \(key.padding(toLength: 12, withPad: " ", startingAt: 0)) \(client.label)  [\(how)]")
    }
    print("\(policy.windows.count) window(s):")
    for window in policy.windows {
        let days = Weekday.names.enumerated()
            .filter { window.days.contains($0.offset) }
            .map(\.element)
            .joined(separator: ",")
        let scope = window.clientKeys.map { $0.sorted().joined(separator: ",") } ?? "all"
        print("  \(window.name)  \(window.mode.rawValue)  \(days) "
              + "\(TimeOfDay.format(window.startMinute))-\(TimeOfDay.format(window.endMinute))"
              + " -> \(scope)")
    }
    if !policy.blockedDomains.isEmpty {
        print("\(policy.blockedDomains.count) blocked domain(s) (soft mode, box only)")
    }
    let lock = policy.lock
    print("lock: \(lock.unlockDelayMinutes)m wait, \(lock.confirmWindowMinutes)m to confirm, "
          + "\(lock.unlockDurationMinutes)m unlocked, \(lock.emergencyAllowance) emergencies")

    // Only this layer's: pf matches addresses, not names, so a soft window
    // leaves this Mac open. The shared warnings are the parser's.
    var warnings = policy.warnings
    if policy.windows.contains(where: { $0.mode == .soft }) {
        warnings.append("soft windows are not enforced on this Mac (pf cannot match "
                        + "domain names); only the box enforces them")
    }
    for warning in warnings {
        FileHandle.standardError.write(Data("warning: \(warning)\n".utf8))
    }
    return 0
}

func runStatus(_ options: Options) throws -> Int32 {
    let agent = try makeAgent(options)
    let instant = options.at ?? Date()
    let decision = try agent.decision(at: instant)
    let mode = decision.mode
    print("\(agent.clientKey): \(mode.rawValue)")
    // Own line, and before the notes: the mode line is what parity_sweep.py
    // reads first, and appending to it would break that.
    let minutes = try agent.policy.minutesUntilModeChange(
        for: agent.clientKey, at: instant
    )
    print("  \(Policy.describeCountdown(minutes))")
    // The schedule's next change is not what changes next when an unlock is
    // running out. Saying "changes in 6h" while 30 minutes of unlock remain
    // would be true about the wrong thing.
    if let note = MacAgent.unlockNote(decision) {
        print("  \(note)")
    }
    if mode == .soft {
        print("  note: pf cannot block domains, so nothing is enforced here.")
    }
    return 0
}

func runRules(_ options: Options) throws -> Int32 {
    let agent = try makeAgent(options)
    // With --mode the caller asked for a hypothetical, so no note: the reason
    // for the mode is "you asked for it".
    if let override = options.modeOverride {
        print(PfRuleset.build(policy: agent.policy, mode: override), terminator: "")
        return 0
    }
    let decision = try agent.decision(at: options.at ?? Date())
    print(
        PfRuleset.build(
            policy: agent.policy, mode: decision.mode,
            note: MacAgent.unlockNote(decision)
        ),
        terminator: ""
    )
    return 0
}

func runApply(_ options: Options) throws -> Int32 {
    let agent = try makeAgent(options)
    // Before applying, not after: a failure in `apply` would otherwise throw
    // past the warning, and "the policy is editable" is worth knowing most
    // exactly when something else went wrong too.
    for problem in policyTrustProblems(options) where options.commit {
        print("WARNING  \(problem) — whoever can write it sets the schedule")
    }
    let applied = try agent.apply(
        commit: options.commit, quickPause: quickPauseInForce(options),
        gate: GateSettings.load().enabled
    )
    if !applied.committed {
        print(applied.ruleset, terminator: "")
        print("# dry run — nothing loaded. Re-run with --commit (as root).")
        return 0
    }
    if let reason = applied.panickedWith {
        print("FAILED CLOSED — everything is blocked: \(reason)")
        return 1
    }
    if let reason = applied.notEnforcing {
        // Loaded and ignored. The opposite failure from fail-closed, and the
        // one that looks like success if you only read the mode.
        print("NOT ENFORCING — \(reason)")
        print("The rules are loaded. Nothing is evaluating them.")
        return 1
    }
    print("applied: \(applied.mode.rawValue)")
    return 0
}

func runDoctor(_ options: Options) throws -> Int32 {
    let agent = try makeAgent(options)
    let checks = agent.checks(quickPause: quickPauseInForce(options))
    let marks: [Outcome: String] = [.pass: "ok  ", .warn: "warn", .fail: "FAIL", .skip: "skip"]
    for check in checks {
        print("[\(marks[check.outcome] ?? "?")] \(check.name): \(check.detail)")
        if !check.remedy.isEmpty, check.outcome == .fail || check.outcome == .warn {
            print("         -> \(check.remedy)")
        }
    }
    print("")
    print("doctor checks that the rules are right and will be evaluated.")
    print("It does NOT prove packets stop — for that run: tidegatectl selftest --commit")
    // Without root, every check that decides whether anything is filtered
    // (pf enabled, the live reference, the live rules) is skipped. Exiting 0
    // then would let a script read "healthy" from "could not look".
    if geteuid() != 0 {
        print("")
        print("INCONCLUSIVE: the checks that decide whether anything is filtered need root.")
        print("Run it again with sudo.")
        return 3
    }
    // Non-zero on FAIL only, as on the box. A warning is information — soft
    // mode on the Mac warns for as long as it lasts — and an exit code that
    // is non-zero for a whole evening teaches scripts to ignore it.
    return MacAgent.worst(checks) == .fail ? 1 : 0
}

func runProbe(_ options: Options) throws -> Int32 {
    let results = ConnectivityProbe.survey()
    print(describe(results))
    return results.contains(where: \.reachable) ? 0 : 1
}

func runSelfTest(_ options: Options) throws -> Int32 {
    let agent = try makeAgent(options)
    // The lease keeps the daemon from re-applying over the test's block;
    // only a committed run loads one.
    let test = SelfTest(agent: agent, leasePath: options.commit ? InstallPaths.selfTestLease : nil)

    let report: SelfTestReport
    if options.commit {
        print("Cutting the network for a few seconds. "
              + "If this is interrupted, recover with:")
        print("  \(InstallPaths.recovery)")
        report = try test.run(restore: {
            // Back to whatever the schedule says, not to "no rules" — the
            // test must not become a way to unblock.
            _ = try agent.apply(
                commit: true, quickPause: quickPauseInForce(options),
                gate: GateSettings.load().enabled
            )
        }, afterRestore: { QuickPauseRequest.notifyService() })
    } else {
        report = try test.plan()
    }

    print("before: \(describe(report.before))")
    if !report.during.isEmpty {
        print("during: \(describe(report.during))")
        // Named separately: "my sockets were blocked" is a weaker claim than
        // "this machine was blocked", and conflating them would overstate it.
        print("        another process:      \(report.duringOtherProcess.label)")
        print("        connection held open: \(report.establishedDuring.label)")
    }
    if !report.after.isEmpty { print("after:  \(describe(report.after))") }
    print("")
    print("\(report.verdict.rawValue.uppercased()): \(report.note)")
    // Three outcomes, three codes. `selftest` is a verification command, so
    // exit 0 must mean "the block is proven" and nothing weaker — but a dry
    // run is not a fault, and reporting it as one would train people to
    // ignore the exit code.
    switch report.verdict {
    case .proven:
        return 0
    case .notEnforced, .notRestored:
        return 1
    case .notRun, .alreadyOffline:
        return 3
    }
}

/// Would a root daemon here be obeying somebody other than root?
///
/// Exposed as a command so ops/install.sh can ask the same question with the
/// same answer, instead of carrying a second copy of the rule in shell — the
/// parallel-implementation trap, where one copy gets fixed and the other
/// quietly keeps passing.
func runTrust(_ options: Options) -> Int32 {
    let paths = options.paths.isEmpty ? trustedPaths(options) : options.paths
    let problems = paths.flatMap(FileTrust.problems(with:))
    guard problems.isEmpty else {
        // stderr, so a script can silence the success case without silencing
        // this one.
        var report = problems.map { "UNTRUSTED  \($0)\n" }.joined()
        report += "\nA root daemon reading one of these takes its orders from "
        report += "whoever can write it.\nFix with: sudo chown root:wheel <path> "
        report += "&& sudo chmod go-w <path>\n"
        FileHandle.standardError.write(Data(report.utf8))
        return 1
    }
    print("\(paths.count) path(s), with their parent directories: only root can change them")
    return 0
}

/// `pfconf add FILE` / `pfconf remove FILE`: print FILE with our pf.conf lines
/// added or taken away. Reads only; the installer and uninstaller do the
/// backup, parse-check and install around it. Exists so both scripts share
/// one definition of those lines (PfConf) instead of an echo and a sed that
/// had already drifted apart.
func runPfConf(_ options: Options) throws -> Int32 {
    guard options.paths.count == 2, ["add", "remove"].contains(options.paths[0]) else {
        throw Failure("usage: tidegatectl pfconf add|remove FILE")
    }
    let file = options.paths[1]
    guard let text = try? String(contentsOfFile: file, encoding: .utf8) else {
        throw Failure("cannot read \(file)")
    }
    let result = options.paths[0] == "add"
        ? PfConf.adding(to: text, anchorFile: InstallPaths.anchorFile)
        : PfConf.removing(from: text)
    // Exactly the bytes, no trailing newline of our own: the caller installs
    // this as /etc/pf.conf, and the round trip has to be exact.
    FileHandle.standardOutput.write(Data(result.utf8))
    return 0
}

/// The daemon keeps the policy it loaded, so a later edit of the file is not
/// what is enforced — and committed commands must not act on it either
/// (CommandFlags.editedPolicyRefusal). Only the enforcing daemon, on the
/// installed policy, records it.
func recordPolicyInForce(_ options: Options) {
    guard options.commit, CommandFlags.sameFile(options.policyPath, InstallPaths.policy),
          let data = FileManager.default.contents(atPath: options.policyPath) else { return }
    // Looser than what ran before? Recorded, never a reason to stop: the
    // installer gates changes during a block, but an edit and a restart by
    // hand pass no gate. This is the trace they leave.
    if let previous = FileManager.default.contents(atPath: InstallPaths.policyInForce),
       previous != data,
       let old = try? Policy.parse(data: previous), let new = try? Policy.parse(data: data) {
        let looser = Strictness.loosenings(from: old, to: new)
        if !looser.isEmpty {
            log("POLICY LOOSENED since the last run: \(looser.joined(separator: "; "))")
            makeLedger(options).record(LedgerEvent.policyLoosened,
                                       detail: ["loosenings": looser.joined(separator: "; ")])
        }
    }
    do {
        try AtomicFile.write(String(decoding: data, as: UTF8.self),
                             to: InstallPaths.policyInForce, mode: 0o644)
    } catch {
        log("WARNING  could not record the policy in force: \(error)")
    }
}

/// `compare NEW`: exit 0 if NEW blocks at least as much as --policy
/// everywhere, else 1 with each way it is looser (Strictness.swift). The
/// installer lets a tightening through during a block on this.
func runCompare(_ options: Options) throws -> Int32 {
    guard options.paths.count == 1 else {
        throw Failure("usage: tidegatectl compare NEW.json --policy CURRENT.json")
    }
    let current = try loadPolicy(options)
    let new = try Policy.parse(data: try Data(contentsOf: URL(fileURLWithPath: options.paths[0])))
    let found = Strictness.loosenings(from: current, to: new)
    guard !found.isEmpty else {
        print("at least as strict, everywhere")
        return 0
    }
    print("looser:")
    found.forEach { print("  \($0)") }
    return 1
}

/// Whether the installed schedule and lock put this Mac in block_all now,
/// read as the daemon reads them: the installed client, and the policy it
/// loaded (else the installed file). nil when that cannot be asked.
func scheduleDecidesBlock() -> Bool? {
    guard let client = InstallPaths.installedClient() else { return nil }
    var options = Options()
    options.client = client
    let inForce = FileManager.default.fileExists(atPath: InstallPaths.policyInForce)
    options.policyPath = inForce ? InstallPaths.policyInForce : InstallPaths.policy
    guard let agent = try? makeAgent(options), let decision = try? agent.decision() else { return nil }
    return decision.mode == .blockAll
}

/// `blocking`: yes / no / unknown, for the installer's and uninstaller's
/// gates (PfRuleset.blockInForce says why it reads two sources).
/// Read-only: the live signals the gate opens and closes on (docs/08 §6.3).
func runPresence() -> Int32 {
    let idle = PresenceSensor.idleSeconds()
    let assertions = PresenceSensor.assertions()
    let attention = PresenceRule.attention(assertions)
    // Unknown idle time counts as away: the gate fails closed.
    let presence = PresenceRule.presence(
        idleSeconds: idle ?? .infinity, attention: attention, screenLocked: false
    )
    print("idle:      \(idle.map { String(format: "%.1f s", $0) } ?? "unknown")")
    print("attention: \(attention ? "yes" : "no")")
    for assertion in assertions where PresenceRule.attention([assertion]) {
        print("           \(assertion.type) held by \(assertion.holder.map { "\($0)" } ?? "?")")
    }
    print("presence:  \(presence == .present ? "present" : "away") "
          + "(away after \(Int(PresenceRule.idleTimeoutSeconds)) s idle)")
    return 0
}

/// `report`: the daily traffic report from the recorded files, as the menu
/// shows it but without the AI paragraph (that runs in the user's session).
func runReport(_ options: Options) throws -> Int32 {
    let styles = ["simple", "technical", "json"]
    var arguments = options.paths
    let style = arguments.first.flatMap { styles.contains($0) ? $0 : nil } ?? "simple"
    if arguments.first == style { arguments.removeFirst() }
    let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
    let day = arguments.first ?? TrafficRecorder.dayName(yesterday)
    guard arguments.count <= 1, AuditReport.isDayName(day) else {
        throw Failure("usage: tidegatectl report [simple|technical|json] [yyyy-MM-dd]")
    }
    guard let record = TrafficRecorder.load(day: day) else {
        throw Failure("nothing recorded for \(day) (reading \(InstallPaths.trafficDirectory) needs root)")
    }
    let report = AuditReport.build(record, seenBefore: TrafficRecorder.programsSeen(before: day))
    switch style {
    case "technical": print(report.technicalText(), terminator: "")
    case "json":
        print(String(decoding: try ReportJSON.encoder(pretty: true).encode(report), as: UTF8.self))
    default: print(report.simpleText(), terminator: "")
    }
    return 0
}

func runBlocking() -> Int32 {
    let persisted = try? String(contentsOfFile: InstallPaths.anchorFile, encoding: .utf8)
    guard let blocking = PfRuleset.blockInForce(persisted: persisted,
                                                live: try? Pfctl().anchorRules(),
                                                decided: scheduleDecidesBlock()) else {
        print("unknown: reading pf needs root")
        return 2
    }
    print(blocking ? "yes" : "no")
    return blocking ? 0 : 1
}

/// `record-forced install|uninstall --commit`: put a forced override in the
/// ledger. The scripts used to write this JSON themselves; now the ledger
/// has one writer, so its format cannot drift between bash and Swift.
func runRecordForced(_ options: Options) throws -> Int32 {
    guard options.paths.count == 1, ["install", "uninstall"].contains(options.paths[0]) else {
        throw Failure("usage: tidegatectl record-forced install|uninstall --commit")
    }
    makeLedger(options).record(
        LedgerEvent.enforcementCleared,
        detail: ["forced": "true", "by": options.paths[0]]
    )
    print(options.commit ? "recorded" : "would record a forced \(options.paths[0]) (dry run)")
    return 0
}

/// The install locations, for ops/install.sh to read instead of keeping its
/// own copies. One definition of where things go (InstallPaths), printed.
func runPaths() -> Int32 {
    for entry in InstallPaths.shellTable {
        print("\(entry.key)=\(entry.value)")
    }
    return 0
}

/// The commitment layer's actions. The same set, with the same rules about
/// --clients, as the box's `tidegate unlock <action>`: someone who uses both
/// should not have to remember which is which.
enum UnlockAction: String, CaseIterable {
    case status, request, confirm, cancel, emergency

    /// Only the two that START an unlock take a scope. Confirm uses the scope
    /// stored with the request, so accepting --clients there would silently
    /// ignore it.
    var takesScope: Bool { self == .request || self == .emergency }

    /// Changes what the daemon applies, now or once a wait is served.
    var concernsTheDaemon: Bool { self == .request || self == .confirm || self == .emergency }

    func perform(on lock: LockKeeper, scope: Set<String>?, at moment: Instant) throws {
        switch self {
        case .status:    break
        case .request:   _ = try lock.request(scope: scope, at: moment)
        case .confirm:   _ = try lock.confirm(at: moment)
        case .cancel:    _ = try lock.cancel(at: moment)
        case .emergency: _ = try lock.emergency(scope: scope, at: moment)
        }
    }
}

/// The on-demand gate's settings (docs/08). Until the menu's authenticated
/// control exists (docs/08 §10 step 4), this root-only command is the way to
/// turn it on and trust a network.
func runGate(_ options: Options) throws -> Int32 {
    let actions = ["status", "on", "off", "trust", "untrust", "away", "strict", "watch", "remote"]
    let takesArgument = ["away", "strict", "watch", "remote"]
    guard let action = options.paths.first, actions.contains(action),
          options.paths.count == (takesArgument.contains(action) ? 2 : 1) else {
        throw Failure("gate needs one action: \(actions.joined(separator: " | ")) "
                      + "(away and watch take MINUTES, strict and remote take on|off)")
    }
    var settings = GateSettings.load()
    let network = NetworkIdentity.current()
    switch action {
    case "status":
        print("gate:         \(settings.enabled ? "on" : "off")")
        print("this network: " + (network.map(describe) ?? "unknown") + ", "
              + (settings.trusts(network) ? "trusted" : "not trusted"))
        print("trusted:      \(settings.trustedNetworks.count) network(s)")
        print("strict:       \(settings.strictWhilePresent ? "on (servers open on demand, even while you are here)" : "off")")
        print("watching:     " + (settings.watching(at: Date()) ? "until \(settings.watchUntil.map { "\($0)" } ?? "?")" : "no"))
        print("remote:       \(settings.remoteAccess ? "on (SSH and Screen Sharing from anywhere)" : "off")")
        return 0
    // Not setEnabled: the CLI is the test interface, and a test of the gate
    // must not be turned into a week of watching (docs/08 §6.7).
    case "on": settings.enabled = true
    case "off": settings.enabled = false
    case "away":
        let minutes = try parseMinutes(options.paths[1], in: 0...60, orFail: "gate away takes 0 to 60 minutes (0 ends it)")
        settings.forceAwayUntil = ending(afterMinutes: minutes)
    case "strict":
        settings.strictWhilePresent = try onOff(options.paths[1], for: "gate strict")
    case "remote":
        settings.remoteAccess = try onOff(options.paths[1], for: "gate remote")
    case "watch":
        // Minutes, for tests; the menu's watch is a week (GateSettings.watchSeconds).
        let minutes = try parseMinutes(options.paths[1], in: 0...(7 * 24 * 60),
                                  orFail: "gate watch takes 0 to 10080 minutes (0 ends it)")
        settings.watchUntil = ending(afterMinutes: minutes)
    case "trust":
        guard let network else { throw Failure("no network Tidegate can recognise: is this Mac on a local network?") }
        settings.setTrust(true, for: network)
    default:
        if let network { settings.setTrust(false, for: network) }
    }
    guard options.commit else {
        print("dry run — would save: gate \(settings.enabled ? "on" : "off")"
              + "\(settings.strictWhilePresent ? " (strict)" : ""), "
              + "\(settings.trustedNetworks.count) trusted network(s). Add --commit (as root).")
        return 0
    }
    // Root only: turning the gate off opens the internet (docs/08 §8).
    try requireRoot(because: "the gate's settings are root's")
    try settings.save()
    QuickPauseRequest.notifyService()  // load the gate rules now, not in 30 s
    print("saved: gate \(settings.enabled ? "on" : "off"), \(settings.trustedNetworks.count) trusted network(s)")
    return 0
}

// MARK: - Arguments the setting commands share

private func onOff(_ word: String, for command: String) throws -> Bool {
    guard ["on", "off"].contains(word) else { throw Failure("\(command) takes on or off") }
    return word == "on"
}

/// MINUTES as typed, refused outside `range` with `message`.
private func parseMinutes(_ word: String, in range: ClosedRange<Double>, orFail message: String) throws -> Double {
    guard let minutes = Double(word), range.contains(minutes) else { throw Failure(message) }
    return minutes
}

/// When something MINUTES long from now ends; 0 means end it now (nil).
private func ending(afterMinutes minutes: Double) -> Date? {
    minutes == 0 ? nil : Date().addingTimeInterval(minutes * 60)
}

/// Root's files and root's service: a dry run needs neither.
private func requireRoot(because reason: String? = nil) throws {
    guard geteuid() != 0 else { return }
    throw Failure("--commit needs root" + (reason.map { ": \($0)" } ?? ""))
}

private func describe(_ network: NetworkFingerprint) -> String {
    "router \(network.router), \(network.security)" + (network.name.map { ", \"\($0)\"" } ?? "")
}

/// The quick pause from the command line, for tests and for anyone without
/// the menu. Root-only: the file is root's (docs/09, M1).
func runPause(_ options: Options) throws -> Int32 {
    guard let action = options.paths.first, ["on", "off"].contains(action),
          options.paths.count <= (action == "on" ? 2 : 1) else {
        throw Failure("pause needs: on [MINUTES] | off")
    }
    var endsAt: Date?
    if options.paths.count == 2 {
        // Above 0: a pause of no length is a mistake, not an ending.
        let minutes = try parseMinutes(options.paths[1], in: Double.leastNonzeroMagnitude...(24 * 60),
                                  orFail: "pause minutes must be between 0 and 1440")
        endsAt = ending(afterMinutes: minutes)
    }
    let request = QuickPauseRequest(paused: action == "on", endsAt: endsAt)
    guard options.commit else {
        print("dry run — would \(action == "on" ? "pause" : "resume")\(endsAt.map { " until \($0)" } ?? "")")
        return 0
    }
    try requireRoot()
    try request.write(to: InstallPaths.quickPause)
    QuickPauseRequest.notifyService()
    print("\(request.id.uuidString)")
    return 0
}

/// Record which app may use the control channel (Control.swift). Setup runs
/// it; so does re-pairing after the app is rebuilt or updated.
func runPinApp(_ options: Options) throws -> Int32 {
    guard (1...2).contains(options.paths.count), let given = options.paths.first else {
        throw Failure("pin-app needs the app's path, e.g. /Applications/Tidegate.app [REQUIREMENT]")
    }
    let bundle = URL(fileURLWithPath: given).standardizedFileURL.resolvingSymlinksInPath().path
    // From the menu app: its own running code's requirement. That is what is
    // pinned, so swapping the bundle at the path cannot change it; the
    // bundle is checked to match only as a sanity check (docs/09, M2).
    if options.paths.count == 2 {
        let requirement = options.paths[1]
        try CodeIdentity.bundle(bundle, meets: requirement)
        return try pin(requirement, commit: options.commit)
    }
    // By path alone (the command line): only from /Applications, which at
    // least is not a Downloads or build folder.
    guard bundle.hasPrefix("/Applications/"), bundle.hasSuffix(".app") else {
        throw Failure("move the app to /Applications first: \(bundle)")
    }
    return try pin(CodeIdentity.designatedRequirement(ofBundle: bundle), commit: options.commit)
}

/// Pin `requirement` as the only caller the daemon accepts, and restart it.
func pin(_ requirement: String, commit: Bool) throws -> Int32 {
    guard commit else {
        print("dry run — would allow: \(requirement)")
        return 0
    }
    try requireRoot()
    try AtomicFile.write(requirement + "\n", to: InstallPaths.appRequirement, mode: 0o644)
    // The listener reads the pin when it starts.
    _ = try? Subprocess.run("/bin/launchctl", ["kickstart", "-k", InstallPaths.launchdTarget(InstallPaths.label)])
    print("allowed: \(requirement)")
    return 0
}

func runUnlock(_ options: Options) throws -> Int32 {
    let names = UnlockAction.allCases.map(\.rawValue)
    guard let name = options.paths.first, options.paths.count == 1 else {
        throw Failure("unlock needs exactly one action: \(names.joined(separator: " | "))")
    }
    guard let action = UnlockAction(rawValue: name) else {
        throw Failure("unknown unlock action '\(name)'. One of: " + names.joined(separator: ", "))
    }
    let agent = try makeAgent(options)
    guard let lock = agent.lock else { throw Failure("no commitment layer configured") }

    var scope: Set<String>?
    if !options.clients.isEmpty {
        guard action.takesScope else {
            let why = action == .confirm ? " (the scope comes from the request)" : ""
            throw Failure("--clients does not apply to `unlock \(name)`\(why)")
        }
        let unknown = options.clients.filter { agent.policy.clients[$0] == nil }
        guard unknown.isEmpty else {
            throw Failure("unknown client(s): \(unknown.sorted().joined(separator: ", "))")
        }
        scope = Set(options.clients)
    }

    let moment = Instant.now()
    if action != .status {
        guard options.commit else {
            print("DRY RUN — `unlock \(name)` would change the lock. "
                + "Add --commit (as root) to mean it.")
            printLock(lock, agent, at: moment)
            return 0
        }
        try action.perform(on: lock, scope: scope, at: moment)
    }

    printLock(lock, agent, at: moment)
    if action.concernsTheDaemon {
        print("The daemon picks this up within one tick; "
            + "or run `apply --commit` to apply it now.")
    }
    return 0
}

/// nil means every client: an unlock with no --clients.
func describeScope(_ scope: Set<String>?) -> String {
    scope?.sorted().joined(separator: ", ") ?? "every client"
}

func printLock(_ lock: LockKeeper, _ agent: MacAgent, at moment: Instant) {
    guard let state = try? lock.state(at: moment) else {
        print("lock: unreadable")
        return
    }
    let phase = Lock.phase(of: state, at: moment)
    print("lock: \(phase.rawValue)")
    if let remaining = Lock.remainingSeconds(state, at: moment) {
        let minutes = Lock.wholeMinutes(remaining)
        let what = switch phase {
        case .waiting: "until you may confirm"
        case .confirmable: "left to confirm, then the request dies"
        case .granted: "of unlock left"
        case .idle: ""
        }
        print("  \(minutes) min \(what)")
    }
    if let grant = state.grant, phase == .granted {
        print("  for: \(describeScope(grant.scope))\(grant.emergency ? " (emergency)" : "")")
    }
    if let pending = state.pending, phase != .idle, phase != .granted {
        print("  for: \(describeScope(pending.scope))")
    }
    let left = lock.settings.emergencyAllowance - state.emergenciesUsed
    print("  emergencies: \(state.emergenciesUsed) used, \(max(0, left)) left "
        + "(lifetime, never refilled)")
    let gap = lock.emergencyDiscrepancy(state)
    if gap > 0 {
        // The count above already comes from the ledger, so the limit holds.
        // This says somebody went looking for the file.
        print("  WARNING  \(lock.store.path) admits to \(gap) fewer emergency "
            + "unlock(s) than the ledger records. The count above is the "
            + "ledger's, so the limit still holds — but it was reset, replaced "
            + "or damaged.")
    }
    if let decision = try? agent.decision(), decision.isUnlocked {
        print("  this Mac is unlocked despite a \(decision.scheduled.rawValue) schedule")
    }
}

func runLog(_ options: Options) -> Int32 {
    let ledger = Ledger(path: options.ledgerPath)
    // The same reading as the floor (Ledger.records). This used to read the
    // file strictly, so one bad byte printed "nothing has been recorded"
    // while the floor was still counting every emergency in it.
    let records = ledger.records()
    guard !records.isEmpty else {
        print("no readable events in \(ledger.path) — nothing has been recorded")
        return 0
    }
    for record in records.suffix(options.count) {
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        else { continue }
        print(String(decoding: data, as: UTF8.self))
    }
    print("")
    print("\(records.count) event(s) in \(ledger.path). Append-only on purpose: "
        + "it is how a reset emergency count becomes visible.")
    return 0
}

// MARK: - Dispatch

/// Explicit, not a table of closures: these have genuinely different needs,
/// and forcing them into one shape hid a real bug in the Python CLI until it
/// was run by hand.
func main() -> Int32 {
    // A pfctl that exits before reading its ruleset from our pipe would
    // otherwise kill this process with SIGPIPE; the write's error is enough.
    signal(SIGPIPE, SIG_IGN)
    let arguments = Array(CommandLine.arguments.dropFirst())
    do {
        let (command, options) = try parse(arguments)
        if command == "version" {
            print("tidegatectl \(Release.version)")
            return 0
        }
        if options.help || command.isEmpty || command == "help" {
            print(usage)
            return command.isEmpty && !options.help ? 2 : 0
        }
        // One guard rather than a check inside each command: a new command
        // that forgets to refuse --at would be a quiet bypass, and any flag a
        // command ignores is a request it silently does not carry out.
        try refuseUnsafeInvocation(command, options)
        switch command {
        case "validate": return try runValidate(options)
        case "status":   return try runStatus(options)
        case "rules":    return try runRules(options)
        case "apply":    return try runApply(options)
        case "doctor":   return try runDoctor(options)
        case "probe":    return try runProbe(options)
        case "selftest": return try runSelfTest(options)
        case "run":      return try runDaemon(options)
        case "paths":    return runPaths()
        case "trust":    return runTrust(options)
        case "pfconf":   return try runPfConf(options)
        case "blocking": return runBlocking()
        case "presence": return runPresence()
        case "report":   return try runReport(options)
        case "compare": return try runCompare(options)
        case "record-forced": return try runRecordForced(options)
        case "watchdog": return try runWatchdog(options)
        case "unlock":   return try runUnlock(options)
        case "gate":     return try runGate(options)
        case "pin-app":  return try runPinApp(options)
        case "pause":    return try runPause(options)
        case "log":      return runLog(options)
        default:
            printError("unknown command \(command)")
            print(usage)
            return 2
        }
    } catch let error where error is PolicyError || error is Failure {
        // A refusal with a message for the person: exit 2, as for bad usage.
        printError("\(error)")
        return 2
    } catch {
        printError("\(error)")
        return 1
    }
}

func printError(_ message: String) {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
}

exit(main())
