// Strictness — whether a new policy blocks at least as much as an old one,
// everywhere. The install gates refuse a policy change during a block,
// because a change can end the block early (docs/05 D22); that also refused
// *tightening* one. This names every way the new policy is looser, so a
// change that only tightens can go through. Same checks, same wording, as
// the box's strictness.py, pinned by shared/conformance/strictness-cases.json.
//
// Conservative by design: a change this cannot prove harmless counts as a
// loosening. A false "looser" costs one --force, which is recorded; a false
// "stricter" would be an unrecorded unlock.

import Foundation

public enum Strictness {
    /// Every way `new` blocks less than `old`. Empty: at least as strict.
    public static func loosenings(from old: Policy, to new: Policy) -> [String] {
        var found: [String] = []
        let sameZone = new.timezone == old.timezone
        if !sameZone {
            // Even two zones that agree today can differ by an hour in summer.
            found.append("timezone changes from \(old.timezone) to \(new.timezone): every window moves")
        }
        found += clientLoosenings(old, new)
        if sameZone { found += scheduleLoosenings(old, new) }
        found += exemptionLoosenings(old, new)
        found += Set(old.blockedDomains).subtracting(new.blockedDomains).sorted()
            .map { "blocked domain \($0) is dropped" }
        found += lockLoosenings(old.lock, new.lock)
        return found
    }

    private static func selectors(_ policy: Policy, _ key: String) -> Set<String> {
        Set(policy.clients[key]?.selectors.map { "\($0.kind)=\($0.value)" } ?? [])
    }

    private static func clientLoosenings(_ old: Policy, _ new: Policy) -> [String] {
        old.clients.keys.sorted().compactMap { key in
            guard new.clients[key] != nil else { return "client \(key) is removed" }
            // A different MAC or IP may be a different device: the old one
            // would no longer be blocked.
            return selectors(new, key) == selectors(old, key)
                ? nil : "client \(key) is matched differently"
        }
    }

    /// The first minute of the week each client is blocked less than before.
    /// Windows match on wall-clock weekday and minute only, so a reference
    /// week of plain numbers is exact, and DST cannot affect it.
    private static func scheduleLoosenings(_ old: Policy, _ new: Policy) -> [String] {
        var found: [String] = []
        let shared = Set(old.clients.keys).intersection(new.clients.keys).sorted()
        for key in shared {
            for minute in 0..<(7 * 1440) {
                let moment = LocalMoment(instant: Date(timeIntervalSince1970: 0),
                                         minutesSinceMidnight: minute % 1440,
                                         weekday: minute / 1440)
                let was = old.effectiveMode(for: key, at: moment)
                let now = new.effectiveMode(for: key, at: moment)
                if now < was {
                    let when = "\(Weekday.names[minute / 1440]) \(TimeOfDay.format(minute % 1440))"
                    found.append("\(key): \(now.rawValue) at \(when), where it was \(was.rawValue)")
                    break
                }
            }
        }
        return found
    }

    private static func exemptionLoosenings(_ old: Policy, _ new: Policy) -> [String] {
        new.exemptDestinations.compactMap { candidate in
            let covered = old.exemptDestinations.contains { contains($0, candidate) }
            return covered ? nil : "exempts \(candidate.value), which the old policy did not"
        }
    }

    /// Whether every address in `inner` is also in `outer`.
    static func contains(_ outer: Network, _ inner: Network) -> Bool {
        guard outer.family == inner.family,
              let (outerBytes, outerPrefix) = bytesAndPrefix(outer),
              let (innerBytes, innerPrefix) = bytesAndPrefix(inner),
              innerPrefix >= outerPrefix else { return false }
        return Address.masked(outerBytes, toPrefix: outerPrefix)
            == Address.masked(innerBytes, toPrefix: outerPrefix)
    }

    private static func bytesAndPrefix(_ network: Network) -> ([UInt8], Int)? {
        let parts = network.value.components(separatedBy: "/")
        let maximum = network.family == 4 ? 32 : 128
        guard let bytes = Address.bytes(of: parts[0], family: network.family) else { return nil }
        let prefix = parts.count == 2 ? Int(parts[1]) : maximum
        return prefix.map { (bytes, $0) }
    }

    private static func lockLoosenings(_ old: LockSettings, _ new: LockSettings) -> [String] {
        LockSettings.fields.compactMap { row in
            let was = old[keyPath: row.field]
            let now = new[keyPath: row.field]
            let cheaper = row.cheaperWhenLower ? now < was : now > was
            guard cheaper else { return nil }
            let verb = row.cheaperWhenLower ? "falls" : "rises"
            return "\(row.key) \(verb) from \(was) to \(now)"
        }
    }
}
