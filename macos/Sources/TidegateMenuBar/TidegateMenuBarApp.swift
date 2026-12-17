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

    /// The header line: watching and strict change what "on" means.
    var title: String {
        if case .protected = state, watchUntil != nil { return "On · watching, not blocking yet" }
        if case .protected = state, strict { return "On · strict, opening on demand" }
        return state.title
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
        case .needsSetup, .available, .pausing, .resuming: .secondary
        }
    }
}

// MARK: - The menu

struct TidegateMenu: View {
    @EnvironmentObject private var model: MenuBarModel

    var body: some View {
        menuBody
    }

    var menuBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            content
            if model.needsPairing {
                HStack {
                    caption("The service does not recognise this copy of Tidegate.")
                    Button("Pair", action: model.pair).controlSize(.small)
                }
            }
            ForEach([model.sendError, model.adminFailure].compactMap { $0 }, id: \.self) {
                Text($0)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Toggle("Open at Login", isOn: Binding(get: { model.loginItem == .on },
                                                      set: { model.setOpensAtLogin($0) }))
                    .toggleStyle(.checkbox)
                    .font(.caption)
                Spacer()
                Button("Check Tidegate…", action: model.showCheck)
                    .buttonStyle(.plain)
                    .font(.caption)
                    .help("Whether Tidegate is working, in plain words")
            }
            HStack {
                if model.state.canUninstall {
                    Button(model.adminRunning == .uninstall ? "Uninstalling…" : "Uninstall…",
                           action: model.uninstall)
                        .buttonStyle(.plain)
                        .font(.caption)
                        .disabled(model.adminRunning != nil)
                }
                Spacer()
                Button("Quit Tidegate") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .help("Quitting the menu does not end a pause; the service keeps it.")
            }
        }
        .padding(16)
        .frame(width: 300)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: model.state.symbolName)
                .font(.title2)
                .foregroundStyle(model.state.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Tidegate").font(.headline)
                Text(model.title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .needsSetup:
            SetupView()
        case .available:
            primaryButton("Turn On Tidegate") { model.setGate(true) }
            caption("The internet stays open to what you use, and closes to "
                    + "everything else. Nothing you do should change. The first week "
                    + "it only watches, so you can allow what you need before it blocks.")
            ReportRow()
            OfflineNow()
        case .pausing, .resuming:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.state == .pausing
                     ? "Applying the block and checking it holds…"
                     : "Lifting the pause…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
        case .quickPause(let endsAt):
            primaryButton("Resume Internet", action: model.resume)
            LabeledContent("Ends", value: endsAt.map {
                $0.formatted(date: .omitted, time: .shortened)
            } ?? "When you resume")
            LabeledContent("Local network", value: "Available")
        case .scheduledOrLocked:
            caption("A schedule or locked session owns this block. "
                    + "Resume cannot lift it; it ends on its own.")
        case .protected(let open, let trusted, let blocked):
            if let until = model.watchUntil {
                WatchBanner(until: until)
            }
            caption(model.strict
                    ? "Each server opens only for the app you are using, work you started "
                      + "and apps you use. Unknown programs get nothing, and nothing can connect in."
                    : open
                    ? "Open to what you are using. Nothing can connect in."
                    : "Apps you use still reach their servers. Unknown programs "
                      + "cannot reach the internet, and nothing can connect in.")
            HStack {
                LabeledContent("This network", value: trusted ? "Trusted" : "Not trusted")
                Spacer()
                Button(trusted ? "Stop trusting" : "Trust") { model.trustThisNetwork(!trusted) }
                    .controlSize(.small)
                    .help("Trusted: printers, file shares and other devices here are reachable.")
            }
            if blocked > 0 {
                LabeledContent("Unknown programs stopped", value: "\(blocked)")
            }
            StoppedList()
            Button("Turn Off Tidegate") { model.setGate(false) }
                .controlSize(.small)
            StrictOption()
            RemoteAccessOption()
            ReportRow()
            OfflineNow()
        case .notResponding(let message):
            caption(message)
            caption("The internet may or may not be paused right now.")
            if model.hasUnconfirmedRequest {
                Button("Try Again", action: model.retry)
            }
        case .problem(let detail):
            caption("Tidegate cannot confirm what is being enforced.")
            Text(detail)
                .font(.caption.monospaced())
                .foregroundStyle(.red)
                .textSelection(.enabled)
        }
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Strict mode: a small option under the main switch, never beside it.
/// The warning is in the alert that turning it on shows, and here.
private struct StrictOption: View {
    @EnvironmentObject private var model: MenuBarModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle("Strict: open only when needed, even while I'm here",
                   isOn: Binding(get: { model.strict }, set: { model.setStrict($0) }))
                .toggleStyle(.checkbox)
                .font(.caption)
            // fixedSize: the warning is the point of this option, so it
            // wraps rather than ending in "…" when the menu is crowded.
            Text("May slow things down: a short pause each time an app connects to something new.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 20)
        }
    }
}

/// The watch week: what it is, and the way out of it early.
private struct WatchBanner: View {
    @EnvironmentObject private var model: MenuBarModel
    let until: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Watching until \(until.formatted(date: .abbreviated, time: .omitted)). Nothing is "
                 + "blocked going out yet: Tidegate notes what it would stop while you are away, "
                 + "so you can allow what you need first.")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Button("Start Protecting Now", action: model.protectNow)
                .controlSize(.small)
        }
        .padding(8)
        .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// "Stopped recently": every program the gate refused (or, watching, would
/// have), so a block is never silent. A list, never a pop-up (docs/08 §9).
private struct StoppedList: View {
    @EnvironmentObject private var model: MenuBarModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.watchUntil == nil ? "Stopped recently" : "Would have stopped")
                .font(.caption.weight(.semibold))
            if model.stopped.isEmpty {
                Text("Nothing yet. If something is not working, look here first.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.stopped.prefix(6), id: \.family) { program in
                StoppedRow(program: program)
            }
            if model.stopped.count > 6 {
                Text("and \(model.stopped.count - 6) more").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .onAppear(perform: model.loadStopped)
        // GOTCHA: a menu bar window keeps its views between openings, so
        // onAppear runs only the first time: the list stayed "Nothing yet"
        // while the gate stopped a program 106 times (VM, 2026-12-17).
        // Opening the menu makes its window key, so reload then too.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.loadStopped()
        }
    }
}

private struct StoppedRow: View {
    @EnvironmentObject private var model: MenuBarModel
    let program: StoppedProgram

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 1) {
                Text(program.name).font(.caption)
                Text(detail).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if program.allowable {
                Button("Allow") { model.allow(program) }
                    .accessibilityLabel("Allow \(program.name)")
            }
            Button {
                model.keepBlocked(program)
            } label: {
                Image(systemName: "xmark")
            }
            .help("Keep blocked and remove from this list")
            // The icon alone reads as "x mark" to VoiceOver.
            .accessibilityLabel("Keep \(program.name) blocked")
        }
        .controlSize(.small)
    }

    private var detail: String {
        let times = program.count == 1 ? "once" : "\(program.count) times"
        let when = program.last.formatted(date: .omitted, time: .shortened)
        let signed: String
        if program.allowable {
            signed = program.identifier
        } else if program.family.hasPrefix("apple:") {
            // Said the same of macOS's location service as of curl, until
            // the demo recording (docs/09 A12).
            switch program.generalTool {
            case true?: signed = "a tool built into macOS: stays blocked"
            case false?: signed = "part of macOS: waits until you are back"
            case nil: signed = "built into macOS: stays blocked"
            }
        } else {
            signed = "unsigned: stays blocked"
        }
        return "\(signed) · \(times), last \(when)"
    }
}

/// Remote access: off by default, behind a warning, beside Strict.
private struct RemoteAccessOption: View {
    @EnvironmentObject private var model: MenuBarModel

    var body: some View {
        Toggle("Allow remote access (SSH, Screen Sharing) from anywhere",
               isOn: Binding(get: { model.remoteAccess }, set: { model.setRemoteAccess($0) }))
            .toggleStyle(.checkbox)
            .font(.caption)
    }
}

/// The daily traffic report, on demand. It also arrives by notification
/// each morning (DailyReports.deliverIfDue).
private struct ReportRow: View {
    @EnvironmentObject private var reports: DailyReports

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Daily report").font(.caption)
                Spacer()
                if reports.loading { ProgressView().controlSize(.small) }
                Button("Yesterday") { reports.show(day: Self.day(offset: -1)) }
                    .accessibilityLabel("Show yesterday's report")
                Button("Today so far") { reports.show(day: Self.day(offset: 0)) }
                    .accessibilityLabel("Show today's report so far")
            }
            .controlSize(.small)
            .disabled(reports.loading)
            if let failure = reports.failure {
                Text(failure).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static func day(offset: Int) -> String {
        let date = Calendar.current.date(byAdding: .day, value: offset, to: Date()) ?? Date()
        return TrafficRecorder.dayName(date)
    }
}

/// The quick pause, now a secondary action: "go offline now", for a while.
private struct OfflineNow: View {
    @EnvironmentObject private var model: MenuBarModel

    var body: some View {
        DisclosureGroup("Go offline now") {
            Picker("For", selection: $model.duration) {
                ForEach(DurationChoice.allCases) { Text($0.label).tag($0) }
            }
            Button("Go Offline", action: model.pause)
            Text("Cuts the internet entirely; the local network keeps working.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .font(.caption)
    }
}

private struct SetupView: View {
    @EnvironmentObject private var model: MenuBarModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tidegate uses a small background service to pause internet "
                 + "traffic for this Mac. It does not turn off Wi-Fi or close apps.")
                .fixedSize(horizontal: false, vertical: true)

            Button(action: model.setUpService) {
                if model.adminRunning == .setUp {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Setting up and testing…")
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Text("Set Up Tidegate").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.adminRunning != nil)


            Text("Asks for an administrator password once, then pauses the "
                 + "internet for a few seconds to prove the block works. "
                 + "If the test fails, everything is removed again.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
