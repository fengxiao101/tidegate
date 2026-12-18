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
    ///
    /// The on-demand gate's ruleset is not counted: it is a voluntary
    /// security setting, not a commitment, so it must not make the installer
    /// or uninstaller refuse as a scheduled block would.
    public static func blocks(_ text: String) -> Bool {
        let rules = ruleLines(text)
        if rules.contains(where: { $0.contains("<\(gateTable)>") }) { return false }
        return rules.contains { $0.hasPrefix("block") }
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
        (loopbackRail,
         "loopback — blocking it breaks apps that have nothing to do with the internet"),
        (alwaysPass("proto udp from any port 68 to any port 67"),
         "DHCP — without it the lease lapses and the machine loses its address"),
        (alwaysPass("inet from any to 169.254.0.0/16"),
         "IPv4 link-local, cannot be routed off the link"),
        (alwaysPass("inet6 from any to fe80::/10"),
         "IPv6 link-local, cannot be routed off the link"),
    ]

    /// In every ruleset that blocks, the panic one included.
    static let loopbackRail = alwaysPass("on lo0 all")

    /// GOTCHA: a bare `pass` means `flags S/SA keep state` in pf: it matches
    /// only a connection's first packet. A server's reply goes OUT too, and on
    /// lo0 even a local server's replies do, so they fell through to the block
    /// and localhost broke (measured in the VM, 2026-12-14). `no state` passes
    /// every packet to these destinations, whoever opened the connection.
    private static func alwaysPass(_ match: String) -> String {
        "pass out quick \(match) no state"
    }

    private static func header(_ intent: String) -> [String] {
        [
            "# Tidegate — generated. Do not edit; it is overwritten on",
            "# every apply. Loaded with: pfctl -a \(anchor) -f -",
            "# Recover with:            \(InstallPaths.recovery)",
            "#",
            "# \(intent)",
        ]
    }

    /// The header, then `note`: why this mode, when the schedule alone does
    /// not say (an `allow` the commitment layer chose looks like no block).
    private static func header(_ intent: String, note: String?) -> [String] {
        header(intent) + (note.map { ["#", "# \($0)"] } ?? [])
    }

    /// Each rail with its reason above it, so the file explains itself.
    private static var safetyRailLines: [String] {
        safetyRails.flatMap { ["# \($0.why)", $0.rule] }
    }

    /// Rules for `mode`. Pure: no clock, no filesystem, no pfctl, so it is
    /// safe to call for a dry run or a preview.
    /// `note` explains a mode that the schedule alone does not. An `allow`
    /// anchor is indistinguishable from "no block configured", so when it is
    /// the commitment layer's doing, the file has to say so — somebody reading
    /// /etc/pf.anchors/tidegate deserves to know why nothing is blocked.
    public static func build(policy: Policy, mode: Mode, note: String? = nil) -> String {
        func header(_ intent: String) -> [String] {
            PfRuleset.header(intent, note: note)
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
                + safetyRailLines
                + exemptionRules(policy)
                + [
                    "# Final: nothing after this, here or in any later anchor,",
                    "# is reached for a packet that gets this far.",
                    "block drop out quick all",
                ]
            )
        }
    }

    // MARK: - The on-demand gate (docs/08 §6.1)

    /// pf table holding "the whole internet" while the gate is open, and
    /// nothing while it is closed. A table changes in one kernel call with
    /// no reload, so opening on a key press is fast. Empty means closed: a
    /// table lost in a reload fails closed, never open.
    public static let gateTable = "tidegate_open"

    /// What the table holds while open: the whole internet as two halves
    /// per family, avoiding any special case pf might have for /0.
    public static let gateOpenAddresses = ["0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"]

    /// pf table holding the private ranges while this Mac is on a network
    /// the user trusts (docs/08 §7), and nothing otherwise. A table, so
    /// moving between home and a café needs no reload; empty means untrusted.
    public static let lanTable = "tidegate_lan"
    /// What a trusted network opens: private ranges, link-local, and the
    /// multicast and broadcast addresses that discovery uses (AirPlay,
    /// printers, SSDP), which break while away or in Strict without them.
    public static let privateRanges = rfc1918 + [
        "169.254.0.0/16", "224.0.0.0/4", "255.255.255.255", "fc00::/7", "fe80::/10", "ff00::/8",
    ]
    /// The IPv4 private networks (RFC 1918), the core every local-network
    /// list here starts from. (dhcpServers spells them out: its line is a
    /// mutation anchor.)
    static let rfc1918 = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]
    /// Where a DHCP server may be: private ranges and carrier-grade NAT,
    /// plus the one this network's lease named (`dhcpTable`).
    static let dhcpServers = "10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, <\(dhcpTable)>"

    /// pf table: the DHCP server that gave this Mac its lease (`ipconfig
    /// getoption IF server_identifier`), so a Mac plugged straight into a
    /// modem whose server has a public address still renews (docs/09, G13).
    /// BYPASS: one more address for the DHCP channel, but only the one the
    /// network itself named, not any server a program picks.
    public static let dhcpTable = "tidegate_dhcp"

    /// pf table: networks of this Mac's own virtual machines (UTM, Lima,
    /// Docker with vmnet), found on bridges whose members are all `vmenet`
    /// interfaces (NetworkIdentity.virtualMachineNetworks). Without it a VM
    /// and its Mac could reach each other only on a trusted network (G12).
    public static let vmTable = "tidegate_vms"
    /// The bridges macOS makes for VM networks: bridge100 upward (measured
    /// 2026-12-15: bridge100 with member vmenet0). Rules name them, so a
    /// packet on Wi-Fi claiming a VM's address matches nothing. A name that
    /// does not exist yet parses and matches nothing (pfctl -n, measured).
    static let vmBridges = "{ " + (100...103).map { "bridge\($0)" }.joined(separator: ", ") + " }"

    /// pf table: the whole internet while "Allow remote access" is on, empty
    /// otherwise, like `gateTable`. Off by default: incoming is the one
    /// thing the gate always refuses.
    public static let remoteTable = "tidegate_remote"
    /// SSH (Remote Login) and Screen Sharing: the two ways into a Mac that
    /// System Settings > Sharing offers and people use from afar.
    static let remoteAccessPorts = "{ 22, 5900 }"

    /// The sub-ruleset (an anchor inside ours) holding one rule per
    /// connection the gate let through while closed (AwayGate.swift). Not a
    /// table of addresses: an address in a table was open to EVERY program,
    /// so malware could have a trusted app open its server and then use the
    /// opening itself (review, 2026-12-15). A rule names one connection.
    /// Its full path is "tidegate/tidegate_away"; pf logs it by this name.
    public static let awayAnchor = "tidegate_away"

    /// Whether a pf log record's anchor name is this gate's.
    public static func isOurs(ruleset: String) -> Bool {
        ruleset == anchor || ruleset == awayAnchor
    }

    /// The rule that lets exactly one connection through: this Mac's address
    /// and port, the server's address and port. The kernel's retry of that
    /// connection matches it; nothing else can (TCP allows one socket per
    /// such four, and the program holding it is the one the gate allowed).
    /// `keep state`: the connection outlives the rule.
    public static func connectionRule(_ connection: OpenConnection) -> String {
        let family = connection.remoteAddress.contains(":") ? "inet6" : "inet"
        let proto = connection.transport == .tcp ? "tcp" : "udp"
        return "pass out log quick \(family) proto \(proto) from \(connection.localAddress) port "
            + "\(connection.localPort) to \(connection.remoteAddress) port \(connection.remotePort) keep state"
    }

    /// The system's own name servers (`scutil --dns`). Name lookups may go
    /// only there, so data cannot leave by asking a resolver an attacker
    /// runs (DNS tunnelling). The daemon keeps it current per network.
    public static let resolverTable = "tidegate_dns"

    /// The gate's rules. Local plumbing always; the local network only
    /// when trusted; name lookups to the system's resolvers and Apple's
    /// network always (push, updates, time, Find My); everything else only
    /// through the open table, or, while closed, one connection's own rule
    /// (AwayGate.swift); nothing starting from outside.
    ///
    /// Unlike the other rulesets this one blocks INBOUND too, so each rule
    /// says which way it goes. Only this Mac's own links (loopback, AirDrop)
    /// pass both ways without saying. Connections open when the gate closes
    /// keep their pf state and finish: closing stops new ones, cuts nothing.
    ///
    /// BYPASS: lookups to the system's own resolvers still carry data out
    /// (they forward anything). Narrower than any resolver at all.
    ///
    /// `log` on the gate's rules: a dropped attempt is how the daemon hears
    /// a trusted app asking while you are away, and the passes and drops
    /// together are the daily traffic report (BlockedAttempts.swift). With
    /// `keep state` pf logs only a connection's first packet, so the cost is
    /// one record per connection, not per packet.
    public static func buildGate(policy: Policy) -> String {
        // Every rule has a direction, except those bound to an interface
        // that never leaves this Mac or this link. A rule like
        // "from <lan> to any" with no direction matches the Mac's OWN
        // packets, since its address is a local one: on a trusted network
        // that opened everything, both ways (review, 2026-12-15).
        let ownLinks = ["on lo0 all", "on { awdl0, llw0 } all"].map(bothWays)  // AirDrop's links
        let neighbours = [
            "# Link-local neighbours: this Mac may reach them and hear back;",
            "# they may not start anything (on a café network they are strangers).",
            "pass out quick inet to 169.254.0.0/16 keep state",
            "pass out quick inet6 to fe80::/10 keep state",
            "# Bonjour (mDNS), multicast only, both ways.",
            bothWays("proto udp from any to { 224.0.0.251, ff02::fb } port 5353"),
            "# DHCP: asks go to the broadcast address, a private server or the one",
            "# this lease named; answers come only from those. Any server at all",
            "# would be a two-way UDP channel for any program that binds port 68.",
            "pass out quick inet proto udp from any port 68 to { 255.255.255.255, \(dhcpServers) } port 67 no state",
            "pass in quick inet proto udp from { \(dhcpServers), 169.254.0.0/16 } port 67 to any port 68 no state",
            "pass out quick inet6 proto udp from any port 546 to ff02::1:2 port 547 no state",
            "pass in quick inet6 proto udp from fe80::/10 port 547 to any port 546 no state",
            "# ICMPv6 errors (incl. Packet Too Big), neighbour discovery and",
            "# multicast listener messages: IPv6 breaks without them (RFC 4890).",
            bothWays("inet6 proto ipv6-icmp all icmp6-type { 1, 2, 3, 4, 130, 131, 132, 133, 134, 135, 136, 137, 143 }"),
        ]
        let trusted = [
            "pass out quick to <\(lanTable)> no state",
            "pass in quick from <\(lanTable)> no state",
        ]
        // A VM's traffic to the internet also arrives here first; passing
        // it in is right, since its way out (on Wi-Fi) is gated like any
        // other. BYPASS: a VM can connect to services on this Mac. It is
        // software the user chose to run, on this Mac.
        let virtualMachines = [
            "# This Mac's own virtual machines, on their bridges only (G12).",
            "pass out quick on \(vmBridges) to <\(vmTable)> keep state",
            "pass in quick on \(vmBridges) from <\(vmTable)> to any keep state",
        ]
        let remoteAccess = [
            "# Remote Login and Screen Sharing from anywhere, only while <\(remoteTable)>",
            "# is filled (the menu's \"Allow remote access\", off by default).",
            "pass in log quick proto tcp from <\(remoteTable)> to any port \(remoteAccessPorts) keep state",
        ]
        return render(
            header("Mode: on-demand gate — open only while the table <\(gateTable)> is filled.")
            + [gateTable, lanTable, resolverTable, dhcpTable, vmTable, remoteTable].map { "table <\($0)> persist" }
            + ["# This Mac itself, and AirDrop's own links."] + ownLinks
            + [
                "# Name lookups to the system's resolvers only, on any network: any",
                "# other resolver could be an attacker's (DNS tunnelling). Before the",
                "# local network, so lookups to the router are logged too.",
                "pass out log quick proto { tcp, udp } from any to <\(resolverTable)> port 53 keep state",
                "block drop out log quick proto { tcp, udp } from any to any port 53",
              ]
            + neighbours
            + ["# The local network, only while <\(lanTable)> is filled (a trusted network)."]
            + trusted
            + virtualMachines
            + remoteAccess
            + [
                "# While closed: single connections the gate allowed, one rule each.",
                "# Apple's network is among them, for macOS's own services only (G14).",
                "anchor \"\(awayAnchor)\"",
              ]
            + exemptionRules(policy, logged: true)
            + [
                "# Open: the daemon fills this table while someone is using the Mac.",
                "pass out log quick from any to <\(gateTable)> keep state",
                "# Closed: new connections out (the daemon hears who asked), and",
                "# anything starting from outside.",
                "block drop out log quick all",
                "block drop in log quick all",
            ]
        )
    }

    /// Stateless, both directions: for traffic that must always flow under a
    /// ruleset that also blocks inbound (see `alwaysPass` for why no state).
    private static func bothWays(_ match: String) -> String {
        "pass quick \(match) no state"
    }

    /// A voluntary pause keeps private-network traffic working while dropping
    /// public internet traffic. This is intentionally easier to bypass than a
    /// locked block: another local device can act as a proxy. The menu bar
    /// uses it only when it is adding a block, never in place of a scheduled
    /// or locked block_all decision.
    public static func buildQuickPause(policy: Policy, note: String? = nil) -> String {
        let localNetworks = ["# Private and local networks stay available during a quick pause."]
            + (rfc1918.map { "inet from any to \($0)" } + [
                "inet from any to 224.0.0.0/24",
                "inet6 from any to fc00::/7",
                "inet6 from any to ff02::/16",
            ]).map(alwaysPass)
        return render(
            header("Mode: quick pause — public internet blocked; local network available.", note: note)
            + safetyRailLines
            + localNetworks
            + exemptionRules(policy)
            + [
                "# Public destinations that reach this point are paused.",
                "block drop out quick all",
            ]
        )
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
            + [loopbackRail]
            + ["block drop out quick all"]
        )
    }

    /// Destinations the policy exempts, one rule each. Sorted so the output is
    /// stable and "did the ruleset change?" stays a text comparison.
    ///
    /// BYPASS: an exempt destination is reachable on every port, so any device
    /// there that reaches the internet can relay it back (a proxy app on a
    /// phone). validate warns about every range; docs/policy.md says why.
    /// `logged`: the gate logs them for the daily report, like its own rules.
    private static func exemptionRules(_ policy: Policy, logged: Bool = false) -> [String] {
        guard !policy.exemptDestinations.isEmpty else { return [] }
        let pass = logged ? "pass out log quick" : "pass out quick"
        let rules = policy.exemptDestinations
            .map { "\(pass) \($0.family == 4 ? "inet" : "inet6") from any to \($0.value)" }
            .sorted()
        return ["# Exempted by the policy."] + rules
    }

    private static func render(_ lines: [String]) -> String {
        lines.joined(separator: "\n") + "\n"
    }
}
