// RetryFilter — tells a connection's first refused try from its retries, so
// each refused connection is counted once.
//
// A refused connection is never answered, so macOS sends its first packet
// again a few times before giving up. pf logs every one and the gate judges
// each, so counting them all made the menu say a program was stopped 106
// times where the daily report, which counts connections, said 37 (the demo
// recording, 2026-12-17).
//
// WATCH OUT: this only changes what is counted and listed. Every retry is
// still judged and still refused.

import Foundation

public final class RetryFilter: @unchecked Sendable {
    /// Longer than macOS keeps retrying one connection (about 75 s), short
    /// enough that the table stays small.
    public static let rememberSeconds: TimeInterval = 120
    /// A flood of distinct connections must not grow memory without bound.
    /// Past it, retries are counted again: an overcount, never a miss.
    public static let maximum = 4096

    private let lock = NSLock()
    private var judged: [BlockedAttempt: Date] = [:]

    public init() {}

    /// The outcomes that are a connection's first judged try in the last
    /// `rememberSeconds`. One with no verdict (its program had already gone)
    /// is passed on and not remembered: a later retry may still be named.
    public func firstTries(_ outcomes: [AwayOpener.Outcome], now: Date = Date()) -> [AwayOpener.Outcome] {
        lock.lock(); defer { lock.unlock() }
        judged = judged.filter { now.timeIntervalSince($0.value) < Self.rememberSeconds }
        var first: [AwayOpener.Outcome] = []
        for outcome in outcomes {
            guard outcome.verdict != nil else { first.append(outcome); continue }
            guard judged[outcome.attempt] == nil else { continue }
            if judged.count < Self.maximum { judged[outcome.attempt] = now }
            first.append(outcome)
        }
        return first
    }
}
