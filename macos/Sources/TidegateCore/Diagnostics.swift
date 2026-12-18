// Diagnostics — "is Tidegate working?", in plain words, for the menu's
// Check Tidegate window. The command line has `doctor` for the technical
// answer; this one is for someone who has never heard of a firewall.
//
// Built only from what the menu app can read without root: the service's
// status file, the gate settings, whether the service is installed, and the
// app's own state. So it can say "the service has not checked in", never
// "pf's anchor is empty": proving the block is the service's job.

import Foundation

public struct DiagnosticCheck: Equatable, Sendable {
    public enum Result: String, Sendable {
        case good
        /// Working, but worth knowing (paused, watching, remote access on).
        case note
        case problem

        /// For VoiceOver and the copied text, where the icon is not seen.
        public var spoken: String {
            switch self {
            case .good: "OK"
            case .note: "Note"
            case .problem: "Problem"
            }
        }
    }

    public let result: Result
    public let title: String
    /// One or two plain sentences: what it means and, for a problem, what
    /// to do.
    public let detail: String
}

public enum Diagnostics {
    /// Whether the menu opens by itself at login (SMAppService.mainApp).
    public enum LoginItem: Equatable, Sendable {
        case on
        case off
        /// Registered, but macOS wants it approved in System Settings.
        case needsApproval
        case failed(String)
    }

    /// Whether macOS lets Tidegate notify, as the menu app last asked.
    public enum Notifications: Sendable {
        case on, off, notAsked
        /// Not asked about (debug snapshots): no line for it.
        case unknown
    }

    public struct Inputs: Sendable {
        public var installed: Bool
        public var status: ServiceStatus?
        public var statusError: String?
        public var settings: GateSettings
        public var needsPairing: Bool
        public var loginItem: LoginItem
        public var notifications: Notifications
        public var now: Date

        public init(installed: Bool, status: ServiceStatus?, statusError: String? = nil,
                    settings: GateSettings, needsPairing: Bool = false, loginItem: LoginItem,
                    notifications: Notifications = .unknown, now: Date) {
            self.installed = installed
            self.status = status
            self.statusError = statusError
            self.settings = settings
            self.needsPairing = needsPairing
            self.loginItem = loginItem
            self.notifications = notifications
            self.now = now
        }
    }

    /// Every check, most basic first: if the service is not answering,
    /// nothing below it can be trusted, and the list stops there.
    public static func checks(_ inputs: Inputs) -> [DiagnosticCheck] {
        guard inputs.installed else {
            return [DiagnosticCheck(result: .problem, title: "Set up",
                                    detail: "Tidegate is not set up on this Mac yet. Click Set Up Tidegate in the menu.")]
        }
        var checks = [DiagnosticCheck(result: .good, title: "Set up",
                                      detail: "Tidegate's background service is installed.")]
        let service = serviceCheck(inputs)
        checks.append(service)
        guard service.result == .good, let status = inputs.status else { return checks }
        checks.append(protectionCheck(status, inputs))
        if inputs.needsPairing {
            checks.append(DiagnosticCheck(
                result: .problem, title: "This copy of the app",
                detail: "The service does not recognise this copy of Tidegate, so the menu cannot change "
                    + "anything. Click Pair in the menu and enter your password."))
        }
        if status.phase == .gate {
            checks += gateChecks(status, inputs)
        }
        checks.append(loginCheck(inputs.loginItem))
        if let notifications = notificationsCheck(inputs.notifications) { checks.append(notifications) }
        return checks
    }

    /// Plain text of the list, for Copy: what someone helping would ask for.
    public static func text(_ checks: [DiagnosticCheck], at now: Date) -> String {
        let lines = checks.map { "[\($0.result.spoken)] \($0.title): \($0.detail)" }
        return (["Tidegate check, \(now.formatted(date: .abbreviated, time: .shortened))"] + lines)
            .joined(separator: "\n") + "\n"
    }

    // MARK: - The checks

    private static func serviceCheck(_ inputs: Inputs) -> DiagnosticCheck {
        let title = "Background service"
        if let error = inputs.statusError {
            return DiagnosticCheck(result: .problem, title: title,
                                   detail: "Its report cannot be read (\(error)). " + restartAdvice)
        }
        guard let status = inputs.status else {
            return DiagnosticCheck(result: .problem, title: title,
                                   detail: "It has never checked in. " + restartAdvice)
        }
        let age = inputs.now.timeIntervalSince(status.updatedAt)
        // A report from the future means the clock moved: not proof of life.
        guard age <= MenuState.staleAfter, age >= -MenuState.staleAfter else {
            let minutes = max(1, Int(abs(age) / 60))
            return DiagnosticCheck(result: .problem, title: title,
                                   detail: "It has not checked in for \(Wording.plural(minutes, "minute", "minutes")). "
                                    + restartAdvice)
        }
        return DiagnosticCheck(result: .good, title: title,
                               detail: "It is running and checked in \(max(0, Int(age))) seconds ago.")
    }

    private static func protectionCheck(_ status: ServiceStatus, _ inputs: Inputs) -> DiagnosticCheck {
        let title = "Protection"
        switch status.phase {
        case .gate where status.verified:
            return DiagnosticCheck(result: .good, title: title,
                                   detail: "On. Its rules are in place and were checked.")
        case .gate:
            return DiagnosticCheck(result: .problem, title: title,
                                   detail: "On, but Tidegate could not confirm it is protecting this Mac. "
                                    + restartAdvice + forHelpers(status.detail))
        case .available:
            return DiagnosticCheck(result: .note, title: title,
                                   detail: "Off. This Mac has normal internet. Turn on Tidegate in the menu to protect it.")
        case .quickPause:
            let until = status.quickPauseEndsAt.map { " until \($0.formatted(date: .omitted, time: .shortened))" }
                ?? " until you resume"
            return DiagnosticCheck(result: .note, title: title,
                                   detail: "The internet is switched off\(until). The local network still works.")
        case .scheduledOrLocked:
            return DiagnosticCheck(result: .note, title: title,
                                   detail: "A schedule is blocking the internet right now. It ends on its own.")
        case .problem:
            return DiagnosticCheck(result: .problem, title: title,
                                   detail: "Tidegate cannot tell what it is blocking right now. "
                                    + restartAdvice + forHelpers(status.detail))
        }
    }

    private static let restartAdvice = "Restart the Mac; if this stays, set Tidegate up again."

    /// The service's own words are technical: kept, but labelled as such.
    private static func forHelpers(_ detail: String) -> String {
        detail.isEmpty ? "" : " (For someone helping you: \(detail))"
    }

    private static func gateChecks(_ status: ServiceStatus, _ inputs: Inputs) -> [DiagnosticCheck] {
        var checks: [DiagnosticCheck] = []
        let settings = inputs.settings
        if settings.watching(at: inputs.now), let until = settings.watchUntil {
            checks.append(DiagnosticCheck(
                result: .note, title: "First week",
                detail: "Tidegate is only watching until \(until.formatted(date: .abbreviated, time: .omitted)): "
                    + "nothing is blocked yet. \"Would have stopped\" in the menu shows what it would block."))
        }
        let trusted = status.gate?.trustedNetwork ?? false
        checks.append(DiagnosticCheck(
            result: .good, title: "This network",
            detail: trusted
                ? "Trusted: printers, file shares and other devices here can reach this Mac."
                : "Not trusted: other devices here cannot reach this Mac. Trust it in the menu if it is your home or office."))
        if settings.strictWhilePresent {
            checks.append(DiagnosticCheck(
                result: .note, title: "Strict mode",
                detail: "On: the internet stays closed even while you use the Mac, so new connections can take "
                    + "a second. Turn it off in the menu if things feel slow."))
        }
        if settings.remoteAccess {
            checks.append(DiagnosticCheck(
                result: .note, title: "Remote access",
                detail: "On: Remote Login (SSH) and Screen Sharing accept connections from anywhere. "
                    + "Turn it off in the menu if you do not use them."))
        }
        return checks
    }

    /// GOTCHA: with notifications off, every notice is dropped without a
    /// word: the end of a pause and the daily report went unannounced in
    /// the VM (2026-12-18), and nothing in the menu said why.
    private static func notificationsCheck(_ state: Notifications) -> DiagnosticCheck? {
        let title = "Notifications"
        switch state {
        case .on:
            return DiagnosticCheck(result: .good, title: title,
                                   detail: "Tidegate can tell you when a pause ends and when the daily report is ready.")
        case .notAsked:
            return DiagnosticCheck(result: .good, title: title,
                                   detail: "Tidegate will ask the first time it has something to tell you.")
        case .off:
            return DiagnosticCheck(result: .note, title: title,
                                   detail: "Notifications are off for Tidegate, so you are not told when a pause ends "
                                    + "or the daily report is ready. Turn them on in System Settings, Notifications, "
                                    + "Tidegate.")
        case .unknown:
            return nil
        }
    }

    private static func loginCheck(_ item: LoginItem) -> DiagnosticCheck {
        let title = "Open at login"
        switch item {
        case .on:
            return DiagnosticCheck(result: .good, title: title, detail: "The menu starts by itself when you log in.")
        case .off:
            return DiagnosticCheck(result: .note, title: title,
                                   detail: "The menu will not start by itself after a restart. Protection still runs, "
                                    + "but Tidegate notices calls and the app you are using only while the menu is open.")
        case .needsApproval:
            return DiagnosticCheck(result: .note, title: title,
                                   detail: "macOS is waiting for you to allow Tidegate in System Settings, "
                                    + "General, Login Items.")
        case .failed(let reason):
            return DiagnosticCheck(result: .note, title: title,
                                   detail: "macOS would not add Tidegate to your login items (\(reason)).")
        }
    }
}
