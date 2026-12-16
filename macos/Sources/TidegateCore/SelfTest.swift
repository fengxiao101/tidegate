// SelfTest — proves, or fails to prove, that the rules stop packets.
//
// The Tidegate box can only report what it meant to do; it is not the
// machine being blocked. Here they are the same computer, so we can load a
// block, try to reach the internet, and watch it fail. That is the only
// evidence that counts.
//
// WATCH OUT: this deliberately cuts the network for a few seconds. The rules
// the schedule wants go back straight after the probes, which cannot throw
// (a load that fails throws before changing anything) — but a SIGKILL
// during the test leaves the block loaded.
//
// GOTCHA: the daemon re-applies the schedule's rules every tick (30 s), and
// a tick mid-test would lift the test's block: a false NOT ENFORCED. So the
// test holds a lease while its block is loaded, and the daemon skips its
// ticks until it ends (SelfTestLease below, docs/09 E3).
//
// RECOVERY: InstallPaths.recovery — stop both jobs first, then flush.

import Foundation

public struct SelfTestReport: Sendable {
    public enum Verdict: String, Sendable {
        /// Reachable before, unreachable while blocked: the rules work.
        case proven
        /// Still reachable while blocked. The block does not block.
        case notEnforced
        /// Nothing was reachable to begin with, so there was nothing to stop.
        case alreadyOffline
        /// Blocked fine but connectivity did not come back; we may have left
        /// the machine worse than we found it.
        case notRestored
        /// Could not run the destructive part at all (no root, or dry run).
        case notRun
    }

    public let verdict: Verdict
    public let before: Survey
    public let during: Survey
    public let after: Survey
    /// What a process we did not write saw while the block was loaded. Our
    /// own sockets being stopped is not evidence about anyone else's.
    public let duringOtherProcess: ExternalProbe.Result
    /// What a connection opened BEFORE the block saw while it was loaded.
    /// A different question from the surveys: those open fresh connections,
    /// and pf lets packets matching an existing state entry skip the rules.
    public let establishedDuring: HeldConnection.Attempt
    public let note: String

    init(
        verdict: Verdict,
        before: Survey,
        during: Survey,
        after: Survey,
        duringOtherProcess: ExternalProbe.Result = .unavailable("not reached"),
        establishedDuring: HeldConnection.Attempt = .failed("not reached"),
        note: String
    ) {
        self.verdict = verdict
        self.before = before
        self.during = during
        self.after = after
        self.duringOtherProcess = duringOtherProcess
        self.establishedDuring = establishedDuring
        self.note = note
    }

    public var ok: Bool { verdict == .proven }
}

public struct SelfTest {
    public let agent: MacAgent
    public let targets: [ProbeTarget]
    public let timeout: TimeInterval

    /// Where to hold the lease that keeps the daemon off the test's block;
    /// nil (tests, no daemon) holds none.
    let leasePath: String?

    /// Injected so tests can script what is reachable when.
    let probe: ([ProbeTarget], TimeInterval) -> Survey

    /// Surveys after restoring before calling it not restored, and the wait
    /// between them. With the gate on, restoring reloads our anchor, which
    /// empties the gate's tables; only the daemon's next tick refills them,
    /// about a second after it is woken. 4 × 2 s covers that with room;
    /// fewer read as NOT RESTORED in the VM (docs/09 E3).
    static let restoreSurveys = 4
    static let restoreRetrySeconds: UInt32 = 2

    public init(
        agent: MacAgent,
        targets: [ProbeTarget] = ProbeTarget.defaults,
        timeout: TimeInterval = 3,
        leasePath: String? = nil
    ) {
        self.init(agent: agent, targets: targets, timeout: timeout, leasePath: leasePath,
                  probe: { ConnectivityProbe.survey($0, timeout: $1) })
    }

    init(agent: MacAgent, targets: [ProbeTarget], timeout: TimeInterval, leasePath: String?,
         probe: @escaping ([ProbeTarget], TimeInterval) -> Survey) {
        self.agent = agent
        self.targets = targets
        self.timeout = timeout
        self.leasePath = leasePath
        self.probe = probe
    }

    private func survey() -> Survey {
        probe(targets, timeout)
    }

    /// Survey until something answers, a few times: see restoreSurveys.
    private func surveyUntilRestored() -> Survey {
        var after = survey()
        var surveys = 1
        while !Self.anyReachable(after) && surveys < Self.restoreSurveys {
            sleep(Self.restoreRetrySeconds)
            after = survey()
            surveys += 1
        }
        return after
    }

    private static func anyReachable(
        _ results: Survey
    ) -> Bool {
        results.contains { $0.reachable }
    }

    /// Everything that still got out while the block was loaded.
    ///
    /// Pure, and separate from `run`, because this is the judgement the whole
    /// command exists to make and it must be testable without cutting the
    /// network. Three independent sources, because a block can fail at each
    /// one separately: fresh connections from this process, a process we did
    /// not write (pf has been reported to miss those — ExternalProbe), and a
    /// connection that was already open (HeldConnection).
    ///
    /// Only `.responded` counts as a leak. `.closed` means the far end hung
    /// up, which is not evidence of blocking and must not be read as either.
    static func leaks(
        during: Survey,
        other: ExternalProbe.Result,
        established: HeldConnection.Attempt = .failed("not checked")
    ) -> [String] {
        var out = during.filter(\.reachable).map(\.target.label)
        if other == .reachable { out.append("another process (curl)") }
        if case .responded = established {
            out.append("a connection opened before the block")
        }
        return out
    }

    /// What the test would do, without touching the network.
    public func plan() throws -> SelfTestReport {
        let text = PfRuleset.build(policy: agent.policy, mode: .blockAll)
        try agent.pfctl.check(text)
        let before = survey()
        return SelfTestReport(
            verdict: .notRun,
            before: before,
            during: [], after: [],
            note: "Dry run. pf accepts the block ruleset and "
            + "\(before.filter(\.reachable).count)/\(before.count) targets are "
            + "reachable now. Re-run with --commit (as root) to prove the block."
        )
    }

    /// Load a full block, confirm nothing gets out, then restore.
    ///
    /// `restore` is the caller's job to supply, because only it knows what
    /// should be in force afterwards — the schedule's current ruleset, not
    /// necessarily an empty anchor.
    /// `afterRestore` runs once the lease is released: the CLI wakes the
    /// daemon there, so the gate is refilled without waiting for a tick.
    public func run(restore: () throws -> Void,
                    afterRestore: () -> Void = {}) throws -> SelfTestReport {
        let before = survey()
        guard SelfTest.anyReachable(before) else {
            // Without a working connection first, "unreachable" afterwards
            // proves nothing at all. Refusing to claim success here is the
            // whole reason the test probes three times.
            return SelfTestReport(
                verdict: .alreadyOffline, before: before, during: [], after: [],
                note: "Nothing was reachable before the test, so blocking it "
                + "proves nothing. Connect first, then re-run."
            )
        }

        // Opened and exercised BEFORE the block, so that "it went quiet" has a
        // baseline. Without a reply on this connection first, its silence
        // during the block proves nothing — the far end may simply have hung
        // up — so a missing baseline disqualifies the whole established-
        // connection question rather than passing it.
        let held = HeldConnection.open(timeout: timeout)
        let baseline = held?.exchange(timeout: timeout)
            ?? .failed("could not open a connection to hold")
        defer { held?.close() }

        var during: Survey = []
        var other = ExternalProbe.Result.unavailable("not reached")
        var established = HeldConnection.Attempt.failed("no working connection beforehand")
        var restoreFailure: Error?
        // Taken first, so no tick lands between the load and the probes. Not
        // fatal if it cannot be written: the race it prevents is a false
        // NOT ENFORCED, never a false PROVEN.
        if let leasePath {
            try? SelfTestLease.take(until: Date().addingTimeInterval(SelfTestLease.testSeconds), path: leasePath)
        }
        defer { leasePath.map(SelfTestLease.release(path:)) }
        // A failed load throws from here having changed nothing; once it has
        // loaded, nothing before restore() can throw.
        try agent.pfctl.load(PfRuleset.build(policy: agent.policy, mode: .blockAll))
        // As every block starts (MacAgent.apply): without it, connections
        // the gate let through carry on, and the held one proves it. A
        // failure here is not hidden: the held connection then reports it.
        try? agent.pfctl.cutOpenConnections()
        during = survey()
        other = ExternalProbe.run(timeout: Int(timeout))
        if case .responded = baseline {
            established = held?.exchange(timeout: timeout) ?? .failed("closed early")
        }
        do { try restore() } catch { restoreFailure = error }
        // The daemon back in before waiting on it: it refills the gate.
        leasePath.map(SelfTestLease.release(path:))
        afterRestore()

        let after = surveyUntilRestored()

        let leaked = SelfTest.leaks(during: during, other: other, established: established)
        if !leaked.isEmpty {
            return SelfTestReport(
                verdict: .notEnforced, before: before, during: during, after: after,
                duringOtherProcess: other, establishedDuring: established,
                note: "Still reachable while blocked: \(leaked.joined(separator: ", ")). "
                + "The rules are loaded but not stopping traffic — check that "
                + "pf is enabled and that the main ruleset references the "
                + "\(PfRuleset.anchor) anchor."
            )
        }

        if !SelfTest.anyReachable(after) {
            return SelfTestReport(
                verdict: .notRestored, before: before, during: during, after: after,
                duringOtherProcess: other, establishedDuring: established,
                note: "The block worked, but connectivity did not come back"
                + (restoreFailure.map { " (restore failed: \($0))" } ?? "")
                + ". Recover with: \(InstallPaths.recovery)"
            )
        }

        return SelfTestReport(
            verdict: .proven, before: before, during: during, after: after,
            duringOtherProcess: other, establishedDuring: established,
            note: "Reachable before, unreachable while blocked — new "
            + "connections from this process, new connections from curl, and "
            + "a connection that was already open (\(established.label)) — "
            + "and reachable again after. The rules stop packets on this "
            + "machine."
        )
    }
}

/// While `selftest` has its block loaded, the daemon skips its ticks, which
/// would otherwise put the schedule's rules back mid-test (docs/09 E3).
///
/// A root-only file holding a deadline. Past the deadline, or further ahead
/// than any test lasts, or unreadable, it is ignored: a test killed halfway
/// cannot keep the daemon away for longer than that, and the next tick then
/// restores the schedule.
public enum SelfTestLease {
    /// Probes take three timeouts of 3 s each, plus curl's: 90 s is ample.
    public static let testSeconds: TimeInterval = 90
    /// The longest lease honoured, whatever the file says.
    public static let maximumSeconds: TimeInterval = 120

    struct Lease: Codable { let until: Date }

    public static func take(until deadline: Date, path: String = InstallPaths.selfTestLease) throws {
        try AtomicFile.writeJSON(Lease(until: deadline), to: path, mode: 0o600)
    }

    public static func release(path: String = InstallPaths.selfTestLease) {
        try? FileManager.default.removeItem(atPath: path)
    }

    public static func isHeld(at now: Date, path: String = InstallPaths.selfTestLease) -> Bool {
        guard let data = FileManager.default.contents(atPath: path),
              let lease = try? JSONDecoder().decode(Lease.self, from: data) else { return false }
        let left = lease.until.timeIntervalSince(now)
        return left > 0 && left <= maximumSeconds
    }
}
