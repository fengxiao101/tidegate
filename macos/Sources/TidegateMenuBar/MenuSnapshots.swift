// MenuSnapshots — debug builds only: render every menu state to a PNG.
//
//   swift run TidegateMenuBar --snapshot /some/dir
//   swift run TidegateMenuBar --show-state 2f-on-stopped
//
// A menu bar window cannot be captured by most screenshot tools, and most
// states need a root service to reach. This draws each one offscreen.

#if DEBUG
import AppKit
import SwiftUI
import TidegateCore

enum MenuSnapshots {
    static func runIfRequested() {
        let arguments = CommandLine.arguments
        // `--media`: what UserReporter would say about calls right now.
        if arguments.contains("--media") {
            print("microphone in use: \(MediaDevices.microphoneInUse())")
            print("camera in use:     \(MediaDevices.cameraInUse())")
            exit(0)
        }
        // `--narrate-sample`: the on-device AI's summaries of a sample day.
        // `--report-sample`: the everyday version of a sample day, as text.
        if arguments.contains("--report-sample") {
            print(AuditReport.sample().simpleText())
            exit(0)
        }
        if arguments.contains("--narrate-sample") {
            let report = AuditReport.sample()
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                for technical in [false, true] {
                    print("--- \(technical ? "technical" : "simple") ---")
                    print(await ReportNarrator.narrate(report, technical: technical))
                }
                done.signal()
            }
            done.wait()
            exit(0)
        }
        // `--show-state NAME`: one state in an ordinary window, for checking
        // what VoiceOver reads with an accessibility client (a menu bar
        // window closes as soon as anything else is clicked).
        if let flag = arguments.firstIndex(of: "--show-state"), arguments.indices.contains(flag + 1) {
            MainActor.assumeIsolated { show(state: arguments[flag + 1]) }
        }
        guard let flag = arguments.firstIndex(of: "--snapshot"),
              arguments.indices.contains(flag + 1) else { return }
        let directory = URL(fileURLWithPath: arguments[flag + 1])
        MainActor.assumeIsolated { render(into: directory) }
        exit(0)
    }

    private static let states: [(String, MenuState)] = [
        ("1-needs-setup", .needsSetup),
        ("2-off", .available),
        ("2b-on-open", .protected(open: true, trustedNetwork: true, blockedUnknown: 0)),
        ("2c-on-away", .protected(open: false, trustedNetwork: false, blockedUnknown: 3)),
        ("2d-on-strict", .protected(open: false, trustedNetwork: true, blockedUnknown: 2)),
        ("2e-on-watching", .protected(open: true, trustedNetwork: true, blockedUnknown: 0)),
        ("2f-on-stopped", .protected(open: false, trustedNetwork: false, blockedUnknown: 5)),
        ("3-pausing", .pausing),
        ("4-paused-timed", .quickPause(endsAt: Date().addingTimeInterval(25 * 60))),
        ("5-paused-indefinite", .quickPause(endsAt: nil)),
        ("6-scheduled", .scheduledOrLocked),
        ("7-not-responding", .notResponding(
            "The background service has not confirmed the pause after 10 seconds.")),
        ("8-problem", .problem("block_all — NOT ENFORCING: pf is disabled")),
    ]

    @MainActor
    private static func render(into directory: URL) {
        _ = NSApplication.shared
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        for (name, state) in states {
            let watching = name == "2e-on-watching"
            let model = MenuBarModel(
                showing: state, strict: name == "2d-on-strict",
                watchUntil: watching ? Date().addingTimeInterval(5 * 86400) : nil,
                stopped: watching || name == "2f-on-stopped" ? sampleStopped(wouldHave: watching) : []
            )
            let view = TidegateMenu()
                .environmentObject(model)
                .environmentObject(model.reports)
                .background(Color(nsColor: .windowBackgroundColor))
            save(view, as: name, in: directory)
        }
        // An ordinary-looking day, summarised by the real on-device model
        // when this Mac has it, so the picture shows what a person sees.
        let report = AuditReport.sample(suspicious: "agent")
        let reports = DailyReports(client: ControlClient())
        reports.preview(DeliveredReport(
            report: report,
            simpleSummary: narrated(report, technical: false),
            technicalSummary: narrated(report, technical: true)
        ))
        save(ReportView().environmentObject(reports).frame(width: 720, height: 820)
                .background(Color(nsColor: .windowBackgroundColor)),
             as: "9-daily-report", in: directory)
        save(CheckView(checks: sampleChecks(), checkedAt: Date()).frame(width: 460)
                .background(Color(nsColor: .windowBackgroundColor)),
             as: "10-check", in: directory)
    }

    /// The model's own words, waited for: snapshots are drawn synchronously.
    private static func narrated(_ report: AuditReport, technical: Bool) -> Narration {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result = Narration.unavailable("not run")
        Task.detached {
            result = await ReportNarrator.narrate(report, technical: technical)
            done.signal()
        }
        done.wait()
        return result
    }

    /// A gate the service cannot confirm, in its watch week, with remote
    /// access on and no login item: every kind of result at once.
    private static func sampleChecks() -> [DiagnosticCheck] {
        let now = Date()
        var settings = GateSettings(enabled: true)
        settings.remoteAccess = true
        settings.watchStarted = now
        settings.watchUntil = now.addingTimeInterval(6 * 86400)
        let status = ServiceStatus(
            phase: .gate, effectiveMode: .blockAll, quickPauseActive: false, quickPauseEndsAt: nil,
            requestID: nil, verified: false, detail: "its rules were found missing and put back",
            updatedAt: now.addingTimeInterval(-4), gate: .init(open: true, trustedNetwork: true))
        return Diagnostics.checks(.init(installed: true, status: status, settings: settings,
                                        loginItem: .off, now: now))
    }

    @MainActor
    private static func show(state name: String) -> Never {
        guard let state = states.first(where: { $0.0 == name })?.1 else {
            print("unknown state; one of: \(states.map(\.0).joined(separator: ", "))")
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let model = MenuBarModel(showing: state, stopped: name == "2f-on-stopped" ? sampleStopped(wouldHave: false) : [])
        let host = NSHostingView(rootView: TidegateMenu().environmentObject(model).environmentObject(model.reports))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Tidegate menu: \(name)"
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate()
        app.run()
        exit(0)
    }

    /// One signed helper and one unsigned agent: the two kinds of row.
    private static func sampleStopped(wouldHave: Bool) -> [StoppedProgram] {
        let now = Date()
        return [
            StoppedProgram(family: "team:EXAMPLE123", name: "Backup Helper", identifier: "com.example.backup.helper",
                           allowable: true, wouldHave: wouldHave, count: 14, last: now, lastServer: "203.0.113.5:443"),
            StoppedProgram(family: "unvouched:updater", name: "updater", identifier: "updater",
                           allowable: false, wouldHave: wouldHave, count: 3,
                           last: now.addingTimeInterval(-3600), lastServer: "198.51.100.7:8080"),
        ]
    }

    @MainActor
    private static func save(_ view: some View, as name: String, in directory: URL) {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let url = directory.appendingPathComponent("\(name).png")
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
        print(url.path)
    }
}
#endif
