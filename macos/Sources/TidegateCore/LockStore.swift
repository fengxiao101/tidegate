// LockStore and Ledger — where the commitment layer keeps its word.
//
// Under /var/db rather than /etc: this is mutable state, not configuration.
// Both files must be root's alone, because whoever can write lock.json can end
// a wait, and `tidegatectl trust` checks exactly that.
//
// Deleting lock.json does NOT refill the lifetime emergency count: the ledger
// beside it is append-only, and LockKeeper takes the higher of the two counts.
// BYPASS: deleting both files does. See LockKeeper.floored for what that costs
// and what still records it.

import Foundation

public struct LockStore {
    /// Version 3 of the format the box writes, field for field, so one schema
    /// is documented rather than two. Version 3 added the boot each baseline
    /// was taken in; a version 2 record decodes with none, which reads as a
    /// reboot — the same answer the box gives. Version 1 stored wall-clock
    /// deadlines, which say nothing about monotonic time: such a record is
    /// discarded rather than guessed at.
    static let formatVersion = 3
    /// The oldest format whose baselines are still monotonic, and so usable.
    static let oldestReadableVersion = 2

    public let path: String
    public let dryRun: Bool

    public init(path: String = InstallPaths.lockState, dryRun: Bool = false) {
        self.path = path
        self.dryRun = dryRun
    }

    /// A missing file is a fresh lock, not an error: nothing has happened yet.
    public func load() throws -> LockState {
        guard let data = FileManager.default.contents(atPath: path) else {
            return LockState()
        }
        guard let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw LockError("\(path) is not a JSON object")
        }
        let version = document["version"] as? Int ?? 1
        let used = document["emergencies_used"] as? Int ?? 0
        guard version >= LockStore.oldestReadableVersion else {
            // Keep the count — it is a lifetime total and the one thing worth
            // carrying across a format change.
            return LockState(emergenciesUsed: used)
        }
        return LockState(
            pending: LockStore.pending(from: document["pending"] as? [String: Any]),
            grant: LockStore.grant(from: document["grant"] as? [String: Any]),
            emergenciesUsed: used,
            lastSeenAt: LockStore.date(document["last_seen_at"])
        )
    }

    /// Read, change and write the state with nobody else in between.
    ///
    /// Two processes write this file: the daemon reconciles it every tick, and
    /// `tidegatectl unlock ...` transitions it. Without this, a load-change-
    /// save from one can interleave with the other's and the later writer wins
    /// with a stale copy — which costs a confirmed unlock the user was told
    /// they had, or (the dangerous direction) refunds a spent lifetime
    /// emergency. The change runs INSIDE the lock, and is handed the state as
    /// re-read there, so it can never act on a copy from before the lock.
    ///
    /// GOTCHA: the lock lives on a sentinel file beside the state, never on the
    /// state file itself. `save` replaces that file by rename, so a lock held
    /// on its inode would be guarding a file nobody will ever read again.
    ///
    /// flock is released when the descriptor closes, process death included,
    /// so a crash mid-transaction cannot leave the lock held.
    @discardableResult
    public func transact(_ change: (LockState) throws -> LockState) throws -> LockState {
        // A dry run must not create the sentinel either: it writes nothing.
        if dryRun { return try change(try load()) }

        let sentinel = path + ".lock"
        let descriptor = open(sentinel, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw LockError("cannot open \(sentinel): \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw LockError("cannot lock \(sentinel): \(String(cString: strerror(errno)))")
        }
        // A damaged file starts the transaction from idle instead of blocking every
        // unlock action — the emergency included — until root deletes it, which
        // is what the box does too. Safe: LockKeeper floors the emergency count
        // from the ledger, and a grant lost here only means a block. `load()`
        // itself still refuses garbage, so doctor can report the damage.
        let current = (try? load()) ?? LockState()
        let next = try change(current)
        // Only when something actually moved: the daemon runs this every tick,
        // and an unconditional save would rewrite a root-owned file every 30
        // seconds for nothing.
        if next != current { try save(next) }
        return next
    }

    /// Reads need no lock: `save` replaces the file by rename, so a reader sees
    /// either the whole old file or the whole new one, never a torn one.
    public func save(_ state: LockState) throws {
        if dryRun { return }
        var document: [String: Any] = [
            "version": LockStore.formatVersion,
            "emergencies_used": state.emergenciesUsed,
            "last_seen_at": LockStore.text(state.lastSeenAt),
        ]
        if let pending = state.pending {
            document["pending"] = [
                "requested_at": LockStore.text(pending.requestedAt),
                "monotonic_at_request": pending.monotonicAtRequest,
                "boot_at_request": pending.bootAtRequest ?? NSNull(),
                "required_seconds": pending.requiredSeconds,
                "confirm_window_seconds": pending.confirmWindowSeconds,
                "scope": pending.scope.map { $0.sorted() } ?? NSNull(),
            ]
        }
        if let grant = state.grant {
            document["grant"] = [
                "granted_at": LockStore.text(grant.grantedAt),
                "monotonic_at_grant": grant.monotonicAtGrant,
                "boot_at_grant": grant.bootAtGrant ?? NSNull(),
                "duration_seconds": grant.durationSeconds,
                "scope": grant.scope.map { $0.sorted() } ?? NSNull(),
                "emergency": grant.emergency,
            ]
        }
        let data = try JSONSerialization.data(
            withJSONObject: document, options: [.sortedKeys, .prettyPrinted]
        )
        // 600: nobody but root needs to read how long you have left, and
        // nobody but root may change it.
        try AtomicFile.write(
            String(decoding: data, as: UTF8.self) + "\n", to: path, mode: 0o600
        )
    }

    // MARK: - Encoding

    /// Built per call rather than shared: Swift 6 will not let a mutable
    /// Foundation formatter be a global, and these run a handful of times per
    /// unlock, not per packet.
    private static func formatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }

    private static func text(_ date: Date?) -> Any {
        date.map { formatter().string(from: $0) as Any } ?? NSNull()
    }

    private static func date(_ value: Any?) -> Date? {
        (value as? String).flatMap { formatter().date(from: $0) }
    }

    private static func scope(_ value: Any?) -> Set<String>? {
        guard let names = value as? [String], !names.isEmpty else { return nil }
        return Set(names)
    }

    private static func pending(from raw: [String: Any]?) -> PendingRequest? {
        guard let raw,
              let monotonic = raw["monotonic_at_request"] as? Double,
              let required = raw["required_seconds"] as? Double,
              let window = raw["confirm_window_seconds"] as? Double
        else { return nil }
        return PendingRequest(
            requestedAt: date(raw["requested_at"]) ?? Date(),
            monotonicAtRequest: monotonic,
            bootAtRequest: raw["boot_at_request"] as? String,
            requiredSeconds: required,
            confirmWindowSeconds: window,
            scope: scope(raw["scope"])
        )
    }

    private static func grant(from raw: [String: Any]?) -> Grant? {
        guard let raw,
              let monotonic = raw["monotonic_at_grant"] as? Double,
              let duration = raw["duration_seconds"] as? Double
        else { return nil }
        return Grant(
            grantedAt: date(raw["granted_at"]) ?? Date(),
            monotonicAtGrant: monotonic,
            bootAtGrant: raw["boot_at_grant"] as? String,
            durationSeconds: duration,
            scope: scope(raw["scope"]),
            emergency: raw["emergency"] as? Bool ?? false
        )
    }
}

/// An append-only record of what the blocker did. Strings, not an enum: these
/// are written to disk and read back by later versions, so the wire value is
/// the thing that matters.
public enum LedgerEvent {
    public static let unlockRequested = "unlock_requested"
    public static let unlockConfirmed = "unlock_confirmed"
    public static let unlockCancelled = "unlock_cancelled"
    public static let emergencyUsed = "emergency_used"
    public static let failedClosed = "failed_closed"
    public static let waitRestarted = "wait_restarted"
    /// Our rules were missing from the kernel and this apply put them
    /// back. Durable because the log file it also appears in can be
    /// deleted, and this is the one event nothing else implies: once the
    /// rules are restored, everything looks correct again.
    public static let enforcementRestored = "enforcement_restored"
    /// Enforcement taken off by an override rather than the schedule or an
    /// unlock: a forced uninstall, or a policy replaced during a block. Same
    /// wire name as the box's `clear --force`.
    public static let enforcementCleared = "enforcement_cleared"
    /// The daemon loaded a policy looser somewhere than the one it ran before
    /// (Strictness names how). The installer gates a change during a block;
    /// this records an edit and a restart by hand. Same wire name on the box.
    public static let policyLoosened = "policy_loosened"
}

public struct Ledger {
    public let path: String
    public let dryRun: Bool

    public init(path: String = InstallPaths.ledger, dryRun: Bool = false) {
        self.path = path
        self.dryRun = dryRun
    }

    /// Never throws. Losing a ledger line must not stop enforcement, and the
    /// caller is usually in the middle of changing the firewall.
    public func record(_ kind: String, at: Date = Date(), detail: [String: String] = [:]) {
        if dryRun { return }
        var event: [String: Any] = ["at": ISO8601DateFormatter().string(from: at), "kind": kind]
        for (key, value) in detail { event[key] = value }
        guard let data = try? JSONSerialization.data(
            withJSONObject: event, options: [.sortedKeys]
        ) else { return }
        let line = String(decoding: data, as: UTF8.self) + "\n"

        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        // Appended, not rewritten: an atomic replace would let a crash lose
        // every earlier line, which is the opposite of what a ledger is for.
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: path
            )
        }
    }

    /// How many of `kind` were ever recorded. Unreadable lines are skipped
    /// rather than failing the whole read: a truncated last line must not hide
    /// the history before it.
    public func count(of kind: String) -> Int {
        records().filter { $0["kind"] as? String == kind }.count
    }

    /// Every line that parses as a JSON object, in order. The one place the
    /// file is read, so `count` and `tidegatectl log` cannot disagree, and
    /// the same rules as the box's audit.py — pinned by the shared fixtures
    /// in shared/conformance/ledger-cases.json:
    /// - split on the newline BYTE only. Splitting a Swift String on "\n"
    ///   found no lines at all in a CRLF file, because "\r\n" is one
    ///   Character. (A leftover \r needs no handling: it is JSON whitespace.)
    /// - decode each line leniently: one bad byte damages one line. A strict
    ///   read of the whole file returned nothing, which made every count 0
    ///   and silently switched off the floor under the emergency allowance.
    public func records() -> [[String: Any]] {
        guard let data = FileManager.default.contents(atPath: path) else { return [] }
        return data.split(separator: 0x0A).compactMap { slice in
            let text = String(decoding: Data(slice), as: UTF8.self)
            guard !text.isEmpty,
                  let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
                  let record = object as? [String: Any]
            else { return nil }
            return record
        }
    }
}
