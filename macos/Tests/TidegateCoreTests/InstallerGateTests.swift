// Re-running the installer with a looser policy during a block used to be an
// unlock with no wait and no record — the uninstaller refused the same thing,
// the installer did not. The gate is a few lines of bash, and its interesting
// branch ("a block is live") needs root to reach for real. So the script is
// run here against a stub tidegatectl that reports a live block: what is
// under test is install.sh's decision, not pf.
import Foundation
import TidegateCore
import XCTest

final class InstallerGateTests: XCTestCase {
    private var dir: URL!
    private static let ops = Fixtures.ops
    private static let installer = ops.appendingPathComponent("install.sh")
    private static let uninstaller = ops.appendingPathComponent("uninstall.sh")

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gk-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func path(_ name: String) -> String { dir.appendingPathComponent(name).path }

    /// A tidegatectl that answers only what the scripts ask before the gate.
    /// Its `paths` prints every key the real one does, pointed into `dir`.
    private func stub(blocking: String, newPolicyMode: String = "allow",
                      stricter: Bool = false) throws -> String {
        let paths = InstallPaths.shellTable.map { key, _ in
            key.hasSuffix("LABEL") ? "\(key)=test.\(key.lowercased())"
                                   : "\(key)=\(path(key.lowercased()))"
        }
        let script = """
        #!/bin/bash
        case "$1" in
          paths) cat <<'P'
        \(paths.joined(separator: "\n"))
        P
          ;;
          trust) exit 0 ;;
          status) echo "laptop: \(newPolicyMode)"; echo "  changes in 1h" ;;
          blocking) echo "\(blocking)"; [ "\(blocking)" = yes ] ;;
          compare) \(stricter ? "echo 'at least as strict'; exit 0" : "echo looser:; echo '  laptop: allow at mon 09:00'; exit 1") ;;
          *) exit 0 ;;
        esac
        """
        let stub = path("tidegatectl")
        try script.write(toFile: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub)
        return stub
    }

    private func install(_ extra: [String], blocking: String, newPolicyMode: String,
                         stricter: Bool = false) throws -> (status: Int32, output: String) {
        // An installed policy, and a different new one: a policy CHANGE.
        try "{\"installed\": true}".write(toFile: path("policy"), atomically: true, encoding: .utf8)
        try "{\"new\": true}".write(toFile: path("new.json"), atomically: true, encoding: .utf8)
        return try runInstaller(policy: path("new.json"), extra, blocking: blocking,
                                newPolicyMode: newPolicyMode, stricter: stricter)
    }

    /// The daemon's plist, as installed for `client`: where the installer
    /// reads which client this Mac is.
    private func installPlist(client: String) throws {
        let plist: [String: Any] = ["Label": "test.daemon",
                                    "ProgramArguments": ["/x", "run", "--client", client]]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: path("plist")))
    }

    func testChangingTheClientDuringABlockIsRefused() throws {
        // Another device's schedule may be free right now: an unlock with no
        // policy change at all, which used to skip the gate entirely.
        try installPlist(client: "laptop")
        try "{\"same\": true}".write(toFile: path("policy"), atomically: true, encoding: .utf8)
        let result = try runInstaller(policy: path("policy"), [], blocking: "yes",
                                      newPolicyMode: "block_all", client: "phone")
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("the client changes from 'laptop' to 'phone'"), result.output)
    }

    func testDeletingTheInstalledPolicyFirstDoesNotOpenTheGate() throws {
        try installPlist(client: "laptop")
        try? FileManager.default.removeItem(atPath: path("policy"))
        try "{\"new\": true}".write(toFile: path("new.json"), atomically: true, encoding: .utf8)
        let result = try runInstaller(policy: path("new.json"), [], blocking: "yes",
                                      newPolicyMode: "allow")
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("installed policy is missing"), result.output)
    }

    /// The installed policy passed again: no policy change at all.
    private func installSamePolicy(_ extra: [String], blocking: String) throws
        -> (status: Int32, output: String) {
        try "{\"same\": true}".write(toFile: path("policy"), atomically: true, encoding: .utf8)
        return try runInstaller(policy: path("policy"), extra, blocking: blocking,
                                newPolicyMode: "block_all")
    }

    private func runInstaller(policy: String, _ extra: [String], blocking: String,
                              newPolicyMode: String, stricter: Bool = false,
                              client: String = "laptop") throws
        -> (status: Int32, output: String) {
        let binary = try stub(blocking: blocking, newPolicyMode: newPolicyMode, stricter: stricter)
        return try run(Self.installer,
                       ["--binary", binary, "--client", client, "--policy", policy] + extra)
    }

    private func run(_ script: URL, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func testALooserPolicyDuringABlockIsRefused() throws {
        let result = try install([], blocking: "yes", newPolicyMode: "allow")
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("REFUSING"), result.output)
    }

    func testForceGoesAheadAndSaysItIsRecorded() throws {
        let result = try install(["--force"], blocking: "yes", newPolicyMode: "allow")
        XCTAssertTrue(result.output.contains("FORCED"), result.output)
        XCTAssertFalse(result.output.contains("REFUSING"))
    }

    func testNoBlockInForceMeansNoGate() throws {
        // The control: the same change outside a block is just a change.
        let result = try install([], blocking: "no", newPolicyMode: "allow")
        XCTAssertFalse(result.output.contains("REFUSING"), result.output)
    }

    func testAPolicyThatStillBlocksNowButLaterLoosensIsRefused() throws {
        // It used to pass: "still blocks now" said nothing about the window
        // ending two minutes later, with no unlock delay.
        let result = try install([], blocking: "yes", newPolicyMode: "block_all")
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("REFUSING"), result.output)
        XCTAssertTrue(result.output.contains("laptop: allow at mon 09:00"),
                      "the refusal should say how it loosens: \(result.output)")
    }

    func testATighteningDuringABlockGoesAheadWithoutForce() throws {
        let result = try install([], blocking: "yes", newPolicyMode: "block_all", stricter: true)
        XCTAssertFalse(result.output.contains("REFUSING"), result.output)
        XCTAssertFalse(result.output.contains("FORCED"), result.output)
        XCTAssertTrue(result.output.contains("at least as strict everywhere"), result.output)
    }

    func testATrialDuringABlockIsRefused() throws {
        // A trial expiry removes everything when it fires: an unlock in N
        // minutes, recorded nowhere. Same policy, so only the trial is new.
        let result = try installSamePolicy(["--trial", "1"], blocking: "yes")
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("--trial would remove everything"), result.output)
    }

    func testATrialWithNoBlockInForceIsFine() throws {
        let result = try installSamePolicy(["--trial", "1"], blocking: "no")
        XCTAssertFalse(result.output.contains("REFUSING"), result.output)
    }

    // MARK: - The uninstaller: the other door out of a block.

    func testUninstallDuringABlockIsRefused() throws {
        let result = try run(Self.uninstaller, ["--binary", try stub(blocking: "yes")])
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("REFUSING"), result.output)
    }

    func testForcedUninstallDuringABlockIsRecorded() throws {
        let result = try run(Self.uninstaller, ["--binary", try stub(blocking: "yes"), "--force"])
        XCTAssertTrue(result.output.contains("would record a forced removal"), result.output)
    }

    func testBothDoorsTreatAnUnreadableBlockAsABlockWhenRoot() throws {
        // Root is needed to reach this branch for real, so the rule's text is
        // pinned in both scripts. The uninstaller used to go ahead, unforced
        // and unrecorded, saying it needed root while running as root.
        let rules = [(Self.installer, #"if [[ "$LIVE" == unknown* && $COMMIT -eq 1 ]]; then LIVE=yes; fi"#),
                     (Self.uninstaller, #"if [[ "$LIVE_BLOCK" == unknown && $COMMIT -eq 1 ]]; then"#)]
        for (script, rule) in rules {
            let text = try String(contentsOf: script, encoding: .utf8)
            XCTAssertTrue(text.contains(rule), "\(script.lastPathComponent) lost: \(rule)")
        }
    }

    // MARK: - Both scripts read `tidegatectl paths` with their own key lists.

    /// The keys a script's `case "$key"` arms accept, and the keys its
    /// presence loop requires.
    private func keyLists(_ script: URL) throws -> (accepted: Set<String>, required: Set<String>) {
        let text = try String(contentsOf: script, encoding: .utf8)
        let loop = try XCTUnwrap(text.range(of: "while IFS='=' read -r key value; do"))
        let loopEnd = try XCTUnwrap(text.range(of: "done < <(", range: loop.upperBound..<text.endIndex))
        var accepted = Set<String>()
        for line in text[loop.upperBound..<loopEnd.lowerBound].split(separator: "\n") {
            let arm = line.trimmingCharacters(in: .whitespaces)
            guard let close = arm.firstIndex(of: ")"), arm.first?.isUppercase == true else { continue }
            accepted.formUnion(arm[..<close].split(separator: "|").map(String.init))
        }
        let forKey = try XCTUnwrap(text.range(of: "for key in ", range: loopEnd.upperBound..<text.endIndex))
        let forEnd = try XCTUnwrap(text.range(of: "; do", range: forKey.upperBound..<text.endIndex))
        let required = text[forKey.upperBound..<forEnd.lowerBound]
            .split(whereSeparator: { $0 == " " || $0 == "\\" || $0 == "\n" }).map(String.init)
        return (accepted, Set(required))
    }

    func testTheScriptsKeyListsMatchWhatTheBinaryPrints() throws {
        // A key added to InstallPaths and forgotten here used to make the
        // uninstaller die mid-recovery ("unexpected key").
        let table = Set(InstallPaths.shellTable.map(\.key))
        let install = try keyLists(Self.installer)
        XCTAssertEqual(install.accepted, table, "install.sh's case arms")
        XCTAssertEqual(install.required, table, "install.sh's presence check")
        let uninstall = try keyLists(Self.uninstaller)
        XCTAssertTrue(uninstall.accepted.isSubset(of: table),
                      "uninstall.sh accepts keys the binary never prints: \(uninstall.accepted.subtracting(table))")
        // Optional: an older binary does not print it, and the recovery path
        // must still run. uninstall.sh says so where it uses it.
        let optional: Set = ["TRAFFIC_DIRECTORY", "GATE_SETTINGS", "KNOWN_APPS"]
        XCTAssertTrue(optional.isSubset(of: uninstall.accepted))
        XCTAssertEqual(uninstall.required, uninstall.accepted.subtracting(optional),
                       "uninstall.sh should require exactly the keys it sets, bar the optional ones")
    }
}
