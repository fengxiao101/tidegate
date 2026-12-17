// StoppedPrograms — the programs the gate refused while it was closed, or,
// in the watch week, would have refused. The menu lists them under "Stopped
// recently" (docs/08 §6.7), so a block is never silent, and offers Allow.
//
// Allow is the one way a person lets a program through: it adds a
// DEVELOPER-signed program's family to the apps you use (R5), as bringing it
// to the front would have. Never offered for:
//   - unsigned code: a signature is all that tells it apart from malware;
//   - Apple's own programs: `curl`, `python3` and `osascript` are Apple-
//     signed, and are how script malware lives off the land. Allowing one
//     would let every program use it. Apple's apps are learned by using
//     them, and macOS's services pass already (R6).
//
// WATCH OUT: the list grants nothing by itself. Only the daemon's Allow
// (Control.swift, administrators only) does, and it looks the program up
// here rather than trust a name the menu sends.

import Foundation

public struct StoppedProgram: Codable, Equatable, Sendable {
    /// Signer.family of the app the connection was for: what Allow adds.
    public let family: String
    /// What a person would call it: the process's app or file name.
    public let name: String
    /// The app's signing identifier ("com.getdropbox.dropbox"); for
    /// unvouched code, only its own claim.
    public let identifier: String
    /// Signed by a developer (not Apple, not nobody): Allow is offered.
    public let allowable: Bool
    /// Apple's only: a tool any script can run (`curl`), not one of macOS's
    /// own services (`geod`). nil when its file was not known, and in lists
    /// saved before 2026-12-17.
    public var generalTool: Bool?
    /// Only noted, in the watch week: it was not actually stopped. False
    /// once it is stopped for real.
    public var wouldHave: Bool
    public var count: Int
    public var last: Date
    /// The latest server it asked for ("203.0.113.5:443"), as an example.
    public var lastServer: String

    public init(family: String, name: String, identifier: String, allowable: Bool,
                generalTool: Bool? = nil, wouldHave: Bool, count: Int, last: Date, lastServer: String) {
        self.family = family
        self.name = name
        self.identifier = identifier
        self.allowable = allowable
        self.generalTool = generalTool
        self.wouldHave = wouldHave
        self.count = count
        self.last = last
        self.lastServer = lastServer
    }
}

public final class StoppedPrograms: @unchecked Sendable {
    /// The menu shows a short list; more would be noise, and a flood of
    /// distinct unsigned programs must not grow the file without bound.
    public static let maximum = 40
    /// Forgotten after this long without another attempt. Past the watch
    /// week, so what it found is still there when it ends.
    public static let forgetAfterSeconds: TimeInterval = 8 * 24 * 3600

    private let path: String?
    private let lock = NSLock()
    private var entries: [String: StoppedProgram]

    /// `path` nil: kept in memory only (tests, dry runs).
    public init(path: String? = InstallPaths.stoppedPrograms) {
        self.path = path
        let saved = path.flatMap { FileManager.default.contents(atPath: $0) }
            .flatMap { try? JSONDecoder().decode([StoppedProgram].self, from: $0) } ?? []   // as writeJSON wrote it
        entries = Dictionary(saved.map { ($0.family, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Note the refusals among `outcomes`. `wouldHave`: the watch week,
    /// where nothing was really refused. `pathOf`: a process's executable.
    public func note(_ outcomes: [AwayOpener.Outcome], wouldHave: Bool, now: Date = Date(),
                     pathOf: (pid_t) -> String? = ProcessFacts.path(of:)) {
        let refused = outcomes.filter { $0.verdict?.allowed == false }
        guard !refused.isEmpty else { return }
        lock.lock()
        for outcome in refused {
            guard let parties = outcome.parties else { continue }
            let server = "\(outcome.attempt.remoteAddress):\(outcome.attempt.remotePort)"
            let path = outcome.pid.flatMap(pathOf) ?? ""
            add(Self.entry(for: parties.app, path: path, server: server, wouldHave: wouldHave, at: now))
        }
        prune(now: now)
        lock.unlock()
        save()
    }

    /// Newest first.
    public var list: [StoppedProgram] {
        lock.lock(); defer { lock.unlock() }
        return entries.values.sorted { ($0.last, $0.family) > ($1.last, $1.family) }
    }

    public func entry(family: String) -> StoppedProgram? {
        lock.lock(); defer { lock.unlock() }
        return entries[family]
    }

    /// Take it off the list (allowed, or "keep blocked"). It comes back if
    /// it is stopped again.
    public func remove(family: String) {
        lock.lock(); entries[family] = nil; lock.unlock()
        save()
    }

    static func entry(for app: Program, path: String, server: String, wouldHave: Bool,
                      at time: Date) -> StoppedProgram {
        let identifier: String
        var allowable = false
        var generalTool: Bool?
        switch app.signer {
        case .apple(let id):
            identifier = id
            generalTool = path.isEmpty ? nil : Rules.isGeneralToolPath(path)
        case .unvouched(let id): identifier = id
        case .developer(_, let id): identifier = id; allowable = true
        }
        return StoppedProgram(
            family: app.signer.family, name: ProgramLabel.displayName(path: path, fallback: identifier),
            identifier: identifier, allowable: allowable, generalTool: generalTool, wouldHave: wouldHave,
            count: 1, last: time, lastServer: server
        )
    }

    private func add(_ entry: StoppedProgram) {
        guard var existing = entries[entry.family] else {
            entries[entry.family] = entry
            return
        }
        existing.count += 1
        existing.last = max(existing.last, entry.last)
        existing.lastServer = entry.lastServer
        existing.wouldHave = existing.wouldHave && entry.wouldHave
        entries[entry.family] = existing
    }

    /// Drop the stale, then the oldest past the cap.
    private func prune(now: Date) {
        entries = entries.filter { now.timeIntervalSince($0.value.last) < Self.forgetAfterSeconds }
        let overflow = entries.count - Self.maximum
        guard overflow > 0 else { return }
        for old in entries.values.sorted(by: { $0.last < $1.last }).prefix(overflow) {
            entries[old.family] = nil
        }
    }

    private func save() {
        guard let path else { return }
        let snapshot = list
        // 0600: which programs run on this Mac is root's and the menu's
        // business only. A failed save loses the list, never enforcement.
        try? AtomicFile.writeJSON(snapshot, to: path, mode: 0o600)
    }
}
