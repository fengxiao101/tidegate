// DailyReport — delivers the daily traffic report: fetches yesterday's from
// the root service each morning, adds an AI summary written on this Mac,
// posts a notification, and shows both versions in a window.
//
// The AI is Apple's on-device model (FoundationModels): the traffic never
// leaves the Mac, and there is no account or key. It is told the findings
// AuditReport computed, nothing else, and its paragraph is shown as its own,
// below the findings that decide the report. If it is unavailable (an
// older Mac, Apple Intelligence off), the report is complete without it.
//
// GOTCHA: notifications need the user's permission, asked once by macOS.
// Refused, the report still waits in the menu ("Daily report").

import AppKit
import SwiftUI
import TidegateCore
import UserNotifications
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The AI's paragraph, or why there is none.
enum Narration: Equatable, Sendable {
    case written(String)
    case unavailable(String)
}

enum ReportNarrator {
    static func narrate(_ report: AuditReport, technical: Bool) async -> Narration {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            return await onDevice(report, technical: technical)
        }
        #endif
        return .unavailable("needs macOS 26 or later with Apple Intelligence")
    }

    #if canImport(FoundationModels)
    @available(macOS 26, *)
    private static func onDevice(_ report: AuditReport, technical: Bool) async -> Narration {
        // permissiveContentTransformations: we ask it to restate text we give
        // it. The default guardrails can refuse a report that says "malware".
        let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
        switch model.availability {
        case .available: break
        case .unavailable(.appleIntelligenceNotEnabled):
            return .unavailable("Apple Intelligence is turned off in System Settings")
        case .unavailable(.deviceNotEligible):
            return .unavailable("this Mac cannot run Apple's on-device model")
        case .unavailable(.modelNotReady):
            return .unavailable("Apple's on-device model is still downloading")
        case .unavailable:
            return .unavailable("Apple's on-device model is not available")
        }
        let session = LanguageModelSession(
            model: model, instructions: AuditReport.narrationInstructions(technical: technical)
        )
        do {
            // Greedy: the same report gives the same paragraph, and the model
            // strays less from the facts than when it samples.
            // GOTCHA: the macOS 27 SDK (Swift 6.4) renamed `sampling:` to
            // `samplingMode:` and deprecates the old label; older SDKs, like
            // CI's, only have `sampling:`. Warnings fail the build, so pick.
            #if compiler(>=6.4)
            let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 250)
            #else
            let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 250)
            #endif
            let response = try await session.respond(to: report.narrationFacts(technical: technical),
                                                     options: options)
            let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? .unavailable("the model gave no answer") : .written(text)
        } catch {
            return .unavailable("the model could not write one (\(error.localizedDescription))")
        }
    }
    #endif
}

/// A report as delivered: the service's findings plus the AI's paragraphs.
struct DeliveredReport: Identifiable, Equatable {
    var id: String { report.day }
    let report: AuditReport
    let simpleSummary: Narration
    let technicalSummary: Narration
}

@MainActor
final class DailyReports: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published private(set) var latest: DeliveredReport?
    @Published private(set) var loading = false
    @Published private(set) var failure: String?

    /// The last day delivered, so a restart does not deliver it twice.
    private static let lastDeliveredKey = "lastDailyReport"
    private let client: ControlClient
    private var window: NSWindow?

    init(client: ControlClient) {
        self.client = client
        super.init()
    }

    /// At launch, so clicking yesterday's notification after a restart
    /// still opens the report. Only inside the app bundle: the notification
    /// center throws for a bare executable (the debug snapshots).
    func listenForClicks() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    /// Called every minute by the menu's timer. Quiet on failure: the
    /// service may be restarting, and it is tried again next minute.
    func deliverIfDue(now: Date = Date()) {
        let last = UserDefaults.standard.string(forKey: Self.lastDeliveredKey)
        guard !loading, let day = ReportSchedule.dueDay(now: now, lastDelivered: last) else { return }
        load(day, showingFailure: false) { [weak self] delivered in
            guard let self, let delivered else { return }
            UserDefaults.standard.set(day, forKey: Self.lastDeliveredKey)
            // A day Tidegate was off has nothing to say; no notification.
            if delivered.report.secondsOn > 0 { self.notify(delivered) }
        }
    }

    /// Fetch, narrate and show one day now (the menu's buttons).
    func show(day: String) {
        load(day, showingFailure: true) { [weak self] delivered in
            if delivered != nil { self?.openWindow() }
        }
    }

    private func load(_ day: String, showingFailure: Bool,
                      then: @escaping @MainActor (DeliveredReport?) -> Void) {
        loading = true
        if showingFailure { failure = nil }
        client.auditReport(day: day) { report, message in
            Task { @MainActor in
                guard let report else {
                    self.loading = false
                    if showingFailure { self.failure = message }
                    return then(nil)
                }
                async let simple = ReportNarrator.narrate(report, technical: false)
                async let technical = ReportNarrator.narrate(report, technical: true)
                let delivered = DeliveredReport(report: report, simpleSummary: await simple,
                                                technicalSummary: await technical)
                self.latest = delivered
                self.loading = false
                then(delivered)
            }
        }
    }

    #if DEBUG
    /// Show a fixed report (debug snapshots).
    func preview(_ delivered: DeliveredReport) { latest = delivered }
    #endif

    // MARK: notification

    private func notify(_ delivered: DeliveredReport) {
        // The headline is AuditReport's, never the AI's: a program's name in
        // the record must not be able to write "all clear" here.
        let body = ([delivered.report.headline] + [delivered.report.firstToCheck].compactMap { $0 })
            .joined(separator: " ")
        Self.post(title: "Tidegate daily report", subtitle: delivered.report.day, body: body,
                  identifier: Self.notificationPrefix + delivered.report.day)
    }

    /// One notification, asking permission the first time. Refused: nothing
    /// happens, and the menu still shows everything a notification would.
    static func post(title: String, subtitle: String = "", body: String, identifier: String) {
        // A bare executable (swift run) has no bundle to notify from.
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        Task {
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            try? await center.add(request)
        }
    }

    nonisolated private static let notificationPrefix = "report-"

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let identifier = response.notification.request.identifier
        guard identifier.hasPrefix(Self.notificationPrefix) else { return }
        let day = String(identifier.dropFirst(Self.notificationPrefix.count))
        await MainActor.run {
            // After a relaunch nothing is loaded: fetch the day it was about.
            if self.latest?.report.day == day { self.openWindow() } else { self.show(day: day) }
        }
    }

    // MARK: window

    func openWindow() {
        guard latest != nil else { return }
        if window == nil {
            let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
                                   styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                   backing: .buffered, defer: false)
            created.title = "Tidegate Daily Report"
            created.isReleasedWhenClosed = false
            created.contentView = NSHostingView(rootView: ReportView().environmentObject(self))
            created.center()
            window = created
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

struct ReportView: View {
    @EnvironmentObject private var reports: DailyReports
    @State private var technical = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let delivered = reports.latest {
                HStack {
                    Picker("Version", selection: $technical) {
                        Text("Simple").tag(false)
                        Text("Technical").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                    Spacer()
                    Button("Copy") { copy(delivered) }
                }
                summary(technical ? delivered.technicalSummary : delivered.simpleSummary)
                ScrollView {
                    Text(text(delivered))
                        .font(technical ? .system(.caption, design: .monospaced) : .body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("No report loaded.")
            }
        }
        .padding(16)
        .frame(minWidth: 520, minHeight: 360)
    }

    private func text(_ delivered: DeliveredReport) -> String {
        technical ? delivered.report.technicalText() : delivered.report.simpleText()
    }

    @ViewBuilder
    private func summary(_ narration: Narration) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Summary by Apple Intelligence, on this Mac").font(.caption.bold()).foregroundStyle(.secondary)
            switch narration {
            case .written(let paragraph):
                Text(paragraph).textSelection(.enabled)
                Text("Written by AI, which can make mistakes. The report below is what counts.")
                    .font(.caption2).foregroundStyle(.secondary)
            case .unavailable(let reason):
                Text("No AI summary today: \(reason). The report below has everything.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private func copy(_ delivered: DeliveredReport) {
        let narration = technical ? delivered.technicalSummary : delivered.simpleSummary
        var text = self.text(delivered)
        if case .written(let paragraph) = narration { text = "AI summary: \(paragraph)\n\n" + text }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
