// LockKeeper — the commitment layer with its persistence and its ledger.
//
// One place that does transition, save, record, in that order, so the CLI and
// the daemon cannot drift about what an unlock does. Lock.swift stays pure;
// this is where it touches disk.

import Foundation

public struct LockKeeper {
    public let settings: LockSettings
    public let store: LockStore
    public let ledger: Ledger
    /// The clients the schedule blocks at a wall time, so a wait counts only
    /// during a block (Lock.swift header). nil where there is no schedule,
    /// as in the keeper's own tests: then every wait counts.
    public let restrictedAt: (@Sendable (Date) -> Set<String>)?

    public init(
        settings: LockSettings,
        store: LockStore = LockStore(),
        ledger: Ledger = Ledger(),
        restrictedAt: (@Sendable (Date) -> Set<String>)? = nil
    ) {
        self.settings = settings
        self.store = store
        self.ledger = ledger
        self.restrictedAt = restrictedAt
    }

    /// Floored by the ledger, and without a request that no longer covers a
    /// block. The one place both happen, so no read or transition sees a
    /// count that was reset or a wait that is not being served.
    private func current(_ state: LockState, at instant: Instant) -> LockState {
        let floored = floored(state)
        guard let restricted = restrictedAt?(instant.wall) else { return floored }
        return Lock.dropRequestOutsideBlock(floored, restricted: restricted)
    }

    /// The lifetime emergency count, raised to what the ledger has seen.
    ///
    /// Deleting or corrupting lock.json would otherwise refill the allowance,
    /// because a fresh record says "none used". The ledger is append-only and
    /// is the other half of that record, so the higher of the two is the
    /// honest number. It only ever RAISES the count: a ledger that was itself
    /// deleted cannot buy an emergency back, and a ledger line written for a
    /// transition that then failed to save cannot cost you one you still have
    /// — it can only cost you one you already spent.
    ///
    /// BYPASS: deleting lock.json AND audit.jsonl still refills it. That is
    /// two deliberate deletions of root-owned files, and the daemon log keeps
    /// a third record of every emergency. Prevention stops there; the rest is
    /// accountability.
    private func floored(_ state: LockState) -> LockState {
        let recorded = ledger.count(of: LedgerEvent.emergencyUsed)
        guard recorded > state.emergenciesUsed else { return state }
        var raised = state
        raised.emergenciesUsed = recorded
        return raised
    }

    /// Reconciled, not saved. For reads.
    ///
    /// GOTCHA: a reboot's restart of the wait is therefore recomputed from the
    /// stale baseline on every read, so a pending wait does not count down
    /// until something calls `tick`. The daemon does, every 30 seconds. The
    /// error is in the safe direction — a wait never gets shorter.
    public func state(at instant: Instant = .now()) throws -> LockState {
        Lock.reconcile(current(try store.load(), at: instant), at: instant).state
    }

    /// Reconciled and saved, with anything the clocks forced recorded.
    @discardableResult
    public func tick(at instant: Instant = .now()) throws -> LockState {
        var notices: [String] = []
        let after = try store.transact { stored in
            let result = Lock.reconcile(current(stored, at: instant), at: instant)
            notices = result.notices
            return result.state
        }
        for notice in notices {
            ledger.record(
                LedgerEvent.waitRestarted, at: instant.wall, detail: ["note": notice]
            )
        }
        return after
    }

    public func request(
        scope: Set<String>? = nil, at instant: Instant = .now()
    ) throws -> LockState {
        try commit(LedgerEvent.unlockRequested, instant) { state in
            let next = try Lock.beginRequest(
                state, settings: settings, at: instant, scope: scope,
                restricted: restrictedAt?(instant.wall)
            )
            return (next, ["scope": LockKeeper.describe(scope)])
        }
    }

    public func confirm(at instant: Instant = .now()) throws -> LockState {
        try commit(LedgerEvent.unlockConfirmed, instant) { state in
            let next = try Lock.confirmRequest(
                state, settings: settings, at: instant
            )
            // The scope comes from the request, which is only visible in here.
            return (next, ["scope": LockKeeper.describe(next.grant?.scope)])
        }
    }

    public func cancel(at instant: Instant = .now()) throws -> LockState {
        try commit(LedgerEvent.unlockCancelled, instant) { state in
            (try Lock.cancelRequest(state, at: instant), [:])
        }
    }

    public func emergency(
        scope: Set<String>? = nil, at instant: Instant = .now()
    ) throws -> LockState {
        try commit(LedgerEvent.emergencyUsed, instant) { state in
            let next = try Lock.spendEmergency(
                state, settings: settings, at: instant, scope: scope
            )
            return (next, [
                "scope": LockKeeper.describe(scope),
                "used": String(next.emergenciesUsed),
                "allowance": String(settings.emergencyAllowance),
            ])
        }
    }

    /// Emergencies the ledger has seen, against the count the file admits to.
    /// They differ when lock.json was deleted or damaged — which no longer
    /// refills the allowance, because `floored` raises the count back, but is
    /// still worth reporting: it means somebody tried.
    ///
    /// Reads the file directly rather than a floored state, since a floored
    /// one has the discrepancy already corrected out of it.
    public func emergencyDiscrepancy(_ state: LockState) -> Int {
        let stored = (try? store.load())?.emergenciesUsed ?? state.emergenciesUsed
        return max(0, ledger.count(of: LedgerEvent.emergencyUsed) - stored)
    }

    /// Transition inside the store's lock, then record it.
    ///
    /// The transform runs on state re-read under the lock, so nothing it
    /// decides is based on a copy another process has since replaced. It
    /// returns the ledger detail alongside the new state because some of that
    /// detail (a confirm's scope, an emergency's running total) only exists in
    /// there.
    ///
    /// Save first, record second: a ledger line for an unlock that failed to
    /// persist would be a lie, and the reverse is only a missing line.
    private func commit(
        _ kind: String,
        _ instant: Instant,
        _ change: (LockState) throws -> (LockState, [String: String])
    ) throws -> LockState {
        var detail: [String: String] = [:]
        let next = try store.transact { state in
            // Through `current` here, so the count a transition is judged
            // against is the honest one and the corrected number is saved.
            let (next, recorded) = try change(current(state, at: instant))
            detail = recorded
            return next
        }
        ledger.record(kind, at: instant.wall, detail: detail)
        return next
    }

    private static func describe(_ scope: Set<String>?) -> String {
        scope.map { $0.sorted().joined(separator: ",") } ?? "all clients"
    }
}
