// CommandFlags — which command-line flags mean something to which commands.
//
// tidegatectl parses options once for every command, so a flag given to the
// wrong command used to be accepted and ignored: `apply --mode block_all`
// applied the schedule as usual and said nothing, and a documented test
// relied on it. A flag that does nothing is worse than an error — the person
// believes they asked for something. Lives here, not in the CLI, so it can be
// tested: one entry below is a security property.
import Foundation

public enum CommandFlags {
    /// Changing the installed state takes the installed policy, nothing else.
    /// `unlock request --commit --policy weak.json` used to take the delay,
    /// the unlock's length and the emergency allowance from weak.json: an
    /// instant, year-long unlock the ledger recorded as an ordinary one. A
    /// setup with its own --lock-state is unaffected. Same rule on the box
    /// (__main__._refuse_a_foreign_policy).
    ///
    /// The ledger too: `--ledger /dev/null` spent an emergency with no record,
    /// and deleting lock.json then refilled the allowance — the ledger is the
    /// floor only if every committed change writes to it. Paths are compared
    /// by device and inode, not by spelling: /System/Volumes/Data/private/...
    /// is the same directory as /private/... through a firmlink, and slipped
    /// past a string comparison. (Third adversarial review.)
    public static func foreignPolicyRefusal(
        commit: Bool, lockStatePath: String, policyPath: String,
        ledgerPath: String = InstallPaths.ledger
    ) -> String? {
        guard commit, sameFile(lockStatePath, InstallPaths.lockState) else { return nil }
        if !sameFile(policyPath, InstallPaths.policy) {
            return "with --commit, only the installed policy (\(InstallPaths.policy)) counts, "
                + "not \(policyPath). To change it: ops/install.sh --policy \(policyPath)"
        }
        if !sameFile(ledgerPath, InstallPaths.ledger) {
            return "with --commit, changes to the installed lock are recorded in the "
                + "installed ledger (\(InstallPaths.ledger)), not \(ledgerPath)"
        }
        return nil
    }

    /// The client too, for the same commands: `apply --commit --client
    /// phone` loaded another device's (unblocked) rules, and the daemon's
    /// tamper check, keyed on the file it had just been handed, said nothing.
    public static func otherClientRefusal(given: String?, installed: String?) -> String? {
        guard let installed, let given, given != installed else { return nil }
        return "with --commit, this Mac is client '\(installed)' (as installed), not '\(given)'. "
            + "To change it: ops/install.sh --client \(given), which is gated like a policy change"
    }

    /// Commands that change the installed state *according to the policy*,
    /// and so must use the policy the daemon is enforcing. Not `run` — the
    /// daemon defines what is in force — nor `watchdog`, which must enforce
    /// whatever it can.
    public static let followsPolicyInForce: Set<String> = ["apply", "unlock", "selftest"]

    /// Committed, one of followsPolicyInForce, against the installed lock:
    /// only then do the client and edited-policy refusals apply.
    public static func changesInstalledState(
        command: String, commit: Bool, lockStatePath: String
    ) -> Bool {
        commit && followsPolicyInForce.contains(command)
            && sameFile(lockStatePath, InstallPaths.lockState)
    }

    /// Editing /etc/tidegate/policy.json under a running daemon changes
    /// nothing it enforces (it keeps what it loaded), but a committed `unlock`
    /// re-read the file: delay 0 and a year-long unlock, recorded as ordinary.
    /// So the file must still be the one the daemon loaded (its copy at
    /// InstallPaths.policyInForce). nil `inForce`: no daemon has recorded one.
    public static func editedPolicyRefusal(installed: Data?, inForce: Data?) -> String? {
        guard let inForce, installed != inForce else { return nil }
        return "\(InstallPaths.policy) has changed since the daemon loaded it, so it is not "
            + "the policy being enforced. Install it with ops/install.sh (which checks it "
            + "and restarts the daemon), or put the file back."
    }

    /// Whether two paths name the same file: the device and inode of the
    /// nearest existing ancestor, plus the rest of the path. Works for files
    /// that do not exist yet, and sees through symlinks and firmlinks alike.
    public static func sameFile(_ first: String, _ second: String) -> Bool {
        identity(first) == identity(second)
    }

    private static func identity(_ path: String) -> String {
        var head = resolved(path)
        var tail: [String] = []
        while !head.isEmpty {
            var info = stat()
            if stat(head, &info) == 0 {
                return "\(info.st_dev):\(info.st_ino)/" + tail.reversed().joined(separator: "/")
            }
            if head == "/" { break }
            tail.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
        }
        return resolved(path)
    }

    /// The file a path means, as Python's Path.resolve() gives it: links
    /// followed even when dangling, and the nearest existing ancestor
    /// resolved, so /etc reads as /private/etc whether or not the file exists
    /// yet. Not URL.resolvingSymlinksInPath, which leaves a missing path alone
    /// and strips "/private" from only some.
    static func resolved(_ path: String) -> String {
        var current = path
        for _ in 0..<16 {  // a loop of links stops here instead of spinning
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current)
            else { break }
            current = target.hasPrefix("/")
                ? target : (current as NSString).deletingLastPathComponent + "/" + target
        }
        var head = current
        var tail: [String] = []
        while !head.isEmpty, head != "/" {
            if let real = realpath(head, nil) {
                defer { free(real) }
                return ([String(cString: real)] + tail.reversed()).joined(separator: "/")
            }
            tail.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
        }
        return current
    }

    /// Flags only some commands use, and which. Flags every command shares
    /// (--policy, --client, the state paths, --help) are not listed.
    public static let specific: [String: Set<String>] = [
        "--mode": ["rules"],
        // Read-only commands only, and that is a security property, not
        // tidiness: allowing --at on anything that changes state would let
        // any moment be chosen, which is an unlock with extra steps.
        "--at": ["status", "rules"],
        "--clients": ["unlock"],
        "--count": ["log"],
        "--interval": ["run"],
        "--quick-pause": ["run", "watchdog"],
        "--dry-run": ["run", "watchdog"],
        "--commit": ["apply", "run", "selftest", "unlock", "watchdog", "record-forced", "gate", "pin-app", "pause"],
    ]

    /// Why this command should refuse these flags, or nil if it uses them all.
    public static func refusal(command: String, given: Set<String>) -> String? {
        for flag in given.sorted() {
            guard let users = specific[flag], !users.contains(command) else { continue }
            return "\(flag) does nothing for `\(command)` — it is for: "
                + users.sorted().joined(separator: ", ")
        }
        return nil
    }
}
