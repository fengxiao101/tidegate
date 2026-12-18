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

    /// "2026-12-17" for today (offset 0), yesterday (-1) and so on.
    static func day(offset: Int, from now: Date = Date()) -> String {
        let date = Calendar.current.date(byAdding: .day, value: offset, to: now) ?? now
        return TrafficRecorder.dayName(date)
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

/// The report as a page: what it comes to, a few numbers, then cards in
/// the order a person should read them. Every sentence is AuditReport's,
/// so this window and the copied text cannot say different things.
struct ReportView: View {
    @EnvironmentObject private var reports: DailyReports
    @State private var technical = false

    var body: some View {
        Group {
            if let delivered = reports.latest {
                VStack(spacing: 0) {
                    ScrollView {
                        page(delivered)
                            .padding(24)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                    bottomBar(delivered)
                }
            } else {
                Text("No report loaded.").padding()
            }
        }
        .frame(minWidth: 560, minHeight: 420)
    }

    private func page(_ delivered: DeliveredReport) -> some View {
        let report = delivered.report
        return VStack(alignment: .leading, spacing: 18) {
            header(report)
            if technical {
                summary(delivered.technicalSummary)
                Text(report.technicalText())
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            } else if report.recordedNothing {
                Card(tint: .gray, symbol: "power", title: "Nothing to report") {
                    Text("Tidegate was off this day.")
                }
            } else {
                numbers(report)
                toCheck(report)
                Card(tint: .green, symbol: "shield.lefthalf.filled", title: "Blocked for you") {
                    Text(report.blockedSentence)
                }
                if !report.goodToKnow.isEmpty {
                    Card(tint: .blue, symbol: "info.circle", title: "Good to know") {
                        ForEach(report.goodToKnow.prefix(3), id: \.self) { Text($0) }
                    }
                }
                // Last: it retells the cards above, which are what count.
                summary(delivered.simpleSummary)
            }
        }
    }

    private func header(_ report: AuditReport) -> some View {
        let allClear = report.toCheck.isEmpty || report.recordedNothing
        return HStack(alignment: .center, spacing: 14) {
            Image(systemName: allClear ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background((allClear ? Color.green : .orange).gradient, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(AuditReport.longDate(report.day)).font(.callout).foregroundStyle(.secondary)
                Text(report.headline).font(.title2.weight(.semibold))
            }
            Spacer()
            Picker("Day", selection: dayChoice(report)) {
                Text("Yesterday").tag(-1)
                Text("Today").tag(0)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 170)
            .disabled(reports.loading)
        }
    }

    /// Today (0) or yesterday (-1). An older day, opened from a
    /// notification, matches neither, so neither is selected.
    private func dayChoice(_ report: AuditReport) -> Binding<Int> {
        Binding(
            get: {
                let shown = [0, -1].first { report.day == DailyReports.day(offset: $0) }
                return shown ?? 1
            },
            set: { reports.show(day: DailyReports.day(offset: $0)) })
    }

    private func numbers(_ report: AuditReport) -> some View {
        HStack(spacing: 10) {
            Tile(value: AuditReport.duration(report.secondsOn), label: "Tidegate was on")
            Tile(value: "\(report.percentClosed)%", label: "of that, closed to programs you weren't using")
            Tile(value: "\(report.refusedOut)", label: report.refusedOut == 1 ? "connection stopped"
                                                                             : "connections stopped")
        }
    }

    @ViewBuilder
    private func toCheck(_ report: AuditReport) -> some View {
        let items = report.toCheck
        if items.isEmpty {
            Card(tint: .green, symbol: "checkmark.circle", title: "Nothing needs your attention") {
                Text("No program did anything unusual.")
            }
        } else {
            Card(tint: .orange, symbol: "exclamationmark.triangle", title: "Please check") {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 3) {
                        if let subject = item.subject {
                            Text(subject).fontWeight(.semibold)
                        }
                        ForEach(item.facts, id: \.self) { Text($0).foregroundStyle(.secondary) }
                    }
                }
                Text(AuditReport.checkAdvice).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    /// The AI's paragraph, marked as the AI's. Without one, a single line.
    @ViewBuilder
    private func summary(_ narration: Narration) -> some View {
        switch narration {
        case .written(let paragraph):
            Card(tint: .purple, symbol: "sparkles", title: "Summary by Apple Intelligence, on this Mac") {
                Text(paragraph)
                Text("Written by AI, which can make mistakes. The rest of this report is what counts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .unavailable(let reason):
            Label("No AI summary today: \(reason).", systemImage: "sparkles")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func bottomBar(_ delivered: DeliveredReport) -> some View {
        HStack {
            Toggle("Technical version", isOn: $technical)
                .toggleStyle(.switch)
                .controlSize(.small)
            Spacer()
            if reports.loading { ProgressView().controlSize(.small) }
            Button("Copy") { copy(delivered) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func copy(_ delivered: DeliveredReport) {
        let narration = technical ? delivered.technicalSummary : delivered.simpleSummary
        var text = technical ? delivered.report.technicalText() : delivered.report.simpleText()
        if case .written(let paragraph) = narration { text = "AI summary: \(paragraph)\n\n" + text }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// A titled, tinted section of the report.
private struct Card<Content: View>: View {
    let tint: Color
    let symbol: String
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.headline)
                .foregroundStyle(tint)
            content
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(tint.opacity(0.2)))
    }
}

/// One number and what it counts.
private struct Tile: View {
    let value: String
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.title3.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }
}
