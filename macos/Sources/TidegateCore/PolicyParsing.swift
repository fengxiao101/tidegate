// PolicyParsing — JSON document to a validated Policy.
//
// Validation is strict and loud. A policy that parses but means something
// slightly different from what the owner wrote is the failure mode that
// matters here: the block just quietly doesn't happen at the time they
// expected it to.

import Foundation

public extension Policy {
    /// The tz database's geographic areas, as on the box: an allowlist,
    /// because a denylist of fixed zones (EST, Etc/, then SystemV/) kept
    /// missing one. Case matters, as on Linux.
    static let timezoneAreas: Set<String> = [
        "Africa", "America", "Antarctica", "Arctic", "Asia",
        "Atlantic", "Australia", "Europe", "Indian", "Pacific",
    ]

    /// The characters a client key may use: letters, digits, `_ . -`,
    /// starting with a letter or digit, up to 32. A key names a device on the
    /// command line and in launchd's arguments, and on the box in a comment in
    /// the nft rules, where a newline once made the rest of the key a rule.
    /// Same rule as the box (policy.is_safe_key).
    static func isSafeKey(_ key: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard let first = key.first, key.count <= 32 else { return false }
        return first.isASCII && (first.isLetter || first.isNumber) && key.allSatisfy(allowed.contains)
    }

    /// Hostname characters only, IDNs in their xn-- form. On the box a domain
    /// becomes a dnsmasq `address=/…/` line, where a newline once added any
    /// directive. Same rule as the box (policy.is_domain_name).
    static func isDomainName(_ text: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let body = text.hasSuffix(".") ? String(text.dropLast()) : text
        let labels = body.split(separator: ".", omittingEmptySubsequences: false)
        return text.count <= 253 && labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && label.allSatisfy(allowed.contains)
                && !label.hasPrefix("-") && !label.hasSuffix("-")
        }
    }

    /// Validate an already-decoded document. Takes `[String: Any]` rather than
    /// `Data` so tests and the conformance fixtures can hand over a sub-object.
    static func parse(_ document: [String: Any]) throws -> Policy {
        let top = Fields(raw: document, path: "")
        try top.rejectUnknownKeys([
            "version", "timezone", "clients", "windows",
            "blocked_domains", "exempt_destinations", "lock",
        ])

        let version = try top.int("version")
        guard version == 1 else {
            throw PolicyError("version: only version 1 is supported, got \(version)")
        }

        let clients = try parseClients(try top.object("clients"), path: "clients")

        var windows: [Window] = []
        for (index, entry) in (try top.array("windows")).enumerated() {
            let location = "windows[\(index)]"
            guard let object = entry as? [String: Any] else {
                throw PolicyError("\(location): expected an object")
            }
            windows.append(
                try parseWindow(object, path: location, knownClients: clients)
            )
        }

        // Resolved here, not just read: an unresolvable zone makes every
        // window unevaluatable, so it must fail validation at install time
        // rather than at 03:00 when the window should have fired.
        let timezone = try top.string("timezone", default: "UTC")
        // Area/Location names only, as on the box. Foundation accepted "PST"
        // and "GMT-8", which the box refused; "EST" is a fixed UTC-5 with no
        // summer time, so every window would start an hour late from March to
        // November; Etc/GMT+8 is fixed too, with its sign backwards.
        let area = timezone.split(separator: "/").first.map(String.init) ?? ""
        let isAreaLocation = timezone.contains("/") && timezoneAreas.contains(area)
        guard timezone == "UTC" || isAreaLocation else {
            throw PolicyError(
                "timezone: '\(timezone)' is not an Area/Location name. Use one such as "
                + "\"America/New_York\" or \"Europe/London\" — abbreviations like EST are "
                + "fixed offsets that ignore summer time — or \"UTC\"")
        }
        guard TimeZone(identifier: timezone) != nil else {
            throw PolicyError("timezone: unknown zone '\(timezone)'")
        }

        var policy = Policy(
            timezone: timezone,
            clients: clients,
            windows: windows,
            lock: try parseLock(try top.object("lock", default: [:]), path: "lock"),
            blockedDomains: try parseDomains(
                try top.array("blocked_domains", default: []), path: "blocked_domains"
            ),
            exemptDestinations: try (try top.array("exempt_destinations", default: []))
                .enumerated()
                .map { index, entry in
                    let location = "exempt_destinations[\(index)]"
                    guard let text = entry as? String else {
                        throw PolicyError("\(location): expected a string")
                    }
                    return try Address.parseNetwork(text, path: location)
                }
        )
        policy.warnings = warnings(for: policy, timezoneGiven: document["timezone"] != nil)
        return policy
    }

    /// What validates but probably isn't meant. Same checks and wording as the
    /// box's policy._warnings.
    static func warnings(for policy: Policy, timezoneGiven: Bool) -> [String] {
        var found: [String] = []
        if !timezoneGiven {
            found.append("no timezone given, so every window runs in UTC. "
                         + "Add one, such as \"timezone\": \"America/New_York\"")
        }
        for key in policy.clients.keys.sorted() {
            guard let family = policy.clients[key]?.unmatchedFamily else { continue }
            found.append("\(key) has no mac, so on the box its IPv\(family) traffic "
                         + "is not blocked. Add its mac address")
        }
        if policy.blockedDomains.isEmpty {
            for window in policy.windows where window.mode == .soft {
                found.append("window '\(window.name)' is soft, but blocked_domains "
                             + "is empty, so it blocks nothing")
            }
        }
        for (index, network) in policy.exemptDestinations.enumerated()
        where network.value.contains("/") {
            found.append("exempt_destinations[\(index)] is a range, \(network.value): any "
                         + "device in it can relay the internet to you during a block (a "
                         + "proxy app on a phone). Exempt single devices where you can")
        }
        if policy.lock.unlockDelayMinutes == 0 {
            found.append("unlock_delay_minutes is 0: unlocks are instant, so this "
                         + "policy has no commitment layer")
        }
        return found
    }

    static func parse(data: Data) throws -> Policy {
        let decoded: Any
        do {
            decoded = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw PolicyError("not valid JSON: \(error.localizedDescription)")
        }
        guard let document = decoded as? [String: Any] else {
            throw PolicyError("expected a JSON object at the top level")
        }
        return try parse(document)
    }

    static func load(contentsOf url: URL) throws -> Policy {
        do {
            return try parse(data: try Data(contentsOf: url))
        } catch let error as PolicyError {
            throw error
        } catch {
            throw PolicyError(
                "cannot read policy file \(url.path): \(error.localizedDescription)"
            )
        }
    }
}

// MARK: - Pieces

/// Every selector kind a client may carry, with how to read it. A table
/// rather than two near-identical branches, so adding a kind is one row.
private let selectorReaders: [(key: String,
                               parse: @Sendable (String, String) throws -> Selector)] = [
    ("mac", Address.parseMAC),
    ("ip", Address.parseClientIP),
]

private func parseClients(
    _ raw: [String: Any], path: String
) throws -> [String: Client] {
    guard !raw.isEmpty else {
        throw PolicyError("\(path): define at least one client")
    }
    var clients: [String: Client] = [:]
    for key in raw.keys.sorted() {
        guard Policy.isSafeKey(key) else {
            throw PolicyError(
                "\(path): the key '\(key.debugDescription)' is not allowed — use letters, "
                + "digits, '_', '.' and '-', starting with a letter or digit, up to 32 long")
        }
        let location = "\(path).\(key)"
        guard let object = raw[key] as? [String: Any] else {
            throw PolicyError("\(location): expected an object")
        }
        let fields = Fields(raw: object, path: location)
        try fields.rejectUnknownKeys(["label"] + selectorReaders.map(\.key))

        var selectors: [Selector] = []
        for reader in selectorReaders where try fields.value(reader.key) != nil {
            // A mac that is not a string used to be skipped, so a client with
            // an ip as well lost its mac without a word.
            let text = try fields.string(reader.key)
            selectors.append(try reader.parse(text, "\(location).\(reader.key)"))
        }
        guard !selectors.isEmpty else {
            throw PolicyError(
                "\(location): needs a mac or ip so we can match this client"
            )
        }
        clients[key] = Client(
            label: try fields.string("label", default: key),
            selectors: selectors
        )
    }
    return clients
}

private func parseWindow(
    _ raw: [String: Any], path: String, knownClients: [String: Client]
) throws -> Window {
    let fields = Fields(raw: raw, path: path)
    try fields.rejectUnknownKeys(["name", "mode", "days", "start", "end", "clients"])

    let modeName = try fields.string("mode")
    guard let mode = Mode(rawValue: modeName) else {
        throw PolicyError(
            "\(path).mode: unknown mode '\(modeName)'. Use one of: \(Mode.wireNames)"
        )
    }

    var days: Set<Int> = []
    for (index, entry) in (try fields.array("days")).enumerated() {
        let location = "\(path).days[\(index)]"
        guard let text = entry as? String else {
            throw PolicyError("\(location): expected a day name")
        }
        days.formUnion(try Weekday.parse(text, path: location))
    }
    guard !days.isEmpty else {
        throw PolicyError("\(path).days: needs at least one day")
    }

    let startText = try fields.string("start")
    let endText = try fields.string("end")
    let start = try TimeOfDay.parse(startText, path: "\(path).start")
    let end = try TimeOfDay.parse(endText, path: "\(path).end", end: true)
    // Equal bounds could mean "no time at all" or "the whole day". Refusing is
    // the only answer that can't silently stop enforcing.
    guard start != end else {
        throw PolicyError(
            "\(path): start and end are both '\(startText)', which is ambiguous. "
            + "Use 00:00-24:00 for a whole day."
        )
    }

    var clientKeys: Set<String>?
    if try fields.value("clients") != nil {
        let entries = try fields.array("clients")
        guard !entries.isEmpty else {
            throw PolicyError(
                "\(path).clients: empty. Omit the field to mean all clients."
            )
        }
        let names = try parseStrings(entries, path: "\(path).clients")
        // ["*"] means every client, as on the box and in docs/policy.md. The
        // Mac used to refuse it, so a valid box policy failed here.
        if names == ["*"] {
            return try window(fields, mode: mode, days: days, start: start, end: end,
                              clientKeys: nil)
        }
        let unknown = names.filter { knownClients[$0] == nil }.sorted()
        guard unknown.isEmpty else {
            throw PolicyError(
                "\(path).clients: unknown client(s) "
                + unknown.map { "'\($0)'" }.joined(separator: ", ")
                + ". Known: " + knownClients.keys.sorted().joined(separator: ", ")
            )
        }
        clientKeys = Set(names)
    }

    return try window(fields, mode: mode, days: days, start: start, end: end,
                      clientKeys: clientKeys)
}

private func window(
    _ fields: Fields, mode: Mode, days: Set<Int>, start: Int, end: Int,
    clientKeys: Set<String>?
) throws -> Window {
    Window(
        // Required, as on the box: it is what validate and the logs call it.
        name: try fields.string("name"),
        mode: mode,
        days: days,
        startMinute: start,
        endMinute: end,
        clientKeys: clientKeys
    )
}

private func parseLock(_ raw: [String: Any], path: String) throws -> LockSettings {
    let rows = LockSettings.fields
    let fields = Fields(raw: raw, path: path)
    try fields.rejectUnknownKeys(rows.map(\.key))
    var settings = LockSettings()
    for row in rows {
        let location = "\(path).\(row.key)"
        let value = try fields.int(row.key, default: settings[keyPath: row.field])
        if value < 0 {
            throw PolicyError("\(location): must not be negative, got \(value)")
        }
        if value < row.minimum {
            throw PolicyError("\(location): must be at least \(row.minimum)")
        }
        settings[keyPath: row.field] = value
    }
    return settings
}

private func parseStrings(_ raw: [Any], path: String) throws -> [String] {
    try raw.enumerated().map { index, entry in
        guard let text = entry as? String, !text.isEmpty else {
            throw PolicyError("\(path)[\(index)]: expected a non-empty string")
        }
        try refuseUnsafeText(text, at: "\(path)[\(index)]")
        return text
    }
}

private func parseDomains(_ raw: [Any], path: String) throws -> [String] {
    try raw.enumerated().map { index, entry in
        guard let text = entry as? String, Policy.isDomainName(text) else {
            throw PolicyError(
                "\(path)[\(index)]: not a domain name — letters, digits, '-' and dots "
                + "only (an international name in its xn-- form)")
        }
        return text.lowercased()
    }
}

/// No control characters in any string: they reach logs, the terminal and
/// generated config. Same rule as the box (policy._refuse_unsafe_text).
func refuseUnsafeText(_ text: String, at location: String) throws {
    if text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
        throw PolicyError("\(location): contains a control character (a newline, a tab, ...)")
    }
}
