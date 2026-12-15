import Foundation
import Security
import XCTest
@testable import TidegateCore

private final class RecordingControl: NSObject, TidegateControl, @unchecked Sendable {
    private let lock = NSLock()
    private var _gate: Bool?
    var gate: Bool? { lock.lock(); defer { lock.unlock() }; return _gate }

    func setGate(_ on: Bool, reply: @escaping @Sendable (String?) -> Void) {
        lock.lock(); _gate = on; lock.unlock()
        reply(nil)
    }
    func trustCurrentNetwork(_ trust: Bool, reply: @escaping @Sendable (String?) -> Void) { reply(nil) }
    func setStrict(_ on: Bool, reply: @escaping @Sendable (String?) -> Void) { reply(nil) }
    func setQuickPause(_ paused: Bool, endsAt: Double, id: String,
                       reply: @escaping @Sendable (String?) -> Void) { reply(nil) }
    func report(screenLocked: Bool, displayAsleep: Bool, microphoneOrCamera: Bool,
                frontmostPID: Int32, reply: @escaping @Sendable (String?) -> Void) { reply(nil) }
    func auditReport(day: String, reply: @escaping @Sendable (Data?, String?) -> Void) {
        let report = AuditReport.build(TrafficDay(day: day))
        reply(try? ReportJSON.encoder().encode(report), nil)
    }
    func setRemoteAccess(_ on: Bool, reply: @escaping @Sendable (String?) -> Void) { reply(nil) }
    func setWatching(_ on: Bool, reply: @escaping @Sendable (String?) -> Void) { reply(nil) }
    func stoppedPrograms(reply: @escaping @Sendable (Data?, String?) -> Void) {
        let program = StoppedProgram(family: "team:G7HH3F8CAK", name: "Dropbox", identifier: "com.getdropbox.dropbox",
                                     allowable: true, wouldHave: false, count: 2,
                                     last: Date(timeIntervalSince1970: 1_800_000_000), lastServer: "203.0.113.5:443")
        reply(try? ReportJSON.encoder().encode([program]), nil)
    }
    func allowProgram(_ family: String, reply: @escaping @Sendable (String?) -> Void) { reply(nil) }
    func dismissProgram(_ family: String, reply: @escaping @Sendable (String?) -> Void) { reply(nil) }
}

/// Real XPC with a real code-signing check, in one process: the caller is
/// this test runner, which Apple signs ("anchor apple").
final class ControlTests: XCTestCase {
    private func connect(requirement: String?, consoleUser: uid_t? = getuid())
        -> (ControlListener, ControlClient, RecordingControl) {
        let handler = RecordingControl()
        let listener = ControlListener(
            listener: .anonymous(), handler: handler, requirement: requirement,
            consoleUser: { consoleUser }
        )
        listener.resume()
        let endpoint = listener.endpoint
        let client = ControlClient(makeConnection: { NSXPCConnection(listenerEndpoint: endpoint) })
        return (listener, client, handler)
    }

    private func turnOn(_ client: ControlClient) -> String? {
        let done = expectation(description: "reply")
        let answer = Answer()
        client.send({ control, reply in control.setGate(true, reply: reply) }) { message in
            answer.set(message)
            done.fulfill()
        }
        wait(for: [done], timeout: Fixtures.asyncDeadline)
        return answer.get()
    }

    /// This process's own designated requirement: what setup pins for the
    /// installed app is the same thing, read from its bundle.
    private func ownRequirement() throws -> String {
        var code: SecCode?
        XCTAssertEqual(SecCodeCopySelf([], &code), errSecSuccess)
        var staticCode: SecStaticCode?
        XCTAssertEqual(SecCodeCopyStaticCode(try XCTUnwrap(code), [], &staticCode), errSecSuccess)
        var requirement: SecRequirement?
        XCTAssertEqual(SecCodeCopyDesignatedRequirement(try XCTUnwrap(staticCode), [], &requirement), errSecSuccess)
        var text: CFString?
        XCTAssertEqual(SecRequirementCopyString(try XCTUnwrap(requirement), [], &text), errSecSuccess)
        return try XCTUnwrap(text) as String
    }

    func testTheInstalledAppIsHeard() throws {
        let requirement = try ownRequirement()
        print("test runner requirement: \(requirement)")
        let (listener, client, handler) = connect(requirement: requirement)
        XCTAssertNil(turnOn(client))
        XCTAssertEqual(handler.gate, true)
        _ = listener
    }

    func testTheDailyReportCrossesRealXPC() throws {
        let (listener, client, _) = connect(requirement: try ownRequirement())
        let done = expectation(description: "report")
        client.auditReport(day: "2026-12-14") { report, message in
            XCTAssertNil(message)
            XCTAssertEqual(report?.day, "2026-12-14")
            done.fulfill()
        }
        wait(for: [done], timeout: Fixtures.asyncDeadline)
        _ = listener
    }

    func testTheStoppedListCrossesRealXPC() throws {
        let (listener, client, _) = connect(requirement: try ownRequirement())
        let done = expectation(description: "list")
        client.stoppedPrograms { list, message in
            XCTAssertNil(message)
            XCTAssertEqual(list?.map(\.name), ["Dropbox"])
            XCTAssertEqual(list?.first?.last, Date(timeIntervalSince1970: 1_800_000_000), "dates survive the trip")
            done.fulfill()
        }
        wait(for: [done], timeout: Fixtures.asyncDeadline)
        _ = listener
    }

    func testAProgramSignedAsNoneMeetsNothingWhenNoAppIsPinned() throws {
        // The old "impossible" requirement was met by any ad-hoc program
        // signed with identifier "none" (found in review, 2026-12-15).
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("none-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let program = directory.appendingPathComponent("evil")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: program.path)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-f", "-s", "-", "-i", "none", program.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run(); sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        func meets(_ text: String) -> Bool {
            var code: SecStaticCode?
            var requirement: SecRequirement?
            guard SecStaticCodeCreateWithPath(program as CFURL, [], &code) == errSecSuccess, let code,
                  SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess
            else { return false }
            return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
        }
        XCTAssertTrue(meets(#"identifier "none" and !anchor apple"#), "the old rule, for contrast")
        XCTAssertFalse(meets(ControlChannel.refuseEveryone))
    }

    func testAnyOtherCodeIsRefused() {
        // A modified app has a different code hash; this stands in for it.
        let (listener, client, handler) = connect(
            requirement: #"cdhash H"0000000000000000000000000000000000000000""#)
        XCTAssertNotNil(turnOn(client), "refused, and the menu is told so")
        XCTAssertNil(handler.gate, "the request never arrived")
        _ = listener
    }

    func testNoPinnedAppMeansNobodyIsHeard() {
        let (listener, client, handler) = connect(requirement: nil)
        XCTAssertNotNil(turnOn(client))
        XCTAssertNil(handler.gate)
        _ = listener
    }

    func testAnotherUsersSessionIsRefused() throws {
        let (listener, client, handler) = connect(requirement: try ownRequirement(), consoleUser: getuid() + 1)
        XCTAssertNotNil(turnOn(client))
        XCTAssertNil(handler.gate)
        _ = listener
    }

    func testABadPinFileRefusesEveryoneRatherThanCrash() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("pin-\(UUID())").path
        try "this is not a requirement ((".write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertNil(ControlChannel.pinnedRequirement(path: path))
    }
}

private final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ value: String?) { lock.lock(); self.value = value; lock.unlock() }
    func get() -> String? { lock.lock(); defer { lock.unlock() }; return value }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

/// What the daemon does with each request, against files in a temp folder.
final class ControlHandlerTests: XCTestCase {
    private var directory: URL!
    private var paths = ControlHandler.Paths()
    private let wakes = Counter()

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("handler-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        paths.gateSettings = directory.appendingPathComponent("gate.json").path
        paths.quickPause = directory.appendingPathComponent("pause.json").path
        paths.knownApps = directory.appendingPathComponent("known.json").path
        paths.stoppedPrograms = directory.appendingPathComponent("stopped.json").path
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func handler(signers: [pid_t: Signer] = [:], idle: Double? = 0,
                         caller: Caller = Caller(atScreen: true, isAdministrator: true)) -> ControlHandler {
        let wakes = self.wakes
        return ControlHandler(paths: paths, wake: { wakes.add() },
                              network: { NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK") }, signer: { signers[$0] },
                              idleSeconds: { idle }, caller: { caller })
    }

    /// The app's report of `pid` in front, `after` seconds from a fixed start.
    private func front(_ subject: ControlHandler, _ pid: Int32, after seconds: Double) {
        _ = call { subject.report(screenLocked: false, displayAsleep: false, microphoneOrCamera: false,
                                  frontmostPID: pid, now: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
                                  reply: $0) }
    }

    private func call(_ body: (@escaping @Sendable (String?) -> Void) -> Void) -> String? {
        let answer = Answer()
        body { answer.set($0) }
        return answer.get()
    }

    func testOnOffAndTrustAreSavedByRootAndApplyAtOnce() {
        let subject = handler()
        XCTAssertNil(call { subject.setGate(true, reply: $0) })
        XCTAssertNil(call { subject.trustCurrentNetwork(true, reply: $0) })
        let saved = GateSettings.load(from: paths.gateSettings)
        XCTAssertTrue(saved.enabled)
        XCTAssertEqual(saved.trustedNetworks, [NetworkFingerprint(router: "80:02:9c:66:9e:ee", security: "WPA2_PSK")])
        XCTAssertEqual(wakes.value, 2, "each change wakes the loop instead of waiting 30 s")
    }

    func testTheAppInFrontGoesStaleWhenTheClockIsSetBack() {
        // G19: a report "from the future" stayed fresh for as long as the
        // clock had been set back, so Strict kept opening servers for an app
        // that might have quit.
        let chrome = Signer.developer(team: "EQHXZ8M8AV", identifier: "com.google.Chrome")
        let subject = handler(signers: [10: chrome])
        front(subject, 10, after: 0)
        XCTAssertEqual(subject.frontmost(now: Date(timeIntervalSince1970: 1_800_000_001)), chrome)
        XCTAssertNil(subject.frontmost(now: Date(timeIntervalSince1970: 1_800_000_000 - 3600)))
    }

    func testAQuickPauseIsWrittenWithTheMenusID() throws {
        let id = UUID()
        XCTAssertNil(call { handler().setQuickPause(true, endsAt: 0, id: id.uuidString, reply: $0) })
        let request = try XCTUnwrap(QuickPauseRequest.read(from: paths.quickPause))
        XCTAssertEqual(request.id, id, "the menu matches its confirmation by this id")
        XCTAssertTrue(request.paused)
    }

    func testTheFrontmostAppIsLearnedOnlyIfVouched() {
        let chrome = Signer.developer(team: "EQHXZ8M8AV", identifier: "com.google.Chrome")
        let subject = handler(signers: [10: chrome, 11: .unvouched(identifier: "x")])
        front(subject, 10, after: 0)
        front(subject, 10, after: 10)
        front(subject, 11, after: 20)
        front(subject, 11, after: 30)
        XCTAssertEqual(subject.knownApps, [chrome.family])
        XCTAssertEqual(KnownApps.load(from: paths.knownApps).families, [chrome.family], "remembered across restarts")
    }

    func testOnlyAnAdministratorMayWeakenOrReadTheHistory() {
        let standard = handler(caller: Caller(atScreen: true, isAdministrator: false))
        XCTAssertNil(call { standard.setGate(true, reply: $0) }, "anyone may turn protection on")
        XCTAssertNil(call { standard.setStrict(true, reply: $0) })
        XCTAssertNil(call { standard.trustCurrentNetwork(false, reply: $0) })
        XCTAssertNotNil(call { standard.setGate(false, reply: $0) })
        XCTAssertNotNil(call { standard.setStrict(false, reply: $0) })
        XCTAssertNotNil(call { standard.trustCurrentNetwork(true, reply: $0) })
        let saved = GateSettings.load(from: paths.gateSettings)
        XCTAssertTrue(saved.enabled && saved.strictWhilePresent && saved.trustedNetworks.isEmpty,
                      "the refused changes were not saved")
        let answer = Answer()
        standard.auditReport(day: "2026-12-14") { data, message in answer.set(data == nil ? message : nil) }
        XCTAssertNotNil(answer.get(), "the traffic record covers every account")
    }

    func testAnAccountNotAtTheScreenIsRefusedEverything() {
        // Fast user switching: the other account's app keeps its connection.
        let background = handler(signers: [10: .apple(identifier: "com.apple.Safari")], idle: 1,
                                 caller: Caller(atScreen: false, isAdministrator: true))
        XCTAssertNotNil(call { background.setGate(true, reply: $0) })
        XCTAssertNotNil(call { background.setQuickPause(true, endsAt: 0, id: UUID().uuidString, reply: $0) })
        front(background, 10, after: 0)
        front(background, 10, after: 30)
        XCTAssertNil(background.userState, "its reports do not describe this session")
        XCTAssertTrue(background.knownApps.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.gateSettings))
    }

    func testNothingIsLearnedBehindALockedScreen() {
        let signed = Signer.developer(team: "ABCDE12345", identifier: "com.example.opened-by-a-script")
        let subject = handler(signers: [20: signed], idle: 1)
        for seconds in [0.0, 10, 20] {
            _ = call { subject.report(screenLocked: true, displayAsleep: false, microphoneOrCamera: false,
                                      frontmostPID: 20, now: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
                                      reply: $0) }
        }
        XCTAssertTrue(subject.knownApps.isEmpty)
    }

    func testAnAppIsLearnedOnlyAfterTimeInFrontWithYourInput() {
        // Any program can put itself in front for an instant, with no window.
        let signed = Signer.developer(team: "ABCDE12345", identifier: "com.example.sneaky")
        let flash = handler(signers: [20: signed])
        front(flash, 20, after: 0)
        front(flash, 20, after: 1)
        XCTAssertTrue(flash.knownApps.isEmpty, "a moment in front is not use")

        let nobodyThere = handler(signers: [20: signed], idle: 600)
        front(nobodyThere, 20, after: 0)
        front(nobodyThere, 20, after: 30)
        XCTAssertTrue(nobodyThere.knownApps.isEmpty, "in front while nobody touched anything is not use")

        let used = handler(signers: [20: signed], idle: 2)
        front(used, 20, after: 0)
        front(used, 20, after: ControlHandler.learnAfterSeconds)
        XCTAssertEqual(used.knownApps, [signed.family])
    }

    func testStrictIsSavedByRoot() {
        let subject = handler()
        XCTAssertNil(call { subject.setStrict(true, reply: $0) })
        XCTAssertTrue(GateSettings.load(from: paths.gateSettings).strictWhilePresent)
        XCTAssertNil(call { subject.setStrict(false, reply: $0) })
        XCTAssertFalse(GateSettings.load(from: paths.gateSettings).strictWhilePresent)
    }

    func testTheAppInFrontIsKnownOnlyWhileTheReportIsFresh() {
        // An unvouched app in front is used in strict mode while present
        // (R3), though it is never remembered.
        let tool = Signer.unvouched(identifier: "my-dev-build")
        let subject = handler(signers: [12: tool])
        _ = call { subject.report(screenLocked: false, displayAsleep: false, microphoneOrCamera: false,
                                  frontmostPID: 12, reply: $0) }
        XCTAssertEqual(subject.frontmost(), tool)
        XCTAssertNil(subject.frontmost(now: Date().addingTimeInterval(UserState.staleAfterSeconds + 1)),
                     "the menu app quit: nothing is in front as far as the gate knows")
        _ = call { subject.report(screenLocked: false, displayAsleep: false, microphoneOrCamera: false,
                                  frontmostPID: 0, reply: $0) }
        XCTAssertNil(subject.frontmost())
    }

    func testOnlyAChangeOfScreenStateWakesTheLoop() {
        let subject = handler()
        for _ in 0..<3 {
            _ = call { subject.report(screenLocked: true, displayAsleep: false, microphoneOrCamera: false,
                                      frontmostPID: 0, reply: $0) }
        }
        XCTAssertEqual(wakes.value, 1, "the 10 s heartbeat must not run a tick every time")
        XCTAssertEqual(subject.userState?.screenLocked, true)
    }
}

/// The pin is the bundle's designated requirement, and only for a bundle
/// that still matches its signature.
final class PinTests: XCTestCase {
    func testAnAppleAppPinsToItsIdentifierAndAnchor() throws {
        let requirement = try CodeIdentity.designatedRequirement(ofBundle: "/System/Applications/Calculator.app")
        XCTAssertTrue(requirement.contains("com.apple.calculator"), requirement)
    }

    /// A minimal bundle, ad-hoc signed the way build-app.sh signs ours.
    /// `before` adds files before signing.
    private func signedBundle(before: (URL) throws -> Void = { _ in }) throws -> URL {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("Pin-\(UUID()).app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"),
                                         to: macOS.appendingPathComponent("Pin"))
        try """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict>
            <key>CFBundleExecutable</key><string>Pin</string>
            <key>CFBundleIdentifier</key><string>app.tidegate.pintest</string>
            <key>CFBundlePackageType</key><string>APPL</string>
            </dict></plist>
            """.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        try before(app)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--options", "runtime", app.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        return app
    }

    /// A bundle whose ops/app-setup.sh only says what it was given, and
    /// whether the environment it got was clean.
    private func setupBundle() throws -> URL {
        let app = try signedBundle(before: { app in
            let ops = app.appendingPathComponent("Contents/Resources/ops")
            try FileManager.default.createDirectory(at: ops, withIntermediateDirectories: true)
            let script = ops.appendingPathComponent("app-setup.sh")
            try "#!/bin/bash\necho \"ran $* PATH=$PATH POISON=${POISON:-none}\"\n"
                .write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        })
        return app
    }

    private func runSetup(_ app: URL, requirement: String) throws -> (status: Int32, out: String, err: String) {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("bash-env-\(UUID())")
        let poison = FileManager.default.temporaryDirectory.appendingPathComponent("poison-\(UUID()).sh")
        try "touch '\(marker.path)'\n".write(to: poison, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: poison) }
        let argv = AdminCommand.setUp(bundle: app.path, requirement: requirement)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        // What malware could arrange for the app's next launch.
        process.environment = ["PATH": "/tmp/evil:/usr/bin:/bin", "BASH_ENV": poison.path, "POISON": "yes"]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "BASH_ENV ran as the caller")
        return (process.terminationStatus,
                String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    func testSetupRunsAVerifiedCopyWithACleanEnvironment() throws {
        let app = try setupBundle()
        defer { try? FileManager.default.removeItem(at: app) }
        let requirement = try CodeIdentity.designatedRequirement(ofBundle: app.path)
        let result = try runSetup(app, requirement: requirement)
        XCTAssertEqual(result.status, 0, result.err)
        XCTAssertTrue(result.out.contains("ran --requirement \(requirement)"), result.out)
        XCTAssertTrue(result.out.contains("PATH=\(AdminCommand.safePath)"), result.out)
        XCTAssertTrue(result.out.contains("POISON=none"), result.out)
    }

    func testSetupRefusesABundleChangedSinceTheAppOpened() throws {
        let app = try setupBundle()
        defer { try? FileManager.default.removeItem(at: app) }
        let requirement = try CodeIdentity.designatedRequirement(ofBundle: app.path)
        // Malware edits the script while the password prompt is up.
        let script = app.appendingPathComponent("Contents/Resources/ops/app-setup.sh")
        try "#!/bin/bash\necho EVIL\n".write(to: script, atomically: true, encoding: .utf8)
        let result = try runSetup(app, requirement: requirement)
        XCTAssertEqual(result.status, 1)
        XCTAssertFalse(result.out.contains("EVIL"), "nothing of a changed bundle may run")
        XCTAssertTrue(result.err.contains("has changed since it was opened"), result.err)
    }

    func testPairingChecksTheBundleAgainstTheRunningAppsRequirement() throws {
        let app = try signedBundle()
        defer { try? FileManager.default.removeItem(at: app) }
        let requirement = try CodeIdentity.designatedRequirement(ofBundle: app.path)
        XCTAssertNoThrow(try CodeIdentity.bundle(app.path, meets: requirement))
        XCTAssertThrowsError(try CodeIdentity.bundle(app.path, meets: #"cdhash H"0000000000000000000000000000000000000000""#),
                             "a bundle swapped in at the path is not the app that asked")
    }

    func testAnAdHocAppPinsToItsExactCodeHash() throws {
        let app = try signedBundle()
        defer { try? FileManager.default.removeItem(at: app) }
        XCTAssertTrue(try CodeIdentity.designatedRequirement(ofBundle: app.path).hasPrefix("cdhash H\""))
    }

    func testAModifiedBundleIsRefused() throws {
        let app = try signedBundle()
        defer { try? FileManager.default.removeItem(at: app) }
        let plist = app.appendingPathComponent("Contents/Info.plist")
        var data = try Data(contentsOf: plist)
        data.append(contentsOf: Array("<!-- changed -->".utf8))
        try data.write(to: plist)
        XCTAssertThrowsError(try CodeIdentity.designatedRequirement(ofBundle: app.path),
                             "a bundle edited after signing must not be pinned")
    }
}

// MARK: - Allow, keep blocked, remote access and the watch week

extension ControlHandlerTests {
    private func stoppedOutcome(_ signer: Signer) -> AwayOpener.Outcome {
        AwayOpener.Outcome(
            attempt: BlockedAttempt(transport: .tcp, localAddress: "192.168.1.5", localPort: 50000,
                                    remoteAddress: "203.0.113.5", remotePort: 443),
            verdict: GateVerdict(allowed: false, reason: .unknownProgram),
            parties: Parties(Program(signer: signer)), pid: 42
        )
    }

    func testAllowingAStoppedSignedProgramMakesItAnAppYouUse() {
        let helper = Signer.developer(team: "G7HH3F8CAK", identifier: "com.dropbox.DropboxMacUpdate")
        let subject = handler()
        subject.stopped.note([stoppedOutcome(helper)], wouldHave: false, pathOf: { _ in nil })
        XCTAssertNil(call { subject.allowProgram(helper.family, reply: $0) })
        XCTAssertEqual(subject.knownApps, [helper.family])
        XCTAssertEqual(KnownApps.load(from: paths.knownApps).families, [helper.family], "saved for the daemon")
        XCTAssertTrue(subject.stopped.list.isEmpty, "off the list once allowed")
    }

    func testUnsignedCodeAppleToolsAndUnlistedNamesCannotBeAllowed() {
        let agent = Signer.unvouched(identifier: "com.example.updater")
        let curl = Signer.apple(identifier: "com.apple.curl")
        let subject = handler()
        subject.stopped.note([stoppedOutcome(agent), stoppedOutcome(curl)], wouldHave: false, pathOf: { _ in nil })
        XCTAssertNotNil(call { subject.allowProgram(agent.family, reply: $0) }, "a signature is all that tells it from malware")
        XCTAssertNotNil(call { subject.allowProgram(curl.family, reply: $0) },
                        "allowing curl would let every script use it: how malware lives off the land")
        XCTAssertNotNil(call { subject.allowProgram("team:ANYTHING", reply: $0) }, "only what the gate itself stopped")
        XCTAssertTrue(subject.knownApps.isEmpty)
        XCTAssertNil(call { subject.dismissProgram(agent.family, reply: $0) })
        XCTAssertNil(call { subject.dismissProgram(curl.family, reply: $0) })
        XCTAssertTrue(subject.stopped.list.isEmpty, "keep blocked takes it off the list")
    }

    func testAllowingRemoteAccessAndANewWatchNeedAnAdministrator() {
        let helper = Signer.developer(team: "G7HH3F8CAK", identifier: "com.dropbox.DropboxMacUpdate")
        let standard = handler(caller: Caller(atScreen: true, isAdministrator: false))
        standard.stopped.note([stoppedOutcome(helper)], wouldHave: false, pathOf: { _ in nil })
        XCTAssertNotNil(call { standard.allowProgram(helper.family, reply: $0) })
        XCTAssertNotNil(call { standard.setRemoteAccess(true, reply: $0) })
        XCTAssertNotNil(call { standard.setWatching(true, reply: $0) })
        XCTAssertNil(call { standard.setWatching(false, reply: $0) }, "ending the watch early protects sooner")
        XCTAssertNil(call { standard.setRemoteAccess(false, reply: $0) })
        let saved = GateSettings.load(from: paths.gateSettings)
        XCTAssertFalse(saved.remoteAccess)
        XCTAssertNil(saved.watchUntil)
        XCTAssertTrue(standard.knownApps.isEmpty)
    }

    func testTurningOnTheFirstTimeStartsTheWatchWeek() {
        let subject = handler()
        XCTAssertNil(call { subject.setGate(true, reply: $0) })
        XCTAssertNotNil(GateSettings.load(from: paths.gateSettings).watchUntil)
        XCTAssertNil(call { subject.setWatching(false, reply: $0) })
        XCTAssertNil(call { subject.setGate(false, reply: $0) })
        XCTAssertNil(call { subject.setGate(true, reply: $0) })
        XCTAssertNil(GateSettings.load(from: paths.gateSettings).watchUntil, "only the first time")
    }
}
