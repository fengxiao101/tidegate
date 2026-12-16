// Pfctl — the only place this package runs pfctl.
//
// Mirrors the Linux layer's proc.py: one choke point per tool, so "what can
// this program execute?" has a short answer, and so tests can swap it out.
// The others: Launchctl.swift, and ExternalProbe.swift's curl.
//
// GOTCHA: pfctl prints a warning about -f flushing the main ruleset on EVERY
// run of `-f`, successes included. The exit status is the only signal; a test
// that keyed on stderr being empty would fail on valid input.
//
// GOTCHA, and the important one: loading rules does not mean they are in
// force. macOS boots with pf DISABLED — /etc/pf.conf is loaded at startup by
// com.apple.pfctl with `-f` and no `-e`, and pf.conf's own header says each
// component must enable it with -E. So rules can be loaded, referenced by the
// main ruleset, and completely ignored. `enableIfNeeded` is what closes that.

import Foundation

public struct PfctlError: Error, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// The bits of pfctl that MacAgent needs, so a test can supply a version
/// that fails on demand. Fail-closed is the most important behaviour in the
/// package and an untestable one would be a claim, not a fact.
/// The gate's one fast operation, apart from PfLoader so fakes that do not
/// care about the gate need not implement it.
/// Writes the gate's pf tables (PfRuleset.buildGate reads them). One call
/// per table: GateController.State.tables says what each should hold.
public protocol GateSwitch: Sendable {
    /// Replace `table`'s contents with `addresses`; empty empties it.
    func fill(_ table: String, with addresses: [String]) throws
}

public protocol PfLoader: Sendable {
    var executable: String { get }
    var isAvailable: Bool { get }
    func check(_ ruleset: String) throws
    func load(_ ruleset: String) throws
    func persist(_ ruleset: String) throws
    func persistedRuleset() -> String?
    func configReferencesAnchor() throws -> Bool
    func configLoadsAnchorFile() throws -> Bool
    /// The live main ruleset, one rule per line. Root only.
    func mainRulesetRules() throws -> [String]
    /// What is loaded in OUR anchor right now, as pf reports it. Root
    /// only. Asked before every load, to notice a flush we are about to
    /// paper over — a load is a full replacement, so afterwards the
    /// anchor looks identical whether or not it had been emptied.
    func anchorRules() throws -> String
    /// `ruleset`'s rules as pf prints them, the form `anchorRules` uses
    /// ("port 68" reads back as "port = 68"). Table declarations are left
    /// out: a live listing does not show them. Needs no root.
    func normalized(_ ruleset: String) throws -> [String]
    /// End every connection pf is tracking (`-F states`). Root only.
    /// GOTCHA: packets of a connection pf already tracks skip the rules, so
    /// a block loaded over the gate's `keep state` passes stops only NEW
    /// connections; ones opened while the gate was open carry on (VM run 5,
    /// 2026-12-16). macOS's pfctl cannot pick states by rule, so all go.
    func cutOpenConnections() throws
    /// Is pf filtering at all? Root only.
    func isEnabled() throws -> Bool
    /// Turn pf on if it is off. True if this call is what turned it on.
    @discardableResult func enableIfNeeded() throws -> Bool
    /// Reload the main config from disk. Root only, and narrow — see the
    /// implementation's note on when it is safe to call.
    func reloadMainConfig() throws
}

extension PfLoader {
    /// Every enforcing load goes through here (selftest's temporary block is
    /// the one load that is never written down). Persist first: if the
    /// process dies between the two, the file is ahead of the live anchor and
    /// the next boot applies it — erring towards blocked. The other order
    /// would leave the file behind the live rules, so a reboot would UNDO a
    /// block.
    public func persistThenLoad(_ ruleset: String) throws {
        try persist(ruleset)
        try load(ruleset)
    }
}

public extension PfLoader {
    /// Whether the LIVE main ruleset evaluates our anchor.
    ///
    /// The question that matters: rules in an unreferenced anchor are loaded
    /// and never evaluated, so listing our rules is not evidence that
    /// anything is filtered.
    func mainRulesetReferencesAnchor() throws -> Bool {
        try mainRulesetRules().contains { $0.contains(PfConf.anchorLine) }
    }

    /// Rules that can end evaluation before pf ever reaches our anchor.
    ///
    /// A `pass ... quick` ahead of us is final (pf.conf(5)), so it is a hole
    /// our own rules cannot close, whatever they say. macOS services insert
    /// anchors into the main ruleset at runtime, so this can appear without
    /// anyone editing a file.
    func quickPassesBeforeAnchor() throws -> [String] {
        let rules = try mainRulesetRules()
        guard let ours = rules.firstIndex(where: {
            $0.contains(PfConf.anchorLine)
        }) else { return [] }
        return rules[..<ours].filter { $0.contains("quick") && $0.hasPrefix("pass") }
    }
}

public struct Pfctl: PfLoader, GateSwitch, AwayRules, Sendable {
    public static let defaultPath = "/sbin/pfctl"

    public let executable: String
    /// When true, nothing is loaded or enabled; syntax checks still run,
    /// because they need no privilege and a dry run that skips them would
    /// prove less.
    public let dryRun: Bool

    public init(executable: String = Pfctl.defaultPath, dryRun: Bool = false) {
        self.executable = executable
        self.dryRun = dryRun
    }

    public var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: executable)
    }

    /// Parse-check `ruleset` in the anchor's scope. Needs no root, which is
    /// what lets this layer be tested honestly on a developer's machine.
    public func check(_ ruleset: String) throws {
        let result = try run(["-a", PfRuleset.anchor, "-n", "-f", "-"], input: ruleset)
        guard result.status == 0 else {
            throw PfctlError(
                "pf rejected the generated ruleset: \(result.complaint)"
            )
        }
    }

    /// Load `ruleset` into the anchor, replacing whatever is there. Root only.
    public func load(_ ruleset: String) throws {
        // Always checked first. A generation bug would otherwise surface as a
        // load failure, trip fail-closed, and block everything — a baffling
        // way to discover a typo.
        try check(ruleset)
        if dryRun { return }
        let result = try run(["-a", PfRuleset.anchor, "-f", "-"], input: ruleset)
        guard result.status == 0 else {
            throw PfctlError("could not load the ruleset: \(result.complaint)")
        }
    }

    public func cutOpenConnections() throws {
        if dryRun { return }
        let result = try run(["-F", "states"])
        guard result.status == 0 else {
            throw PfctlError("could not end open connections: \(result.complaint)")
        }
    }

    /// Whether pf is enabled, i.e. whether any of this filters anything.
    public func isEnabled() throws -> Bool {
        let result = try run(["-s", "info"])
        guard result.status == 0 else {
            throw PfctlError("could not read pf's status (needs root): \(result.complaint)")
        }
        return result.stdout.contains("Status: Enabled")
    }

    @discardableResult
    public func enableIfNeeded() throws -> Bool {
        if try isEnabled() { return false }
        if dryRun { return false }
        // -E takes a reference instead of enabling outright, so another
        // component's -X cannot turn pf off under us. Checked first because
        // every -E leaks a reference that nobody will ever release.
        let result = try run(["-E"])
        guard result.status == 0 else {
            throw PfctlError("could not enable pf: \(result.complaint)")
        }
        // Believe the kernel, not the exit code: this is the one state we
        // must never be wrong about.
        guard try isEnabled() else {
            throw PfctlError("pfctl -E returned success but pf is still disabled")
        }
        return true
    }


    /// AwayRules: replace the per-connection sub-ruleset, checked first. A
    /// few rules, so a reload is one small pfctl call.
    public func loadConnections(_ rules: [String]) throws {
        let text = rules.joined(separator: "\n") + "\n"
        let path = "\(PfRuleset.anchor)/\(PfRuleset.awayAnchor)"
        let check = try run(["-a", path, "-n", "-f", "-"], input: text)
        guard check.status == 0 else { throw PfctlError("pf rejected a connection rule: \(check.complaint)") }
        if dryRun { return }
        let result = try run(["-a", path, "-f", "-"], input: text)
        guard result.status == 0 else {
            throw PfctlError("could not load the connection rules: \(result.complaint)")
        }
    }

    /// GateSwitch. One kernel call, no reload: filling the gate's table runs
    /// on the user's first key press after a quiet spell, and must finish
    /// before their click.
    public func fill(_ table: String, with addresses: [String]) throws {
        if dryRun { return }
        let base = ["-a", PfRuleset.anchor, "-t", table]
        let arguments = addresses.isEmpty
            ? base + ["-T", "flush"]
            : base + ["-T", "replace"] + addresses
        let result = try run(arguments)
        guard result.status == 0 else {
            throw PfctlError("could not set <\(table)>: \(result.complaint)")
        }
    }

    /// Reload /etc/pf.conf.
    ///
    /// For exactly one repair: the live main ruleset has lost our anchor while
    /// the file on disk still has it — what `pfctl -F all` leaves behind. In
    /// that state the main ruleset has ALREADY been flushed, so reloading it
    /// can only restore anchor points, Apple's included.
    ///
    /// WATCH OUT: do not call this when the live ruleset is intact. pf.conf
    /// warns that flushing the main ruleset breaks the nested anchors that
    /// system services insert while they run, and `-f` flushes.
    public func reloadMainConfig() throws {
        if dryRun { return }
        let result = try run(["-f", InstallPaths.pfConf])
        guard result.status == 0 else {
            throw PfctlError("could not reload \(InstallPaths.pfConf): \(result.complaint)")
        }
    }

    /// Write the rules where pf.conf will read them at boot.
    ///
    /// Temp file plus rename, so a crash mid-write cannot leave pf.conf
    /// loading a half-written ruleset — which pf would reject, leaving the
    /// anchor empty and nothing blocked. The temp file is created in the
    /// destination's own directory, which only root can write; via /tmp it
    /// would be a file someone else could swap before the rename.
    public func persist(_ ruleset: String) throws {
        if dryRun { return }
        do {
            // 644, explicitly: this file becomes the firewall at boot, so
            // "only root may write it" is set rather than hoped for. World
            // readable on purpose — `doctor` and a curious owner should both
            // be able to see what is being enforced.
            try AtomicFile.write(ruleset, to: InstallPaths.anchorFile, mode: 0o644)
        } catch {
            throw PfctlError("could not write \(InstallPaths.anchorFile): \(error)")
        }
    }

    public func persistedRuleset() -> String? {
        try? String(contentsOfFile: InstallPaths.anchorFile, encoding: .utf8)
    }

    /// Whether pf.conf loads our anchor file at boot. Separate from
    /// `configReferencesAnchor`: the `anchor` line makes rules evaluate, the
    /// `load anchor` line is what puts rules there in the first place. One
    /// without the other is a half-installed state that looks fine.
    public func configLoadsAnchorFile() throws -> Bool {
        PfConf.loadsAnchorFile(try configText(path: InstallPaths.pfConf))
    }

    public func mainRulesetRules() throws -> [String] {
        let result = try run(["-s", "rules"])
        guard result.status == 0 else {
            throw PfctlError(
                "could not read the main ruleset (needs root): \(result.complaint)"
            )
        }
        return result.stdout
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Whether /etc/pf.conf references the anchor, i.e. whether the reference
    /// comes back after a reboot. Readable without root.
    public func configReferencesAnchor() throws -> Bool {
        try configReferencesAnchor(path: InstallPaths.pfConf)
    }

    public func configReferencesAnchor(path: String) throws -> Bool {
        PfConf.referencesAnchor(try configText(path: path))
    }

    private func configText(path: String) throws -> String {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw PfctlError("could not read \(path)")
        }
        return text
    }

    public func normalized(_ ruleset: String) throws -> [String] {
        let result = try run(["-a", PfRuleset.anchor, "-n", "-v", "-f", "-"], input: ruleset)
        guard result.status == 0 else {
            throw PfctlError("pf could not parse the ruleset: \(result.complaint)")
        }
        return result.stdout.split(separator: "\n").map(String.init)
            .filter { !$0.isEmpty && !$0.hasPrefix("table ") }
    }

    public func anchorRules() throws -> String {
        let result = try run(["-a", PfRuleset.anchor, "-s", "rules"])
        guard result.status == 0 else {
            throw PfctlError("could not list the anchor (needs root): \(result.complaint)")
        }
        return result.stdout
    }

    // MARK: - Running it

    struct Outcome {
        let status: Int32
        let stdout: String
        let stderr: String

        /// stderr with pfctl's unconditional -f warning removed, so an error
        /// message is not buried in boilerplate.
        var complaint: String {
            let noise = [
                "Use of -f option",
                "could result in flushing",
                "See /etc/pf.conf",
                "present in the main ruleset",
            ]
            let lines = stderr
                .split(separator: "\n")
                .filter { line in !noise.contains(where: line.contains) }
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            return lines.isEmpty ? "no message, exit \(status)" : lines.joined(separator: "; ")
        }
    }

    func run(_ arguments: [String], input: String? = nil) throws -> Outcome {
        guard isAvailable else {
            throw PfctlError("\(executable) not found. pf is macOS/BSD only.")
        }
        let result = try Subprocess.run(executable, arguments, input: input)
        return Outcome(status: result.status, stdout: result.stdout, stderr: result.stderr)
    }
}
