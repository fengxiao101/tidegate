// Wording — counts in words, shared by every screen that says them, so the
// menu, the check and the report cannot count differently.

public enum Wording {
    /// "1 server", "3 servers".
    public static func plural(_ count: Int, _ one: String, _ many: String) -> String {
        "\(count) \(count == 1 ? one : many)"
    }

    /// "once", "3 times".
    public static func times(_ count: Int) -> String {
        count == 1 ? "once" : "\(count) times"
    }
}
