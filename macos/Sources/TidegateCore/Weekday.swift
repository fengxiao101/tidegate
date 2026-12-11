// Weekday — day-of-week names, aliases, and the one numbering conversion.
//
// WATCH OUT: this is the highest-risk parity bug in the project. Python's
// `datetime.weekday()` is 0=Monday..6=Sunday. Foundation's `.weekday`
// component is 1=Sunday..7=Saturday. The policy files are written against
// Python's numbering, so everything here stores 0=Monday and converts at the
// single point where Foundation is consulted.

import Foundation

public enum Weekday {
    /// Index 0 = Monday, matching the Python layer's stored day numbers.
    public static let names = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]

    /// Convenience spellings. Expanded at parse time, so nothing downstream
    /// needs to know they exist.
    static let aliases: [(name: String, days: Set<Int>)] = [
        ("everyday", Set(0...6)),
        ("weekdays", Set(0...4)),
        ("weekends", Set([5, 6])),
    ]

    static var acceptedSpellings: String {
        (names + aliases.map(\.name)).joined(separator: ", ")
    }

    /// Foundation's 1=Sunday component to our 0=Monday index.
    /// Sunday 1 -> 6, Monday 2 -> 0, ... Saturday 7 -> 5.
    static func index(fromFoundationWeekday weekday: Int) -> Int {
        (weekday + 5) % 7
    }

    static func parse(_ raw: String, path: String) throws -> Set<Int> {
        let name = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if let alias = aliases.first(where: { $0.name == name }) {
            return alias.days
        }
        if let index = names.firstIndex(of: name) {
            return [index]
        }
        throw PolicyError(
            "\(path): unknown day '\(raw)'. Use one of: \(acceptedSpellings)"
        )
    }
}
