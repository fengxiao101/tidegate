// tidegatectl — the hands-on face of Layer 1.
//
// Thin on purpose: every decision lives in TidegateCore so the daemon and
// this tool cannot disagree about whether the Mac is blocked.
//
// Argument parsing is hand-rolled rather than swift-argument-parser. The
// daemon runs as root and unattended, so a dependency is a liability for the
// same reason the box sticks to Python's standard library.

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
        ledger: makeLedger(options)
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
    let applied = try agent.apply(commit: options.commit)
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
    let checks = agent.checks()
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
    let test = SelfTest(agent: agent)

    let report: SelfTestReport
    if options.commit {
        print("Cutting the network for a few seconds. "
              + "If this is interrupted, recover with:")
        print("  \(InstallPaths.recovery)")
        report = try test.run(restore: {
            // Back to whatever the schedule says, not to "no rules" — the
            // test must not become a way to unblock.
            _ = try agent.apply(commit: true)
        })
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

/// Timestamped so launchd's log is readable. No logging framework: this
/// writes to stdout and launchd captures it, which is all a daemon needs.
func log(_ message: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    print("\(stamp)  \(message)")
    // Line-buffered when piped to a file, so a crash doesn't lose the last
    // thing we said before it.
    fflush(stdout)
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
func tick(_ agent: MacAgent, commit: Bool) -> String {
    do {
        let applied = try agent.apply(commit: commit)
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
        return state
    } catch {
        return "ERROR  tick failed: \(error)"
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

    let stop = DispatchSemaphore(value: 0)
    // Default disposition off first, or the process dies before the source
    // ever sees the signal.
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let sources = [SIGTERM, SIGINT].map { number -> DispatchSourceSignal in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { stop.signal() }
        source.resume()
        return source
    }
    defer { sources.forEach { $0.cancel() } }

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

        if let agent {
            let state = tick(agent, commit: options.commit)
            // Only on change: a line every 30 seconds would bury the events
            // that matter.
            if state != lastState {
                log("state: \(state)")
                lastState = state
            }
        }

        // Wake for the next window boundary if it comes before the interval.
        var minutesUntilChange: Int?
        if let agent {
            minutesUntilChange = try? agent.policy.minutesUntilModeChange(for: agent.clientKey)
        }
        let seconds = DaemonTick.secondsUntilNextWake(
            now: Date(),
            minutesUntilChange: minutesUntilChange,
            intervalSeconds: options.intervalSeconds
        )
        if stop.wait(timeout: .now() + .seconds(seconds)) == .success {
            break
        }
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
            log("WATCHDOG  dry run, would apply: \(tick(agent, commit: false))")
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
        log("WATCHDOG  state: \(tick(agent, commit: true))")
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

/// The commitment layer. Mirrors the box's `tidegate unlock <action>`
/// exactly — same actions, same rules about --clients — because someone who
/// uses both should not have to remember which is which.
/// `unlock`'s actions: the same set, with the same rules, as the box's
/// `tidegate unlock <action>`.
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
        case "compare": return try runCompare(options)
        case "record-forced": return try runRecordForced(options)
        case "watchdog": return try runWatchdog(options)
        case "unlock":   return try runUnlock(options)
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
