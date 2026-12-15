// MenuSnapshots — debug builds only: render every menu state to a PNG.
//
//   swift run TidegateMenuBar --snapshot /some/dir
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
            let model = MenuBarModel(showing: state, strict: name == "2d-on-strict")
            let view = TidegateMenu()
                .environmentObject(model)
                .environmentObject(model.reports)
                .background(Color(nsColor: .windowBackgroundColor))
            save(view, as: name, in: directory)
        }
        let reports = DailyReports(client: ControlClient())
        reports.preview(DeliveredReport(
            report: AuditReport.sample(),
            simpleSummary: .written("(the AI's paragraph appears here)"),
            technicalSummary: .unavailable("Apple Intelligence is turned off in System Settings")
        ))
        save(ReportView().environmentObject(reports).frame(width: 720, height: 600)
                .background(Color(nsColor: .windowBackgroundColor)),
             as: "9-daily-report", in: directory)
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
