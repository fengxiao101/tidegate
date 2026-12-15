// Mode — how hard a window blocks.
//
// Declared least to most restrictive, and `Comparable` follows that order, so
// "the strictest active window wins" is just `max()`. No precedence table to
// drift out of step with the Python layer, and overlapping windows can never
// accidentally unblock.

/// Wire names match the policy JSON exactly; the Python layer reads the same
/// strings, so changing one here silently desynchronises the two layers.
public enum Mode: String, CaseIterable, Codable, Comparable, Sendable {
    case allow = "allow"
    case soft = "soft"
    case blockAll = "block_all"

    /// Position in `allCases`, i.e. declaration order. Derived rather than
    /// stored so there is one ordering, not an `Int` that can disagree.
    private var strictness: Int {
        Mode.allCases.firstIndex(of: self) ?? 0
    }

    public static func < (lhs: Mode, rhs: Mode) -> Bool {
        lhs.strictness < rhs.strictness
    }

    /// For error messages and `--mode` help, so the accepted spellings come
    /// from the enum rather than a second hand-maintained list.
    public static var wireNames: String {
        allCases.map(\.rawValue).joined(separator: ", ")
    }
}
