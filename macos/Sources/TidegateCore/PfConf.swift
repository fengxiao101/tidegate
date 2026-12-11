// PfConf — the lines we add to /etc/pf.conf, and taking them away again.
//
// /etc/pf.conf is the main pf configuration macOS loads at boot. Two lines of
// ours make it evaluate our anchor (`anchor "tidegate"`) and fill it from a
// file (`load anchor "tidegate" from ...`).
//
// One definition for both directions. They used to live in install.sh (echo)
// and uninstall.sh (sed) separately, with the marker comment written twice,
// and the two had drifted: uninstall left behind a blank line install had
// added, so pf.conf was never quite restored.
//
// Pure text in, text out: no root, no files. The scripts do the backup, the
// parse-check and the install around it.
//
// WATCH OUT: removing these lines and deleting the anchor file must happen in
// that order (uninstall.sh). A `load anchor` line naming a missing file breaks
// pf for the whole system, Apple's own anchors included.
public enum PfConf {
    static let marker = "# --- Tidegate (internet blocker). Added by tidegatectl pfconf."
    static let notes = [
        "# To uninstall, remove these lines AND THEN the anchor file.",
        "# Removing the file first breaks pf entirely.",
    ]

    public static var anchorLine: String { "anchor \"\(PfRuleset.anchor)\"" }

    public static func loadLine(anchorFile: String) -> String {
        "load \(anchorLine) from \"\(anchorFile)\""
    }

    /// Does this pf.conf make pf evaluate our anchor? `anchor "x"`, not `load
    /// anchor "x"`, which only fills it: matching both called a half-install
    /// healthy, a bug ops/install.sh once had. The installer and doctor both
    /// ask here, so they cannot disagree about a line.
    public static func referencesAnchor(_ text: String) -> Bool {
        activeLines(text).contains { $0.hasPrefix(anchorLine) }
    }

    /// Does this pf.conf load our anchor's rules from the file at boot? A line
    /// that only mentions it later (`anchor "x" # load anchor ...`) does not:
    /// doctor once said it did, while the installer said it did not.
    public static func loadsAnchorFile(_ text: String) -> Bool {
        activeLines(text).contains { $0.hasPrefix("load " + anchorLine) }
    }

    /// pf.conf with whichever of our two lines are missing appended, under a
    /// blank line and a marker. Unchanged if both are already active. A line
    /// that is present but commented out does not count: that is the state a
    /// careless edit leaves, and it references nothing.
    public static func adding(to text: String, anchorFile: String) -> String {
        let hasAnchor = referencesAnchor(text)
        let hasLoad = loadsAnchorFile(text)
        guard !hasAnchor || !hasLoad else { return text }

        var out = text
        // Terminate an unterminated last line, or our marker would be glued
        // onto it. GOTCHA: removal cannot tell this newline was ours, so a
        // file that did not end in a newline comes back ending in one.
        if !out.isEmpty && !out.hasSuffix("\n") { out += "\n" }
        var block = ["", marker] + notes
        if !hasAnchor { block.append(anchorLine) }
        if !hasLoad { block.append(loadLine(anchorFile: anchorFile)) }
        return out + block.joined(separator: "\n") + "\n"
    }

    /// pf.conf with every line we could have added taken away again,
    /// including the blank line we put before the marker. For a file that
    /// ended in a newline, `removing(adding(x)) == x` exactly.
    public static func removing(from text: String) -> String {
        var kept: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isOurMarker(trimmed) {
                // The blank line directly above our marker is ours too.
                if kept.last?.isEmpty == true { kept.removeLast() }
                continue
            }
            if isOurComment(trimmed) || isOurRule(trimmed) { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n")
    }

    private static func isOurMarker(_ line: String) -> Bool { line == marker }

    private static func isOurComment(_ line: String) -> Bool { notes.contains(line) }

    private static func isOurRule(_ line: String) -> Bool {
        line.hasPrefix(anchorLine) || line.hasPrefix("load " + anchorLine)
    }

    private static func activeLines(_ text: String) -> [String] {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }
}
