// AdminCommand — the exact commands the menu app runs as root behind the
// macOS administrator prompt (Set Up, Pair, Uninstall).
//
// Two rules, both from the 2026-12-15 review (docs/09: M2, and "The security review"):
//   - Root never inherits the app's environment. `do shell script ... with
//     administrator privileges` passes PATH and BASH_ENV through, and malware
//     can set those for the app's next launch; root would then run its `sed`.
//     Every command starts with `env -i` and a fixed PATH.
//   - Setup never runs scripts from the app in /Applications, which any admin
//     user's process can rewrite while the password prompt waits. It copies
//     the bundle somewhere only root can write, checks the copy is exactly the
//     running app (its code hash), and runs the copy.
//
// WATCH OUT: everything here runs as root. Paths are absolute; arguments are
// passed as positional parameters ($1, $2), never pasted into script text.

import Foundation

public enum AdminCommand {
    /// The only PATH any root command of ours sees.
    public static let safePath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// argv for `program args…` with nothing inherited.
    public static func clean(_ program: String, _ arguments: [String]) -> [String] {
        ["/usr/bin/env", "-i", "PATH=\(safePath)", program] + arguments
    }

    /// Set Up: copy, check, run the copy's app-setup.sh. `requirement` is the
    /// running app's own (CodeIdentity.ownRequirement), so a bundle swapped or
    /// edited on disk fails the check and nothing of it runs as root.
    public static func setUp(bundle: String, requirement: String, extra: [String] = []) -> [String] {
        clean("/bin/bash", ["-c", setUpScript, "tidegate-setup", bundle, requirement] + extra)
    }

    /// $1 the bundle, $2 the requirement, then app-setup.sh's own arguments.
    static let setUpScript = """
        set -eu
        umask 077
        stage="$(/usr/bin/mktemp -d /private/tmp/tidegate-setup.XXXXXX)"
        trap '/bin/rm -rf "$stage"' EXIT
        bundle="$1"; requirement="$2"; shift 2
        /usr/bin/ditto "$bundle" "$stage/Tidegate.app"
        if ! /usr/bin/codesign --verify --strict -R="$requirement" "$stage/Tidegate.app" 2>/dev/null; then
            echo "This copy of Tidegate has changed since it was opened, so setup stopped. Nothing was installed." >&2
            exit 1
        fi
        "$stage/Tidegate.app/Contents/Resources/ops/app-setup.sh" --requirement "$requirement" "$@"
        """
}
