// The trial self-destruct is the safety net for a FIRST install: at the
// deadline, enforcement comes off by itself. Nothing ever ran it until a
// newcomer review read it and found it removed the watchdog's plist but left
// the daemon's — so after "removing everything", the next reboot blocked
// again, with no trial left to undo it.
//
// It is plain /bin/sh over file paths, so it can run here without root:
// render it with every path in a temp directory and stub the two system
// tools it calls. Whether launchd and pf then behave is a VM question
// (docs/03); whether the SCRIPT leaves anything behind is this one.
import Foundation
import XCTest

final class TrialScriptTests: XCTestCase {
    private var dir: URL!
    private var calls: URL { dir.appendingPathComponent("calls.log") }

    private static let ops = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("ops")

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gk-trial-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func path(_ name: String) -> String { dir.appendingPathComponent(name).path }

    /// Every placeholder → a temp path (or a label), and the two system tools
    /// → a stub that records its arguments. Generic on purpose: a placeholder
    /// this test has never heard of still gets a value, so a new one cannot
    /// make the test silently stop exercising the script.
    private func render() throws -> URL {
        var text = try String(
            contentsOf: Self.ops.appendingPathComponent("tidegate-trial.template.sh"),
            encoding: .utf8)
        let placeholders = Set(text.matches(of: /__[A-Z_]+__/).map { String($0.output) })
        for placeholder in placeholders {
            let name = placeholder.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            let value = name.hasSuffix("LABEL") ? "test.\(name.lowercased())" : path(name.lowercased())
            text = text.replacingOccurrences(of: placeholder, with: value)
        }
        let stub = path("stub.sh")
        try "#!/bin/sh\necho \"$(basename \"$0\") $*\" >> \(calls.path)\n"
            .write(toFile: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub)
        text = text.replacingOccurrences(of: "/bin/launchctl", with: stub)
            .replacingOccurrences(of: "/sbin/pfctl", with: stub)
        let script = dir.appendingPathComponent("trial.sh")
        try text.write(to: script, atomically: true, encoding: .utf8)
        return script
    }

    /// The installed state the trial is meant to undo.
    private func installState(deadline: TimeInterval) throws {
        for plist in ["plist", "watchdog_plist", "trial_plist"] {
            try "<plist/>".write(toFile: path(plist), atomically: true, encoding: .utf8)
        }
        try "block drop out quick all\n".write(
            toFile: path("anchor_file"), atomically: true, encoding: .utf8)
        try String(Int(deadline)).write(
            toFile: path("trial_deadline"), atomically: true, encoding: .utf8)
    }

    private func run(_ script: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path]
        try process.run()
        process.waitUntilExit()
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: path(name))
    }

    func testBeforeTheDeadlineNothingIsTouched() throws {
        // The control. Without it, "everything was removed" below could just
        // mean the script removes things unconditionally.
        try installState(deadline: Date().timeIntervalSince1970 + 3600)
        try run(try render())
        for name in ["plist", "watchdog_plist", "trial_plist", "trial_deadline"] {
            XCTAssertTrue(exists(name), "\(name) removed before the deadline")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: calls.path),
                       "launchctl or pfctl was called before the deadline")
    }

    func testAtTheDeadlineNothingThatCouldReEnableEnforcementSurvives() throws {
        try installState(deadline: Date().timeIntervalSince1970 - 60)
        try run(try render())

        // Every plist launchd would load at the next boot.
        XCTAssertFalse(exists("plist"),
                       "the DAEMON's plist survives: the next reboot blocks again, with no trial")
        XCTAssertFalse(exists("watchdog_plist"), "the watchdog's plist survives")
        XCTAssertFalse(exists("trial_plist"), "the trial's own plist survives")
        XCTAssertFalse(exists("trial_deadline"))

        // Emptied, not deleted: pf.conf still has a `load anchor` line, and a
        // missing file there breaks pf for the whole system.
        XCTAssertTrue(exists("anchor_file"), "the anchor file must be emptied, never deleted")
        let anchor = try String(contentsOfFile: path("anchor_file"), encoding: .utf8)
        XCTAssertEqual(anchor, "")

        let log = try String(contentsOfFile: calls.path, encoding: .utf8)
        XCTAssertTrue(log.contains("bootout system/test.label"))
        XCTAssertTrue(log.contains("bootout system/test.watchdog_label"))
        XCTAssertTrue(log.contains("-a tidegate -F rules"))
    }

    func testTheInstallerFillsEveryPlaceholderTheTemplateUses() throws {
        // install.sh refuses to install a trial with placeholders left, but
        // only when run as root, at install time. This finds the gap first.
        let template = try String(
            contentsOf: Self.ops.appendingPathComponent("tidegate-trial.template.sh"),
            encoding: .utf8)
        let installer = try String(
            contentsOf: Self.ops.appendingPathComponent("install.sh"), encoding: .utf8)
        let used = Set(template.matches(of: /__[A-Z_]+__/).map { String($0.output) })
        for placeholder in used {
            XCTAssertTrue(installer.contains("s|\(placeholder)|"),
                          "install.sh never substitutes \(placeholder)")
        }
    }
}
