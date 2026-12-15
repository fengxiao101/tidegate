// MenuState — what the menu bar shows, derived from the service's status
// file and nothing else the app believes.
//
// Lives here, not in the app, so it can be tested: a menu that says "paused"
// when nothing is blocked is the failure this project exists to avoid
// (docs/07 §6 lists the states).

import Foundation

/// A request the app has sent and the service has not yet echoed back.
public struct UnconfirmedRequest: Equatable, Sendable {
    public let id: UUID
    public let pausing: Bool
    public let sentAt: Date

    public init(id: UUID, pausing: Bool, sentAt: Date) {
        self.id = id
        self.pausing = pausing
        self.sentAt = sentAt
    }
}

public enum MenuState: Equatable, Sendable {
    /// No status file: the service is not installed, or has never ticked.
    case needsSetup
    case available
    case pausing
    case resuming
    case quickPause(endsAt: Date?)
    /// A schedule or locked session owns the block; Resume cannot lift it.
    case scheduledOrLocked
    /// The on-demand gate is on. `open`: someone is using the Mac, so the
    /// internet is open to what they use; closed otherwise (docs/08).
    case protected(open: Bool, trustedNetwork: Bool, blockedUnknown: Int)
    /// The service has gone quiet, or never confirmed a request. The true
    /// state of the firewall is unknown, so the menu must not guess.
    case notResponding(String)
    case problem(String)

    /// The daemon wakes immediately on a request and a pf load takes well
    /// under a second, so 10 s of silence means something is wrong.
    public static let confirmTimeout: TimeInterval = 10
    /// The daemon writes status at least every 30 s tick (its default
    /// interval); three missed ticks is a dead or stuck service.
    public static let staleAfter: TimeInterval = 90

    /// A timed pause that ended by itself, which the menu announces: the
    /// person may have walked away expecting to stay offline. A pause they
    /// lifted passes through `.resuming` first, so it is not announced.
    public static func pauseEndedOnItsOwn(from previous: MenuState, to current: MenuState) -> Bool {
        guard case .quickPause(let endsAt) = previous, endsAt != nil else { return false }
        switch current {
        case .available, .protected, .scheduledOrLocked: return true
        default: return false
        }
    }

    /// `installed`: the daemon's plist exists. With no status file that
    /// means an older install or a dead service, not a fresh Mac, and Set Up
    /// would overwrite it.
    public static func derive(
        status: ServiceStatus?,
        readError: String? = nil,
        installed: Bool = false,
        pending: UnconfirmedRequest?,
        now: Date
    ) -> MenuState {
        if let readError {
            return .problem("Cannot read the service's status: \(readError)")
        }
        guard let status else {
            return installed
                ? .notResponding("Tidegate is installed but its service has not reported.")
                : .needsSetup
        }

        if let pending, status.requestID != pending.id {
            let waited = now.secondsForExpiry(since: pending.sentAt)
            if waited < confirmTimeout {
                return pending.pausing ? .pausing : .resuming
            }
            let action = pending.pausing ? "pause" : "resume"
            return .notResponding(
                "The background service has not confirmed the \(action) "
                + "after \(Int(confirmTimeout)) seconds."
            )
        }

        let age = now.timeIntervalSince(status.updatedAt)
        // A report from the future means the clock moved; trust neither.
        if age > staleAfter || age < -staleAfter {
            return .notResponding(
                "The background service last reported \(Int(age / 60)) min ago."
            )
        }

        switch status.phase {
        case .available: return .available
        case .quickPause: return .quickPause(endsAt: status.quickPauseEndsAt)
        case .scheduledOrLocked: return .scheduledOrLocked
        case .gate:
            return .protected(
                open: status.gate?.open ?? false,
                trustedNetwork: status.gate?.trustedNetwork ?? false,
                blockedUnknown: status.gate?.blockedUnknown ?? 0
            )
        case .problem: return .problem(status.detail)
        }
    }
}
