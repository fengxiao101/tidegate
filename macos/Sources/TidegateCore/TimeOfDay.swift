// TimeOfDay — "HH:MM" to minutes since midnight.
//
// Minutes, not Date: a window is a time of day repeated weekly, not an
// instant, and storing it as a Date would drag in a calendar and a timezone
// that the window itself has no opinion about.

import Foundation

public enum TimeOfDay {
    public static let minutesPerDay = 24 * 60

    /// "Until midnight". Windows are half-open — the end minute is excluded,
    /// so back-to-back windows never both claim it — which made 23:59 the
    /// latest expressible end and left the last minute of every day
    /// uncovered. Only ever an end: as a start it would just mean 00:00.
    public static let endOfDay = "24:00"

    public static func parse(_ text: String, path: String, end: Bool = false) throws -> Int {
        if text == endOfDay {
            guard end else {
                throw PolicyError("\(path): 24:00 is an end time only (it means 'until midnight')")
            }
            return minutesPerDay
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        // ASCII digits only, checked before Int(), which also accepts a sign:
        // "+9:00" used to parse here while the box refused it. The box parses
        // with the same rules; shared/conformance/policy-errors.json pins both.
        let digitsOnly = parts.allSatisfy { $0.allSatisfy { ("0"..."9").contains($0) } }
        guard parts.count == 2, digitsOnly,
              parts[0].count == 2, parts[1].count == 2,
              let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...23).contains(hour), (0...59).contains(minute)
        else {
            throw PolicyError("\(path): expected 24-hour HH:MM, got '\(text)'")
        }
        return hour * 60 + minute
    }

    public static func format(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }
}
