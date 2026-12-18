// InstallPaths — every path Layer 1 installs to, in one place.
//
// The shell installer used to carry its own copies of these. Two lists drift,
// and here drift means the installer hardens one path while the daemon reads
// another. `tidegatectl paths` prints this table as KEY=value lines and
// ops/install.sh reads it, so there is exactly one definition.

import Foundation

public enum InstallPaths {
    /// The daemon's binary. Under /usr/local/libexec rather than
    /// /usr/local/bin: launchd runs it as root, and the fewer people who can
    /// write to the directory the better. FileTrust checks that for real.
    public static let binary = "/usr/local/libexec/tidegatectl"
    public static let policy = "/etc/tidegate/policy.json"

    /// Read by pf.conf's `load anchor` at boot, so whoever can write this
    /// file writes the firewall.
    public static let anchorFile = "/etc/pf.anchors/tidegate"

    /// How to free a stranded Mac, in the one order that works: each job
    /// re-applies on its tick, so flushing the rules while either still runs
    /// is undone within seconds. Every message that advises a recovery uses
    /// this; some once said just "pfctl -F", which the jobs promptly undid.
    public static var recovery: String {
        "sudo launchctl bootout \(launchdTarget(watchdogLabel)); "
            + "sudo launchctl bootout \(launchdTarget(label)); "
            + "sudo pfctl -a \(PfRuleset.anchor) -F rules"
    }
    public static let pfConf = "/etc/pf.conf"

    /// launchd's name for one of our jobs, as launchctl takes it: they all
    /// live in the system domain, because they run as root.
    public static func launchdTarget(_ label: String) -> String { "system/\(label)" }

    /// Restarts the daemon, which reads its pin and settings only at start.
    public static var restartDaemon: String { "sudo launchctl kickstart -k \(launchdTarget(label))" }

    public static let plist = "/Library/LaunchDaemons/tidegate.daemon.plist"
    public static let label = "tidegate.daemon"
    public static let log = "/var/log/tidegate.log"

    /// A second job, on a timer, that enforces if the daemon is not running.
    /// Two switches instead of one: see runWatchdog's note.
    public static let watchdogPlist =
        "/Library/LaunchDaemons/tidegate.watchdog.plist"
    public static let watchdogLabel = "tidegate.watchdog"

    // MARK: - The commitment layer
    //
    // Under /var/db, not /etc: mutable state rather than configuration.
    // Whoever can write lock.json can end a wait, so both are root's alone and
    // `trust` checks it.

    public static let lockState = "/var/db/tidegate/lock.json"
    public static let ledger = "/var/db/tidegate/audit.jsonl"
    /// Read by the menu bar app. Root writes it after an enforcement tick;
    /// world-readable because it contains state, not secrets.
    public static let serviceStatus = "/var/db/tidegate/status.json"
    /// The on-demand gate's on/off and trusted networks. Root writes it.
    public static let gateSettings = "/var/db/tidegate/gate.json"
    /// Apps the user has brought to the front, which may sync while away.
    public static let knownApps = "/var/db/tidegate/known-apps.json"
    /// Programs the gate stopped lately, for the menu (StoppedPrograms.swift).
    public static let stoppedPrograms = "/var/db/tidegate/stopped.json"
    /// One file a day of recorded traffic, for the daily report
    /// (TrafficRecord.swift). Root only: it is a browsing history.
    public static let trafficDirectory = "/var/db/tidegate/traffic"
    /// The menu's quick pause, kept by root now (it was a file in the
    /// user's home that any of their programs could write: docs/09, M1).
    public static let quickPause = "/var/db/tidegate/quick-pause.json"
    /// Held by `selftest` while its block is loaded, so the daemon does not
    /// re-apply over it (SelfTestLease, docs/09 E3).
    public static let selfTestLease = "/var/db/tidegate/selftest-lease.json"
    /// While this file exists, the daemon logs who each connection was
    /// judged as, on the gate's side and the report's, to find why they
    /// disagreed (docs/09 A10). Root-only directory; off when absent.
    public static let debugAttribution = "/var/db/tidegate/debug-attribution"
    /// The installed app's code-signing requirement, pinned by setup. Only
    /// an app meeting it may use the control channel (Control.swift).
    public static let appRequirement = "/etc/tidegate/app-requirement"
    /// The policy the daemon loaded, copied when it starts. Committed
    /// commands refuse a /etc/tidegate/policy.json that differs from it
    /// (CommandFlags.editedPolicyRefusal).
    public static let policyInForce = "/var/db/tidegate/policy-in-force.json"

    /// The client this Mac is installed as: the `--client` the daemon's plist
    /// passes. Read from there rather than kept a second time, so the two
    /// cannot disagree. nil when not installed.
    public static func installedClient(plist: String = InstallPaths.plist) -> String? {
        installedArgument("--client", plist: plist)
    }

    /// The pause file, as the installed daemon was told. Commands that load
    /// rules by hand read it too, or they would drop a pause.
    public static func installedQuickPause(plist: String = InstallPaths.plist) -> String? {
        installedArgument("--quick-pause", plist: plist)
    }

    private static func installedArgument(_ name: String, plist: String) -> String? {
        guard let data = FileManager.default.contents(atPath: plist),
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any],
              let arguments = root["ProgramArguments"] as? [String],
              let flag = arguments.firstIndex(of: name),
              flag + 1 < arguments.count else { return nil }
        return arguments[flag + 1]
    }

    /// Root-only scratch space for the installer. Temp files that become
    /// /etc/pf.conf must never sit in a directory anyone else can write.
    public static let staging = "/etc/tidegate/.staging"

    // MARK: - The trial self-destruct

    /// Unix seconds. Its presence means enforcement is scheduled to be
    /// removed, which `doctor` treats as a failure: you must never be able to
    /// believe you are protected while a self-destruct is pending.
    public static let trialDeadline = "/etc/tidegate/trial-expires-at"
    public static let trialScript = "/usr/local/libexec/tidegate-trial"
    public static let trialPlist = "/Library/LaunchDaemons/tidegate.trial.plist"
    public static let trialLabel = "tidegate.trial"

    /// The uninstaller, installed beside the binary so the recovery card can
    /// name one fixed path. It must not depend on a repo checkout still
    /// existing on the day someone needs it.
    public static let uninstaller = "/usr/local/libexec/tidegate-uninstall"

    /// KEY=value lines for ops/install.sh to read. Shell-safe because every
    /// value is a literal absolute path with no spaces or quotes.
    public static let shellTable: [(key: String, value: String)] = [
        ("BINARY", binary),
        ("POLICY", policy),
        ("ANCHOR_FILE", anchorFile),
        ("PF_CONF", pfConf),
        ("PLIST", plist),
        ("LABEL", label),
        ("LOG", log),
        ("WATCHDOG_PLIST", watchdogPlist),
        ("WATCHDOG_LABEL", watchdogLabel),
        ("LOCK_STATE", lockState),
        ("LEDGER", ledger),
        ("SERVICE_STATUS", serviceStatus),
        ("QUICK_PAUSE", quickPause),
        ("APP_REQUIREMENT", appRequirement),
        ("TRAFFIC_DIRECTORY", trafficDirectory),
        ("GATE_SETTINGS", gateSettings),
        ("KNOWN_APPS", knownApps),
        ("STAGING", staging),
        ("TRIAL_DEADLINE", trialDeadline),
        ("TRIAL_SCRIPT", trialScript),
        ("TRIAL_PLIST", trialPlist),
        ("TRIAL_LABEL", trialLabel),
        ("UNINSTALLER", uninstaller),
    ]
}

/// Is a self-destruct armed? `ops/install.sh --trial N` writes a deadline so
/// a first install cannot strand the machine; this is how everything else
/// finds out, because enforcement you believe in while a timer is counting
/// down to remove it is worse than no enforcement.
public enum TrialExpiry {
    public enum State: Sendable, Equatable {
        case none
        case armed(Date)
        /// The file is there but holds no deadline we can read. Never treated
        /// as `none`: something armed it, and we cannot say when it fires.
        case unreadable(String)
    }

    public static func state(at path: String = InstallPaths.trialDeadline) -> State {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return .none
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let seconds = TimeInterval(trimmed) else {
            return .unreadable("\(path) holds \"\(trimmed)\", not a unix timestamp")
        }
        return .armed(Date(timeIntervalSince1970: seconds))
    }
}
