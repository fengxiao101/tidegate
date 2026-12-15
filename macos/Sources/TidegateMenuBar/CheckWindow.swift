// CheckWindow — "Check Tidegate…": the plain-language diagnostics window,
// and the login item that keeps the menu running after a restart.
//
// What the checks say is decided in TidegateCore (Diagnostics.swift), where
// it is tested; this file only shows it.

import AppKit
import ServiceManagement
import SwiftUI
import TidegateCore

/// Open at Login, through macOS's own login items (SMAppService, macOS 13+).
///
/// GOTCHA: registering can fail for an app that is not properly signed
/// (kSMErrorInvalidSignature, SMAppService.h), which may include this
/// ad-hoc build. A failure is shown in the check, never hidden. VM-TEST.
enum LoginItem {
    static var state: Diagnostics.LoginItem {
        switch SMAppService.mainApp.status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        case .notRegistered, .notFound: .off
        @unknown default: .off
        }
    }

    /// nil on success, or why not, for the menu.
    static func set(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

@MainActor
final class CheckWindow {
    private var window: NSWindow?

    func show(_ checks: [DiagnosticCheck]) {
        let view = CheckView(checks: checks, checkedAt: Date())
        if let window {
            window.contentView = NSHostingView(rootView: view)
        } else {
            let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
                                   styleMask: [.titled, .closable, .resizable],
                                   backing: .buffered, defer: false)
            created.title = "Check Tidegate"
            created.isReleasedWhenClosed = false
            created.contentView = NSHostingView(rootView: view)
            created.center()
            window = created
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

struct CheckView: View {
    let checks: [DiagnosticCheck]
    let checkedAt: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(checks.enumerated()), id: \.offset) { _, check in
                        row(check)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Text("Checked \(checkedAt.formatted(date: .omitted, time: .standard))")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Diagnostics.text(checks, at: checkedAt), forType: .string)
                }
                .help("Copy this list, to send to someone helping you")
            }
        }
        .padding(16)
        .frame(minWidth: 400, minHeight: 300)
    }

    private func row(_ check: DiagnosticCheck) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol(check.result))
                .foregroundStyle(color(check.result))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(check.title).font(.headline)
                // No text selection: it splits the row for VoiceOver, and
                // Copy gives the whole list anyway.
                Text(check.detail)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // One element for VoiceOver: "Problem. Background service. It has…"
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(check.result.spoken). \(check.title). \(check.detail)")
    }

    private func symbol(_ result: DiagnosticCheck.Result) -> String {
        switch result {
        case .good: "checkmark.circle.fill"
        case .note: "info.circle.fill"
        case .problem: "exclamationmark.triangle.fill"
        }
    }

    private func color(_ result: DiagnosticCheck.Result) -> Color {
        switch result {
        case .good: .green
        case .note: .secondary
        case .problem: .red
        }
    }
}
