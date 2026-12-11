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
        try mainRulesetRules().contains { $0.contains("anchor \"\(PfRuleset.anchor)\"") }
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
            $0.contains("anchor \"\(PfRuleset.anchor)\"")
        }) else { return [] }
        return rules[..<ours].filter { $0.contains("quick") && $0.hasPrefix("pass") }
    }
}

public struct Pfctl: PfLoader, Sendable {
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
        try activeConfigLines(path: InstallPaths.pfConf).contains {
            $0.contains("load anchor \"\(PfRuleset.anchor)\"")
        }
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
        // `anchor "x"` but not `load anchor "x"`: only the former makes pf
        // evaluate the rules, and matching both would call a half-install
        // healthy. ops/install.sh had exactly that bug.
        try activeConfigLines(path: path).contains { line in
            line.trimmingCharacters(in: .whitespaces)
                .hasPrefix("anchor \"\(PfRuleset.anchor)\"")
        }
    }

    /// pf.conf's lines with comments and blanks dropped. A commented-out
    /// anchor line is the state a careless edit leaves, and the one that
    /// looks fine at a glance.
    private func activeConfigLines(path: String) throws -> [String] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw PfctlError("could not read \(path)")
        }
        return text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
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
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let out = Pipe(), err = Pipe(), stdin = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = stdin

        try process.run()
        if let input {
            stdin.fileHandleForWriting.write(Data(input.utf8))
        }
        // Closed whether or not there was input: pfctl reading `-f -` waits
        // for EOF, so leaving it open would hang forever.
        try? stdin.fileHandleForWriting.close()

        let stdoutData = out.fileHandleForReading.readDataToEndOfFile()
        let stderrData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return Outcome(
            status: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }
}
