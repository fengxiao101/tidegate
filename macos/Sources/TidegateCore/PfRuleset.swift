// PfRuleset — turns a Mode into pf rules for this Mac.
//
// pf is the only way to drop traffic for every process without Apple's gated
// NetworkExtension entitlement (research doc, macOS section). Layer 1 blocks
// the machine it runs on, so these are OUTBOUND rules: inbound filtering
// would not stop a browser.
//
// Rules go into a named anchor, never the main ruleset — /etc/pf.conf warns
// that flushing it breaks Apple's own nested anchors.
//
// WATCH OUT: an anchor whose rules are loaded but which the main ruleset does
// not reference is never evaluated, and `pfctl -a tidegate -sr` lists the
// rules either way. Nothing here may be read as evidence that packets stop;
// MacAgent's checks are.
//
// RECOVERY, if this strands the machine: stop the daemon and its watchdog
// first, or either one reloads these rules on its next tick.
//     sudo launchctl bootout system/tidegate.watchdog
//     sudo launchctl bootout system/tidegate.daemon
//     sudo pfctl -a tidegate -F rules
// A reboot buys a few minutes either way: macOS comes up with pf disabled,
// so nothing is filtered until one of those jobs turns it back on.

import Foundation

public enum PfRuleset {
    /// The anchor name. Must match the `anchor "tidegate"` line in
    /// /etc/pf.conf or the rules below are inert.
    public static let anchor = "tidegate"

    /// Whether a block is in force, for the install and uninstall gates. The
    /// live anchor alone was not enough: a flush empties it, and the
    /// uninstaller went ahead unrecorded. So also what the schedule and lock
    /// decide (`decided`, as the box asks its scheduler) — or, when that
    /// cannot be asked, the daemon's persisted rules file. Preferring the
    /// schedule matters: a file left behind by the recovery card used to
    /// block a legitimate uninstall long after the window had ended. nil when
    /// nothing says yes and the live rules could not be read (needs root).
    public static func blockInForce(persisted: String?, live: String?,
                                    decided: Bool? = nil) -> Bool? {
        let liveBlocks = live.map(blocks) ?? false
        let otherwise = decided ?? (persisted.map(blocks) ?? false)
        if liveBlocks || otherwise { return true }
        return live == nil ? nil : false
    }

    /// Whether a ruleset — generated, or as `pfctl -s rules` prints it —
    /// blocks anything. The one property worth comparing between the two:
    /// pfctl normalises what it prints (`port 68` comes back `port = 68`), so
    /// comparing text would cry wolf, but block-or-not survives any rewrite.
    public static func blocks(_ text: String) -> Bool {
        ruleLines(text).contains { $0.hasPrefix("block") }
    }

    /// The actual rules in a ruleset: comments and blank lines dropped.
    ///
    /// Needed because the headers talk *about* blocking, so a naive
    /// `contains("block")` matches the prose. Lives here rather than in the
    /// tests, which had the only copy, because `apply` has to ask the same
    /// question of the live anchor to notice a flush.
    public static func ruleLines(_ text: String) -> [String] {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    // GOTCHA: pf consults the state table BEFORE the rules, so a packet that
    // matches an existing state entry is never evaluated against the block at
    // all. Apple's /etc/pf.conf carries no filter rules, only anchor points,
    // so in allow mode nothing here creates state and a block should bite
    // connections that are already open. But a macOS service that inserts its
    // own anchor (Internet Sharing, AirDrop) creates states we do not control.
    // Whether that is a real bypass is measured in the VM, not guessed at
    // here: docs/03, step 13. TODO(phase-3): if states do survive, report them
    // in `doctor` — never flush them silently, because `pfctl -F states` is
    // global and would tear down other software's connections.
    //
    /// Traffic we always let out, with the reason. Every entry is local in
    /// scope: blocking it strands the machine rather than blocking the
    /// internet, which is a different and worse outcome.
    ///
    /// BYPASS: the DHCP rule matches port 68 -> 67 to *any* address, so in
    /// principle it is a channel to the internet. Accepted: the adversary here
    /// is the owner wanting to browse, not malware tunnelling over DHCP.
    private static let safetyRails: [(rule: String, why: String)] = [
        ("pass out quick on lo0 all",
         "loopback — blocking it breaks apps that have nothing to do with the internet"),
        ("pass out quick proto udp from any port 68 to any port 67",
         "DHCP — without it the lease lapses and the machine loses its address"),
        ("pass out quick inet from any to 169.254.0.0/16",
         "IPv4 link-local, cannot be routed off the link"),
        ("pass out quick inet6 from any to fe80::/10",
         "IPv6 link-local, cannot be routed off the link"),
    ]

    private static func header(_ intent: String) -> [String] {
        [
            "# Tidegate — generated. Do not edit; it is overwritten on",
            "# every apply. Loaded with: pfctl -a \(anchor) -f -",
            "# Recover with:            \(InstallPaths.recovery)",
            "#",
            "# \(intent)",
        ]
    }

    /// Rules for `mode`. Pure: no clock, no filesystem, no pfctl, so it is
    /// safe to call for a dry run or a preview.
    /// `note` explains a mode that the schedule alone does not. An `allow`
    /// anchor is indistinguishable from "no block configured", so when it is
    /// the commitment layer's doing, the file has to say so — somebody reading
    /// /etc/pf.anchors/tidegate deserves to know why nothing is blocked.
    public static func build(policy: Policy, mode: Mode, note: String? = nil) -> String {
        let extra = note.map { ["#", "# \($0)"] } ?? []
        func header(_ intent: String) -> [String] {
            PfRuleset.header(intent) + extra
        }
        switch mode {
        case .allow:
            // An empty anchor, not an absent one. Loading "no rules" is how we
            // lift a block; deleting the anchor would leave whatever was there.
            return render(header("Mode: allow — nothing is blocked.") + [
                "# Deliberately empty: loading this is what lifts a block.",
            ])

        case .soft:
            // pf matches addresses, not names, so a domain blocklist cannot be
            // expressed here at all. Saying so in the file beats emitting
            // rules that imply the soft list is in force.
            return render(header(
                "Mode: soft — NOT ENFORCED AT THIS LAYER."
            ) + [
                "# pf matches addresses, not domain names. A soft (domain)",
                "# blocklist needs a DNS layer; this anchor cannot express it.",
                "# The agent reports soft mode as unenforced rather than",
                "# pretending otherwise. TODO(phase-3): DNS layer for the Mac.",
            ])

        case .blockAll:
            // Order is load-bearing. `quick` means "first match wins and stop",
            // so the exceptions come FIRST and the block is the last word.
            //
            // The block is quick for a reason worth knowing: pf.conf(5) says a
            // matching quick rule is final and "abort[s] the evaluation of the
            // rules in other anchors and the main ruleset". Without quick, our
            // block would merely be the last match *so far*, and any `pass` in
            // an anchor evaluated after ours — including ones macOS services
            // insert at runtime — would quietly let the packet out.
            return render(
                header("Mode: block_all — every outbound packet except the rails below.")
                + safetyRails.flatMap { ["# \($0.why)", $0.rule] }
                + exemptionRules(policy)
                + [
                    "# Final: nothing after this, here or in any later anchor,",
                    "# is reached for a packet that gets this far.",
                    "block drop out quick all",
                ]
            )
        }
    }

    /// The strictest ruleset we can state without consulting the policy.
    /// Used when we cannot work out what *should* be blocked: over-blocking
    /// loudly beats under-blocking quietly.
    public static func buildPanic() -> String {
        render(
            header("FAILED CLOSED — could not determine the policy, so everything is blocked.")
            // Only loopback. No DHCP rail: a machine that cannot renew its
            // lease is more blocked, which is the safe direction here, and the
            // owner is meant to notice this state rather than live in it.
            + ["pass out quick on lo0 all"]
            + ["block drop out quick all"]
        )
    }

    /// Destinations the policy exempts, one rule each. Sorted so the output is
    /// stable and "did the ruleset change?" stays a text comparison.
    ///
    /// BYPASS: an exempt destination is reachable on every port, so any device
    /// there that reaches the internet can relay it back (a proxy app on a
    /// phone). validate warns about every range; docs/policy.md says why.
    private static func exemptionRules(_ policy: Policy) -> [String] {
        guard !policy.exemptDestinations.isEmpty else { return [] }
        let rules = policy.exemptDestinations
            .map { "pass out quick \($0.family == 4 ? "inet" : "inet6") from any to \($0.value)" }
            .sorted()
        return ["# Exempted by the policy."] + rules
    }

    private static func render(_ lines: [String]) -> String {
        lines.joined(separator: "\n") + "\n"
    }
}
