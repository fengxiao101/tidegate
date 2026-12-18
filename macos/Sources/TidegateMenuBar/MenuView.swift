// MenuView — what drops down from the menu bar icon.
//
// One card says the state in a word and a line, with the switch beside it.
// Below it only what someone may need now: what was stopped, and the
// report. Everything rarer is in Settings, so the menu stays short.
//
// WATCH OUT: this is a menu bar *window* (MenuBarExtra .window style). It
// keeps its views between openings, so anything that must be fresh reloads
// on didBecomeKey, not onAppear; and it may keep its height when the
// content shrinks, so the menu sets it (MenuWindow).

import AppKit
import SwiftUI
import TidegateCore

struct TidegateMenu: View {
    @EnvironmentObject private var model: MenuBarModel
    @StateObject private var window = MenuWindow()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StatusCard()
            content
            notices
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 320)
        // Its natural height, measured as it changes, so the window follows.
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { proxy in
            Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in window.fit(height) }
        })
        .background(WindowFinder(found: window))
        // Asking the service on every opening also finds an app the service
        // no longer trusts, in any state, so Pair is offered at once.
        .onAppear(perform: model.loadStopped)
        // GOTCHA: onAppear runs only on the first opening (see the header):
        // the list stayed "Nothing yet" while the gate stopped a program 106
        // times (VM, 2026-12-17). Opening the menu makes its window key.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.loadStopped()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .needsSetup:
            SetupView()
        case .available:
            ReportButton()
        case .pausing, .resuming:
            EmptyView()
        case .quickPause:
            WideButton(title: "Back Online", action: model.resume)
        case .scheduledOrLocked:
            Explainer("A schedule owns this block. It ends on its own.")
        case .protected:
            if model.watchUntil != nil { WatchCard() }
            StoppedSection()
            ReportButton()
        case .notResponding(let message):
            Explainer(message + " The internet may or may not be paused right now.")
            if model.hasUnconfirmedRequest {
                WideButton(title: "Try Again", action: model.retry)
            }
        case .problem(let detail):
            Explainer("Tidegate cannot confirm what it is enforcing.")
            WideButton(title: "Check Tidegate", action: model.showCheck)
            Text(detail)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// Pairing and failures: rare, so shown only when they happen.
    @ViewBuilder
    private var notices: some View {
        if model.needsPairing {
            HStack {
                Text("This copy of Tidegate is new to its service.")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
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
    }

    private var footer: some View {
        HStack {
            SettingsMenu()
            Spacer()
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Quitting the menu does not turn Tidegate off; the service keeps running.")
        }
        .font(.callout)
    }
}

// MARK: - The status card

/// The state at a glance: an icon (shape and colour, so it reads without
/// colour vision), one word, one line, and the switch.
private struct StatusCard: View {
    @EnvironmentObject private var model: MenuBarModel

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: model.state.symbolName)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(model.tint.gradient, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.headline).font(.title3.weight(.semibold))
                Text(model.subline)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            trailing
        }
        .padding(12)
        .background(model.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var trailing: some View {
        switch model.state {
        case .available, .protected:
            // A switch, not a button: it says what it does and where it is.
            Toggle("Tidegate", isOn: Binding(get: { model.state != .available },
                                             set: { model.setGate($0) }))
                .toggleStyle(MainSwitch())
                .labelsHidden()
                .accessibilityLabel(model.state == .available ? "Turn Tidegate on" : "Turn Tidegate off")
        case .pausing, .resuming:
            ProgressView().controlSize(.small)
        default:
            EmptyView()
        }
    }
}

extension MenuBarModel {
    /// The menu with the objects it reads, for the app and the snapshots.
    var menu: some View {
        TidegateMenu().environmentObject(self).environmentObject(reports)
    }

    /// Blue while watching: green would claim a protection not given yet.
    var tint: Color {
        if state.isProtected, watchUntil != nil { return .blue }
        return state.color
    }

    /// The status card's word.
    var headline: String {
        switch state {
        case .needsSetup: "Not set up"
        case .available: "Off"
        case .pausing: "Going offline…"
        case .resuming: "Coming back online…"
        case .quickPause: "Offline"
        case .scheduledOrLocked: "Blocked by schedule"
        case .protected: watchUntil == nil ? "Protected" : "Learning"
        case .notResponding: "Not responding"
        case .problem: "Needs attention"
        }
    }

    /// The status card's line: what that word means right now.
    var subline: String {
        switch state {
        case .needsSetup: "One password, once"
        case .available: "Normal internet"
        case .pausing, .resuming: "Checking that it holds"
        case .quickPause(let endsAt):
            endsAt.map { "Until \($0.formatted(date: .omitted, time: .shortened))" }
                ?? "Until you come back online"
        case .scheduledOrLocked: "Ends on its own"
        case .protected(let open, _, _):
            if let until = watchUntil { "Starts blocking \(until.formatted(.dateTime.month(.abbreviated).day()))" }
            else if strict { "Strict: opens only when needed" }
            else if open { "Open for what you're using" }
            else { "Closed while away" }
        case .notResponding: "The service did not answer"
        case .problem: "It cannot confirm it is working"
        }
    }
}

// MARK: - Stopped recently

/// Every program the gate refused (or, watching, would have), so a block is
/// never silent. A list, never a pop-up (docs/08 §9).
private struct StoppedSection: View {
    @EnvironmentObject private var model: MenuBarModel
    /// More would push the report out of the menu.
    private let shown = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(heading)
                    .font(.subheadline.weight(.semibold))
                if !model.stopped.isEmpty { CountBubble(count: model.stopped.count, tint: .secondary) }
            }
            if model.stopped.isEmpty {
                Label("Nothing stopped yet", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .symbolRenderingMode(.multicolor)
                    .help("If something isn't working, look here first.")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.stopped.prefix(shown).enumerated()), id: \.element.family) { index, program in
                        if index > 0 { Divider().padding(.leading, 44) }
                        StoppedRow(program: program)
                    }
                }
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                if model.stopped.count > shown {
                    Text("and \(model.stopped.count - shown) more")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// "Would have" only when every row is a first-week one: the list
    /// outlives a reinstall, so real blocks from before can sit in it.
    private var heading: String {
        let onlyWatchWeek = model.watchUntil != nil && model.stopped.allSatisfy(\.wouldHave)
        return onlyWatchWeek ? "Would have stopped" : "Stopped recently"
    }
}

private struct StoppedRow: View {
    @EnvironmentObject private var model: MenuBarModel
    let program: StoppedProgram

    var body: some View {
        HStack(spacing: 10) {
            icon
            VStack(alignment: .leading, spacing: 1) {
                Text(program.name).font(.callout.weight(.medium)).lineLimit(1)
                Label(kind.words, systemImage: kind.badge)
                    .font(.caption)
                    .foregroundStyle(kind.wordsStyle)
                    .labelStyle(TightLabel())
            }
            Spacer(minLength: 4)
            CountBubble(count: program.count, tint: kind.wordsStyle)
                .help(tries)
                .accessibilityLabel(tries)
            if program.allowable {
                Button("Allow") { model.allow(program) }
                    .controlSize(.small)
                    .accessibilityLabel("Allow \(program.name)")
            }
            Button {
                model.keepBlocked(program)
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Keep blocked and remove from this list")
            // The icon alone reads as "x mark" to VoiceOver.
            .accessibilityLabel("Keep \(program.name) blocked")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
    }

    /// The app's own icon when macOS knows it (only a signed program's
    /// identifier is a bundle ID), else a symbol in its maker's colour.
    @ViewBuilder
    private var icon: some View {
        let known = program.allowable
            ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: program.identifier) : nil
        Group {
            if let known {
                Image(nsImage: NSWorkspace.shared.icon(forFile: known.path)).resizable()
            } else {
                Image(systemName: kind.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(kind.tint)
                    .frame(width: 26, height: 26)
                    .background(kind.tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
    }

    private var tries: String {
        let times = "Tried \(Wording.times(program.count))"
        return "\(times), last at \(program.last.formatted(date: .omitted, time: .shortened))"
    }

    private var kind: Kind { Kind(program) }

    /// Who made it, in a few words and a badge: the fact that decides what
    /// to do about it.
    private struct Kind {
        let symbol: String
        let badge: String
        let tint: Color
        let words: String
        /// Stays blocked reads in its colour; waiting is ordinary.
        var wordsStyle: Color { tint == .secondary ? .secondary : tint }

        init(_ program: StoppedProgram) {
            let maker: String
            let outcome: String?
            if program.allowable {
                (symbol, badge, tint, maker, outcome) = ("app.badge.checkmark", "checkmark.seal.fill", .blue,
                                                         "Known maker", nil)
            } else if program.family.hasPrefix("apple:") {
                // Said the same of macOS's location service as of curl,
                // until the demo recording (docs/09 A12).
                switch program.generalTool {
                case false?:
                    (symbol, badge, tint, maker, outcome) = ("apple.logo", "clock.fill", .secondary,
                                                             "Part of macOS", "waits for you")
                case true?:
                    (symbol, badge, tint, maker, outcome) = ("terminal", "hand.raised.fill", .orange,
                                                             "Built-in tool", "blocked")
                case nil:
                    (symbol, badge, tint, maker, outcome) = ("apple.logo", "hand.raised.fill", .orange,
                                                             "macOS", "blocked")
                }
            } else {
                (symbol, badge, tint, maker, outcome) = ("questionmark.app.dashed", "questionmark.diamond.fill",
                                                         .red, "Unknown maker", "blocked")
            }
            // The first week blocks nothing, so it must not say "blocked".
            words = program.wouldHave ? maker : [maker, outcome].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

// MARK: - The rest of the menu

/// The watch week: what it is, and the way out of it early.
private struct WatchCard: View {
    @EnvironmentObject private var model: MenuBarModel
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("First week: noting what it would stop, so you can allow what you need.",
                  systemImage: "eye")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Button("Start Protecting Now", action: model.protectNow)
                .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// The daily report, one click away. It also arrives each morning as a
/// notification (DailyReports.deliverIfDue).
private struct ReportButton: View {
    @EnvironmentObject private var reports: DailyReports

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                reports.show(day: DailyReports.day(offset: 0))
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 7))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Today's report").font(.callout.weight(.medium))
                        Text("What went online, in plain words")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if reports.loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }
                }
                .padding(8)
                .contentShape(Rectangle())
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .disabled(reports.loading)
            .accessibilityLabel("Show today's report")
            if let failure = reports.failure {
                Text(failure).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Everything rarer than the switch, the list and the report.
private struct SettingsMenu: View {
    @EnvironmentObject private var model: MenuBarModel
    @EnvironmentObject private var reports: DailyReports

    var body: some View {
        Menu {
            if case .protected(_, let trusted, _) = model.state {
                Toggle("Trust This Network", isOn: Binding(get: { trusted },
                                                           set: { model.trustThisNetwork($0) }))
                // Strict and remote access warn before they turn on.
                Toggle("Strict Mode…", isOn: Binding(get: { model.strict }, set: { model.setStrict($0) }))
                Toggle("Allow Remote Access…", isOn: Binding(get: { model.remoteAccess },
                                                             set: { model.setRemoteAccess($0) }))
                Divider()
            }
            if model.state == .available || model.state.isProtected {
                Menu("Go Offline") {
                    ForEach(DurationChoice.allCases) { choice in
                        Button(choice.label) { model.pause(for: choice) }
                    }
                }
            }
            Button("Yesterday's Report") { reports.show(day: DailyReports.day(offset: -1)) }
            Divider()
            Toggle("Open at Login", isOn: Binding(get: { model.loginItem == .on },
                                                  set: { model.setOpensAtLogin($0) }))
            Button("Check Tidegate…", action: model.showCheck)
            if model.state.canUninstall {
                Button(model.adminRunning == .uninstall ? "Uninstalling…" : "Uninstall Tidegate…",
                       action: model.uninstall)
                    .disabled(model.adminRunning != nil)
            }
        } label: {
            Label("Settings", systemImage: "gearshape")
                .font(.callout)
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
    }
}

private struct SetupView: View {
    @EnvironmentObject private var model: MenuBarModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            WideButton(title: model.adminRunning == .setUp ? "Setting up and testing…" : "Set Up Tidegate",
                       busy: model.adminRunning == .setUp, action: model.setUpService)
                .disabled(model.adminRunning != nil)
            Explainer("Needs your password once. It tests the block, and undoes "
                      + "everything if the test fails.")
        }
    }
}

// MARK: - Small parts

private struct Explainer: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The on/off switch, drawn: AppKit's greys out whenever its window is not
/// key, so "On" looked like "Off" in the pictures in docs/ and the demo.
private struct MainSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            Capsule()
                .fill(configuration.isOn ? Color.green : Color.gray.opacity(0.4))
                .frame(width: 46, height: 26)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(.white).shadow(radius: 1, y: 0.5).padding(2)
                }
                .animation(.snappy(duration: 0.15), value: configuration.isOn)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}

/// A number in a pill: how many times, or how many programs.
private struct CountBubble: View {
    let count: Int
    let tint: Color

    var body: some View {
        Text(count >= 1000 ? "999+" : "\(count)")
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.15), in: Capsule())
    }
}

/// Icon and words closer together than a standard Label.
private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

private struct WideButton: View {
    let title: String
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small) }
                Text(title)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }
}

// MARK: - How each state looks

extension MenuState {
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

    var isProtected: Bool {
        if case .protected = self { return true }
        return false
    }
}

// MARK: - The window's height

/// GOTCHA: a MenuBarExtra window grows with its content but may never
/// shrink back, leaving the menu floating in an empty band (docs/09, M13).
/// Whether it does turned on build details as small as one print line in a
/// test app, so it is a race inside SwiftUI. Setting the height ourselves,
/// as soon as the content's height changes, won every time in the VM.
@MainActor
final class MenuWindow: ObservableObject {
    weak var window: NSWindow?

    /// The window's height to the content's, its top edge kept under the
    /// menu bar.
    func fit(_ height: CGFloat) {
        // After this layout pass: the window may still be resizing itself.
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.window, height > 0 else { return }
            let content = window.contentRect(forFrameRect: window.frame)
            guard abs(content.height - height) > 0.5 else { return }
            // A minimum left from a taller moment would refuse the shrink.
            window.contentMinSize = NSSize(width: content.width, height: height)
            let fitted = NSRect(x: content.minX, y: content.maxY - height, width: content.width, height: height)
            window.setFrame(window.frameRect(forContentRect: fitted), display: true)
        }
    }
}

/// Hands the menu's NSWindow to MenuWindow once it exists.
private struct WindowFinder: NSViewRepresentable {
    let found: MenuWindow

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            if found.window == nil { found.window = view.window }
        }
    }
}
