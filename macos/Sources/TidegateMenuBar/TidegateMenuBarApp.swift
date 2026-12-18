// TidegateMenuBarApp — the normal, small control surface for the Mac engine.
//
// This process never runs pfctl and never claims a click succeeded. It asks
// the root service over XPC (Control.swift) and shows whatever the service's
// root-owned status file says (MenuState in TidegateCore decides which state
// that is, so it can be tested).
//
// WATCH OUT: Set Up, Pair and Uninstall run as root behind the password
// prompt (AdminCommand.swift): from a verified root-only copy of this bundle,
// with an empty environment. A shared release should register the daemon
// with SMAppService from a Developer ID–signed bundle instead (docs/09, M2).

import AppKit
import Combine
import SwiftUI
import TidegateCore

@main
struct TidegateMenuBarApp: App {
    @StateObject private var model = MenuBarModel()

    init() {
        #if DEBUG
        MenuSnapshots.runIfRequested()
        #endif
    }

    var body: some Scene {
        MenuBarExtra {
            TidegateMenu()
                .environmentObject(model)
                .environmentObject(model.reports)
        } label: {
            Image(systemName: model.state.symbolName)
                .accessibilityLabel("Tidegate: \(model.state.title)")
        }
        .menuBarExtraStyle(.window)
    }
}

enum DurationChoice: String, CaseIterable, Identifiable {
    case indefinite
    case twentyFiveMinutes
    case oneHour

    var id: Self { self }

    var label: String {
        switch self {
        case .indefinite: "Until I resume"
        case .twentyFiveMinutes: "25 minutes"
        case .oneHour: "1 hour"
        }
    }

    func end(from now: Date) -> Date? {
        switch self {
        case .indefinite: nil
        case .twentyFiveMinutes: now.addingTimeInterval(25 * 60)
        case .oneHour: now.addingTimeInterval(60 * 60)
        }
    }
}

/// The things that need the administrator password.
enum AdminAction: Equatable {
    case setUp
    case uninstall
    /// Let this copy of the app control the service, after it was rebuilt or
    /// updated (its code hash changed, so the service no longer trusts it).
    case pair

    /// Shown in the password dialog, so it names Tidegate, not osascript.
    var prompt: String {
        switch self {
        case .setUp: "Tidegate needs your password once to install its background service."
        case .uninstall: "Tidegate needs your password to remove its background service."
        case .pair: "Tidegate needs your password to trust this copy of the app."
        }
    }
}

@MainActor
final class MenuBarModel: ObservableObject {
    @Published private(set) var state: MenuState = .needsSetup
    @Published var duration: DurationChoice = .indefinite
    @Published private(set) var sendError: String?
    @Published private(set) var adminRunning: AdminAction?
    @Published private(set) var adminFailure: String?
    /// The service refused this copy of the app (not the pinned one).
    @Published private(set) var needsPairing = false
    /// Strict mode (docs/08 §6.5), as saved by the service.
    @Published private(set) var strict = false
    /// The watch week's end, while it runs (docs/08 §6.7).
    @Published private(set) var watchUntil: Date?
    @Published private(set) var remoteAccess = false
    /// "Stopped recently", as the service last sent it.
    @Published private(set) var stopped: [StoppedProgram] = []
    /// Open at Login, as macOS last reported it (CheckWindow.swift).
    @Published private(set) var loginItem: Diagnostics.LoginItem = .off
    private let checkWindow = CheckWindow()

    private let client = ControlClient()
    /// The daily traffic report (DailyReport.swift).
    let reports: DailyReports
    private var ticks = 0
    private var reporter: UserReporter?
    private var status: ServiceStatus?
    private var statusError: String?
    private var unconfirmed: UnconfirmedRequest?
    private var timer: AnyCancellable?
    /// A fixed picture (debug snapshots): never asks the service.
    private var isPreview = false

    /// For rendering a fixed state (debug snapshots): no timer, no files.
    init(showing state: MenuState, strict: Bool = false, watchUntil: Date? = nil,
         stopped: [StoppedProgram] = []) {
        self.state = state
        self.strict = strict
        self.watchUntil = watchUntil
        self.stopped = stopped
        isPreview = true
        reports = DailyReports(client: client)
    }

    init() {
        reports = DailyReports(client: client)
        reports.listenForClicks()
        loginItem = LoginItem.state
        refresh()
        reporter = UserReporter(client: client)
        reporter?.start()
        // Once a second: a timed pause's end and a service that stops
        // answering both need to show up without the user clicking anything.
        timer = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.everySecond() }
    }

    private func everySecond() {
        refresh()
        ticks += 1
        // Once a minute is plenty for a report due once a day.
        if ticks % 60 == 1, FileManager.default.fileExists(atPath: InstallPaths.plist) {
            reports.deliverIfDue()
        }
    }

    func refresh() {
        let settings = GateSettings.load()
        strict = settings.strictWhilePresent
        remoteAccess = settings.remoteAccess
        watchUntil = settings.watching(at: Date()) ? settings.watchUntil : nil
        let loaded = ServiceStatus.load()
        status = loaded.status
        statusError = loaded.error
        if let unconfirmed, status?.requestID == unconfirmed.id {
            self.unconfirmed = nil
        }
        let previous = state
        state = MenuState.derive(
            status: status,
            readError: loaded.error,
            installed: FileManager.default.fileExists(atPath: InstallPaths.plist),
            pending: unconfirmed,
            now: Date()
        )
        if MenuState.pauseEndedOnItsOwn(from: previous, to: state) { announcePauseEnded() }
    }

    /// The person may have walked away expecting to stay offline.
    private func announcePauseEnded() {
        let body: String
        switch state {
        case .protected: body = "Your pause is over. The internet is back, and Tidegate is protecting this Mac."
        case .scheduledOrLocked: body = "Your pause is over, but a schedule is still blocking the internet."
        default: body = "Your pause is over. The internet is back on."
        }
        DailyReports.post(title: "Internet pause ended", body: body, identifier: "pause-ended-\(UUID().uuidString)")
    }

    func setOpensAtLogin(_ on: Bool) {
        if let failure = LoginItem.set(on) {
            loginItem = .failed(failure)
        } else {
            loginItem = LoginItem.state
        }
    }

    /// "Check Tidegate…": what Diagnostics makes of what this app can see.
    func showCheck() {
        refresh()
        loginItem = LoginItem.state
        let inputs = Diagnostics.Inputs(
            installed: FileManager.default.fileExists(atPath: InstallPaths.plist),
            status: status, statusError: statusError, settings: GateSettings.load(),
            needsPairing: needsPairing, loginItem: loginItem, now: Date())
        checkWindow.show(Diagnostics.checks(inputs))
    }

    func pause() {
        send(paused: true, endsAt: duration.end(from: Date()))
    }

    func resume() {
        send(paused: false, endsAt: nil)
    }

    /// Re-sends whatever the unanswered request asked for.
    func retry() {
        guard let unconfirmed else { return refresh() }
        unconfirmed.pausing ? pause() : resume()
    }

    var hasUnconfirmedRequest: Bool { unconfirmed != nil }

    /// The main switch: the on-demand gate (docs/08).
    func setGate(_ on: Bool) {
        ask { control, reply in control.setGate(on, reply: reply) }
    }

    /// Strict is opt-in, and only after the warning: it is the one setting
    /// that can make the Mac feel slower.
    func setStrict(_ on: Bool) {
        if on {
            let alert = NSAlert()
            alert.messageText = "Turn on Strict mode?"
            alert.informativeText = "Strict keeps your internet closed even while you are "
                + "using your Mac. It opens only for the app you are using, things you started, "
                + "and apps you use regularly.\n\n"
                + "This can make things slower. A website or app may pause for about a second "
                + "each time it connects to something new. If anything feels slow or stops "
                + "working, turn Strict off in this menu."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Turn On Strict Mode")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        ask { control, reply in control.setStrict(on, reply: reply) }
    }

    /// End the watch week now: protection starts at once.
    func protectNow() {
        ask { control, reply in control.setWatching(false, reply: reply) }
    }

    /// Incoming connections are the one thing the gate always refuses, so
    /// this asks first.
    func setRemoteAccess(_ on: Bool) {
        if on {
            let alert = NSAlert()
            alert.messageText = "Allow remote access?"
            alert.informativeText = "Remote Login (SSH) and Screen Sharing will accept connections "
                + "from anywhere on the internet, not only your trusted networks. Turn this on only "
                + "if you connect to this Mac from elsewhere, and use strong passwords."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Allow Remote Access")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        ask { control, reply in control.setRemoteAccess(on, reply: reply) }
    }

    /// Ask the service for "Stopped recently". Called when the menu opens.
    func loadStopped() {
        guard !isPreview else { return }
        client.stoppedPrograms { list, failure in
            Task { @MainActor in
                if let list { self.stopped = list }
                if let failure { self.sendError = failure }
            }
        }
    }

    func allow(_ program: StoppedProgram) {
        let alert = NSAlert()
        alert.messageText = "Let \(program.name) connect?"
        alert.informativeText = "It will be treated like an app you use: it may reach its servers "
            + "while you are away. Allow it only if you know what it is."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ask { control, reply in control.allowProgram(program.family, reply: reply) }
        stopped.removeAll { $0.family == program.family }
    }

    func keepBlocked(_ program: StoppedProgram) {
        ask { control, reply in control.dismissProgram(program.family, reply: reply) }
        stopped.removeAll { $0.family == program.family }
    }

    func trustThisNetwork(_ trust: Bool) {
        ask { control, reply in control.trustCurrentNetwork(trust, reply: reply) }
    }

    private func send(paused: Bool, endsAt: Date?) {
        let id = UUID()
        unconfirmed = UnconfirmedRequest(id: id, pausing: paused, sentAt: Date())
        let seconds = endsAt?.timeIntervalSince1970 ?? 0
        ask { control, reply in
            control.setQuickPause(paused, endsAt: seconds, id: id.uuidString, reply: reply)
        }
        refresh()
    }

    /// One request to the service. A refusal is shown, never swallowed; a
    /// refusal of this app's signature offers pairing.
    private func ask(_ call: @escaping (TidegateControl, @escaping @Sendable (String?) -> Void) -> Void) {
        client.send(call, reply: { failure in
            Task { @MainActor in
                self.sendError = failure
                if failure == nil { self.needsPairing = false }
                if failure != nil { self.unconfirmed = nil }
                self.refresh()
            }
        }, unreachable: {
            // Not for a refusal the service sent: offering a password prompt
            // for those would train people to approve Pair prompts.
            Task { @MainActor in
                self.needsPairing = FileManager.default.fileExists(atPath: InstallPaths.plist)
            }
        })
    }

    /// Trust this copy: the installed, root-owned tidegatectl pins this
    /// running app's own code identity, not whatever is at its path.
    func pair() {
        guard let requirement = CodeIdentity.ownRequirement() else {
            adminFailure = "Tidegate could not read its own signature, so it cannot pair. Rebuild it."
            return
        }
        runAsAdministrator(.pair, AdminCommand.clean(
            InstallPaths.binary, ["pin-app", Bundle.main.bundlePath, requirement, "--commit"]))
    }

    func setUpService() {
        let script = Bundle.main.resourceURL?
            .appendingPathComponent("ops/app-setup.sh").path ?? ""
        guard FileManager.default.isExecutableFile(atPath: script),
              let requirement = CodeIdentity.ownRequirement() else {
            adminFailure = "The app is incomplete or unsigned. Rebuild it."
            return
        }
        runAsAdministrator(.setUp, AdminCommand.setUp(bundle: Bundle.main.bundlePath, requirement: requirement))
    }

    /// The root-owned copy the installer put beside the binary, not the one
    /// in this bundle: whoever can write the bundle cannot change what runs.
    /// It refuses while a block is loaded (no --force), so a schedule cannot
    /// be lifted from here.
    func uninstall() {
        let alert = NSAlert()
        alert.messageText = "Uninstall Tidegate?"
        alert.informativeText = "This removes the background service and its "
            + "firewall rules. You will be asked for an administrator password."
        alert.addButton(withTitle: "Uninstall")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        runAsAdministrator(.uninstall, AdminCommand.clean(InstallPaths.uninstaller, ["--commit"]))
    }

    /// `command`: a full argv from AdminCommand, which never inherits this
    /// app's environment.
    private func runAsAdministrator(_ action: AdminAction, _ command: [String]) {
        guard adminRunning == nil else { return }
        adminRunning = action
        adminFailure = nil
        Task.detached {
            let failure = AdministratorScript.run(command, prompt: action.prompt)
            await MainActor.run {
                self.adminRunning = nil
                self.adminFailure = failure
                self.refresh()
                // Set Up is the person asking to be protected, and the menu
                // reports calls and the app in front: keep it running.
                if action == .setUp, failure == nil, self.loginItem == .off {
                    self.setOpensAtLogin(true)
                }
            }
        }
    }
}

/// Runs a script as root behind the standard macOS administrator prompt.
/// Returns nil on success, or a sentence for the user.
///
/// Through /usr/bin/osascript, not NSAppleScript: NSAppleScript is only safe
/// on the main thread, and setup takes a minute the menu must not freeze for.
enum AdministratorScript {
    /// AppleScript's code for "the user pressed Cancel".
    private static let userCancelled = "(-128)"

    static func run(_ argv: [String], prompt: String) -> String? {
        let command = argv.map(shellQuote).joined(separator: " ")
        let source = "do shell script \(appleScriptLiteral(command)) "
            + "with prompt \(appleScriptLiteral(prompt)) with administrator privileges"

        // Belt and braces: AdminCommand already starts with `env -i`.
        let result: Subprocess.Result
        do {
            result = try Subprocess.run("/usr/bin/osascript", ["-e", source],
                                        environment: ["PATH": AdminCommand.safePath])
        } catch {
            return "Could not show the administrator prompt: \(error)"
        }
        guard result.status != 0 else { return nil }
        let detail = result.stderr

        if detail.contains(userCancelled) {
            return "Cancelled. Nothing was changed."
        }
        return cleaned(detail)
    }

    /// osascript reports "0:123: execution error: <message> (1)"; keep the
    /// message, which is the script's own last line of stderr.
    private static func cleaned(_ detail: String) -> String {
        var message = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = message.range(of: "execution error: ") {
            message = String(message[range.upperBound...])
        }
        if let code = message.range(of: #" \(-?\d+\)$"#, options: .regularExpression) {
            message.removeSubrange(code)
        }
        return message.isEmpty ? "The administrator action failed." : message
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

// MARK: - How each state looks

extension MenuState {
    var title: String {
        switch self {
        case .needsSetup: "Not set up"
        case .available: "Off · normal internet"
        case .pausing: "Pausing…"
        case .resuming: "Resuming…"
        case .quickPause: "Internet paused"
        case .scheduledOrLocked: "Blocked by schedule"
        case .protected(let open, _, _): open ? "On · open for you" : "On · closed while you are away"
        case .notResponding: "Not responding"
        case .problem: "Needs attention"
        }
    }

    /// Shape as well as color, so the state reads without color vision.
    var symbolName: String {
        switch self {
        case .needsSetup: "network.badge.shield.half.filled"
        case .available: "network"
        case .pausing, .resuming: "arrow.triangle.2.circlepath"
        case .quickPause: "pause.circle.fill"
        case .scheduledOrLocked: "lock.fill"
        case .protected: "checkmark.shield.fill"
        case .notResponding, .problem: "exclamationmark.triangle.fill"
        }
    }

    /// Not while anything is blocked: the uninstaller would refuse anyway
    /// (it is gated), and Resume is the right door for a quick pause.
    var canUninstall: Bool {
        switch self {
        // The gate is not a commitment: Uninstall works while it is on.
        case .available, .notResponding, .problem, .protected: true
        case .needsSetup, .pausing, .resuming, .quickPause, .scheduledOrLocked: false
        }
    }

    var color: Color {
        switch self {
        case .quickPause: .blue
        case .scheduledOrLocked: .orange
        case .protected: .green
        case .notResponding, .problem: .red
        case .needsSetup, .available, .pausing, .resuming: .gray
        }
    }
}
