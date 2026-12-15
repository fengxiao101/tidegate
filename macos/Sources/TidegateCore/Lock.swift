// Lock — the commitment layer on the Mac. A port of tidegate/lock.py, and
// held to the same answers by shared/conformance/lock-cases.json.
//
// Blocking traffic is the easy part. What makes a blocker work is that lifting
// it costs something:
//
//   request -> WAITING -> CONFIRMABLE -> confirm -> GRANTED -> (expires) -> IDLE
//
//   WAITING       An enforced delay. The impulse has to outlast it.
//   CONFIRMABLE   A short window where you MAY unlock, but must ask again.
//                 Not auto-granting on purpose: an unlock that arrives by
//                 itself finds you distracted and committed to nothing.
//   GRANTED       Bounded. An unbounded unlock is just "off".
//   expiry        Miss the confirm window and the request dies. Starting over
//                 costs the full delay again — that is the price.
//
// == Why deadlines are not wall-clock ==
//
// A wait measured against the wall clock is defeated by setting the clock
// forward, and this machine's owner may hold root. So every deadline is
// measured in monotonic seconds, which cannot be set. Wall timestamps are kept
// for display only.
//
// A reboot resets the monotonic clock, so a reboot while waiting restarts the
// wait and a reboot while unlocked ends it. Both fail in the safe direction.
//
// The wait only counts while there is a block to lift. A request is refused
// when nothing in its scope is blocked, and a pending one is dropped once that
// becomes true. Otherwise the wait could be served in advance: request at
// 21:44, confirm at 22:03, and a 22:00 block is lifted for half an hour having
// cost no waiting while anything was blocked (docs/09 E7, as the box's B7).
//
// DIVERGENCE from the box, on purpose: Python's `time.monotonic()` stops while
// a Linux machine is suspended, which is right for an always-on box and wrong
// for a laptop — a 15-minute wait would pause with the lid closed. Here the
// clock is CLOCK_MONOTONIC_RAW, which keeps counting through sleep (verified
// in clock_gettime(3); docs/01 §clocks). Twenty minutes with the lid shut is
// twenty minutes the impulse had to fade, which is what the delay is for. The
// shared fixtures are written with monotonic readings supplied explicitly, so
// they test this state machine rather than either platform's clock.

import Darwin
import Foundation

public struct LockError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public enum Phase: String, Sendable, Equatable {
    case idle, waiting, confirmable, granted
}

/// A paired reading of both clocks, taken together so one call site cannot
/// read them at slightly different moments.
public struct Instant: Sendable, Equatable {
    /// For display and for the schedule.
    public let wall: Date
    /// What every deadline is measured against. Seconds, origin arbitrary.
    public let monotonic: Double
    /// Which boot this reading belongs to. The monotonic clock restarts at
    /// every boot, so a monotonic value means nothing without this.
    public let boot: String

    public static func now(wall: Date = Date()) -> Instant {
        Instant(
            wall: wall,
            monotonic: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000,
            boot: currentBoot
        )
    }

    /// An arbitrary reading. For tests and fixtures, which drive the monotonic
    /// clock rather than wait for it.
    public static func at(wall: Date, monotonic: Double, boot: String = "boot-1") -> Instant {
        Instant(wall: wall, monotonic: monotonic, boot: boot)
    }

    /// The kernel mints a new UUID here at every boot. Read once: a process
    /// cannot outlive the boot it started in. "" if unreadable, which leaves
    /// only the uptime-went-backwards rule rather than treating every reading
    /// as a new boot.
    static let currentBoot: String = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0
        else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0
        else { return "" }
        // Up to the C string's terminating NUL, then decoded as UTF-8.
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }()
}

public struct PendingRequest: Sendable, Equatable {
    /// Display only.
    public let requestedAt: Date
    /// The authoritative baseline.
    public let monotonicAtRequest: Double
    /// The boot that reading belongs to. nil only in a state file written
    /// before boots were recorded, which is treated as a reboot.
    public let bootAtRequest: String?
    public let requiredSeconds: Double
    /// Seconds after maturity during which confirming is allowed.
    public let confirmWindowSeconds: Double
    /// nil means every client.
    public let scope: Set<String>?

    func elapsed(_ instant: Instant) -> Double {
        instant.monotonic - monotonicAtRequest
    }
}

public struct Grant: Sendable, Equatable {
    /// Display only.
    public let grantedAt: Date
    public let monotonicAtGrant: Double
    public let bootAtGrant: String?
    public let durationSeconds: Double
    public let scope: Set<String>?
    /// True if an emergency allowance paid for this, for honest reporting.
    public let emergency: Bool

    func elapsed(_ instant: Instant) -> Double {
        instant.monotonic - monotonicAtGrant
    }
}

public struct LockState: Sendable, Equatable {
    public var pending: PendingRequest?
    public var grant: Grant?
    /// Lifetime count, never reset here. An allowance that refilled on a
    /// schedule would not be a limit.
    public var emergenciesUsed: Int
    /// Diagnostics only.
    public var lastSeenAt: Date?

    public init(
        pending: PendingRequest? = nil,
        grant: Grant? = nil,
        emergenciesUsed: Int = 0,
        lastSeenAt: Date? = nil
    ) {
        self.pending = pending
        self.grant = grant
        self.emergenciesUsed = emergenciesUsed
        self.lastSeenAt = lastSeenAt
    }
}

public enum Lock {
    public struct Reconciliation: Sendable {
        public let state: LockState
        /// Worth a log line: a reboot restarted a wait or ended an unlock.
        /// Returned rather than logged, so this stays pure and testable.
        public let notices: [String]
    }

    /// Whether a reboot separates the baseline from this reading. Either
    /// signal is enough, and the boot one is what matters: "uptime went
    /// backwards" alone misses every reboot where the new boot's uptime at
    /// the first check is already past the old reading, which used to carry
    /// an unlock across a reboot. A baseline with no boot recorded comes from
    /// an older state file; treating it as a reboot is the safe direction.
    private static func rebooted(
        since baseline: Double, boot baselineBoot: String?, at instant: Instant
    ) -> Bool {
        guard let baselineBoot, baselineBoot == instant.boot else { return true }
        return instant.monotonic < baseline
    }

    /// Drop or restart whatever the clocks say is no longer valid. Called
    /// before every read and every transition, so stored state and reality
    /// never disagree.
    public static func reconcile(_ state: LockState, at instant: Instant) -> Reconciliation {
        var pending = state.pending
        var grant = state.grant
        var notices: [String] = []

        if let current = pending {
            if rebooted(since: current.monotonicAtRequest, boot: current.bootAtRequest,
                        at: instant) {
                notices.append("reboot detected while waiting — the wait restarts")
                pending = PendingRequest(
                    requestedAt: instant.wall,
                    monotonicAtRequest: instant.monotonic,
                    bootAtRequest: instant.boot,
                    requiredSeconds: current.requiredSeconds,
                    confirmWindowSeconds: current.confirmWindowSeconds,
                    scope: current.scope
                )
            } else if current.elapsed(instant)
                >= current.requiredSeconds + current.confirmWindowSeconds {
                pending = nil
            }
        }

        if let current = grant {
            if rebooted(since: current.monotonicAtGrant, boot: current.bootAtGrant,
                        at: instant) {
                notices.append("reboot detected while unlocked — the unlock ends")
                grant = nil
            } else if current.elapsed(instant) >= current.durationSeconds {
                grant = nil
            }
        }

        var next = state
        next.pending = pending
        next.grant = grant
        return Reconciliation(state: next, notices: notices)
    }

    /// Derived from the stored readings, never stored: a stored phase could
    /// disagree with its own timestamps, and then there are two answers to
    /// "what is happening right now".
    ///
    /// Reconciles first, and reads only the reconciled record. `reconcile` is
    /// the ONE place that decides what the clocks did to a record; a read that
    /// guarded for itself would be a second copy of those rules, and when two
    /// copies drift the one that says "still unlocked" wins. It also means no
    /// caller has to remember to reconcile to get a true answer — forgetting
    /// that is a mistake nobody would see until a reboot.
    ///
    /// Safe to call: reconcile is idempotent, because restarting an
    /// already-restarted wait sets the baseline to this very instant again.
    public static func phase(of state: LockState, at instant: Instant) -> Phase {
        let state = reconcile(state, at: instant).state
        // After reconciling, mere presence is the answer: a dead grant or a
        // lapsed request is already gone.
        if state.grant != nil { return .granted }
        guard let pending = state.pending else { return .idle }
        return pending.elapsed(instant) < pending.requiredSeconds ? .waiting : .confirmable
    }

    /// Seconds until the current phase ends, if it ends.
    public static func remainingSeconds(_ state: LockState, at instant: Instant) -> Double? {
        let state = reconcile(state, at: instant).state
        switch phase(of: state, at: instant) {
        case .waiting:
            guard let pending = state.pending else { return nil }
            return pending.requiredSeconds - pending.elapsed(instant)
        case .confirmable:
            guard let pending = state.pending else { return nil }
            return pending.requiredSeconds + pending.confirmWindowSeconds
                - pending.elapsed(instant)
        case .granted:
            guard let grant = state.grant else { return nil }
            return grant.durationSeconds - grant.elapsed(instant)
        case .idle:
            return nil
        }
    }

    /// Wall time the current phase ends, for display. Computed from the
    /// remaining monotonic seconds rather than a stored wall timestamp, so it
    /// stays right even if the clock was changed.
    public static func deadline(_ state: LockState, at instant: Instant) -> Date? {
        remainingSeconds(state, at: instant).map {
            instant.wall.addingTimeInterval(max(0, $0))
        }
    }

    public static func isEmergencyGrant(_ state: LockState, at instant: Instant) -> Bool {
        reconcile(state, at: instant).state.grant?.emergency == true
    }

    // MARK: - Transitions
    //
    // Pure: each takes a state and returns the next. Persistence is the
    // store's job.

    public static func beginRequest(
        _ state: LockState,
        settings: LockSettings,
        at instant: Instant,
        scope: Set<String>? = nil,
        restricted: Set<String>? = nil
    ) throws -> LockState {
        var next = reconcile(state, at: instant).state
        let current = phase(of: next, at: instant)
        guard current == .idle else {
            throw LockError("cannot request an unlock while \(current.rawValue)")
        }
        // `restricted`: the clients the schedule blocks now. nil where there
        // is no schedule: then any time counts.
        if let restricted, !coversABlock(scope, restricted: restricted) {
            throw LockError(nothingBlocked)
        }
        next.lastSeenAt = instant.wall
        next.pending = PendingRequest(
            requestedAt: instant.wall,
            monotonicAtRequest: instant.monotonic,
            bootAtRequest: instant.boot,
            requiredSeconds: Double(settings.unlockDelayMinutes) * 60,
            confirmWindowSeconds: Double(settings.confirmWindowMinutes) * 60,
            scope: scope
        )
        return next
    }

    public static func confirmRequest(
        _ state: LockState,
        settings: LockSettings,
        at instant: Instant
    ) throws -> LockState {
        var next = reconcile(state, at: instant).state
        let current = phase(of: next, at: instant)
        guard current == .confirmable else {
            if current == .waiting {
                let left = remainingSeconds(next, at: instant) ?? 0
                throw LockError("still waiting — \(wholeMinutes(left)) minute(s) to go")
            }
            throw LockError("nothing to confirm while \(current.rawValue)")
        }
        guard let pending = next.pending else {
            throw LockError("confirmable with no pending request — state is inconsistent")
        }
        next.lastSeenAt = instant.wall
        next.pending = nil
        next.grant = Grant(
            grantedAt: instant.wall,
            monotonicAtGrant: instant.monotonic,
            bootAtGrant: instant.boot,
            durationSeconds: Double(settings.unlockDurationMinutes) * 60,
            scope: pending.scope,
            emergency: false
        )
        return next
    }

    public static func cancelRequest(
        _ state: LockState, at instant: Instant
    ) throws -> LockState {
        var next = reconcile(state, at: instant).state
        guard next.pending != nil else { throw LockError("no pending unlock request") }
        next.pending = nil
        next.lastSeenAt = instant.wall
        return next
    }

    public static func spendEmergency(
        _ state: LockState,
        settings: LockSettings,
        at instant: Instant,
        scope: Set<String>? = nil
    ) throws -> LockState {
        var next = reconcile(state, at: instant).state
        let left = settings.emergencyAllowance - next.emergenciesUsed
        guard left > 0 else {
            throw LockError(
                "no emergency unlocks left (used all \(settings.emergencyAllowance))"
            )
        }
        next.lastSeenAt = instant.wall
        // Clearing any pending request matters: otherwise it is still sitting
        // there when the emergency grant expires, ready to confirm.
        next.pending = nil
        next.grant = Grant(
            grantedAt: instant.wall,
            monotonicAtGrant: instant.monotonic,
            bootAtGrant: instant.boot,
            durationSeconds: Double(settings.unlockDurationMinutes) * 60,
            scope: scope,
            emergency: true
        )
        next.emergenciesUsed += 1
        return next
    }

    /// Word for word the box's NOTHING_BLOCKED: the shared fixture matches it.
    public static let nothingBlocked = "nothing this unlock would lift is blocked right now, so "
        + "there is no wait to serve — ask once a block has started"

    /// Whether an unlock of `scope` would lift anything, given the clients
    /// the schedule blocks or soft-blocks right now.
    ///
    /// BYPASS: anything in the scope is enough, as on the box. A request for
    /// every client made during a short block on one survives into a long
    /// block on another that starts before the first ends.
    public static func coversABlock(_ scope: Set<String>?, restricted: Set<String>) -> Bool {
        guard let scope else { return !restricted.isEmpty }
        return !scope.isDisjoint(with: restricted)
    }

    /// `state` without its pending request if that would lift nothing now.
    /// Not recorded, like a request that lapses: it spends and grants nothing.
    public static func dropRequestOutsideBlock(_ state: LockState, restricted: Set<String>) -> LockState {
        guard let pending = state.pending, !coversABlock(pending.scope, restricted: restricted) else {
            return state
        }
        var next = state
        next.pending = nil
        return next
    }

    /// Clients whose block is currently lifted.
    public static func grantedClients(
        _ state: LockState, at instant: Instant, allClients: Set<String>
    ) -> Set<String> {
        guard let grant = reconcile(state, at: instant).state.grant else { return [] }
        guard let scope = grant.scope else { return allClients }
        // Intersect: a scope naming a client the policy no longer has must not
        // appear, or callers get a key they cannot look up.
        return scope.intersection(allClients)
    }

    /// Rounded up, so a countdown never shows 0 while the wait is still on.
    /// Exactly on the minute stays exact — an unguarded `+ 1` reports 10
    /// minutes as 11, which is how the box's version started life as a bug.
    public static func wholeMinutes(_ seconds: Double) -> Int {
        let clamped = max(0, seconds)
        let whole = Int(clamped / 60)
        return clamped.truncatingRemainder(dividingBy: 60) > 0 ? whole + 1 : whole
    }
}
