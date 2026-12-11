// Launchctl — asking launchd whether a job is actually running.
//
// "Installed" and "running" are different states, and the gap between them is
// a bypass: on macOS 13+ a system LaunchDaemon appears in System Settings >
// Login Items & Extensions, and with that switch off launchd keeps the job
// loaded and refuses to start it ("BTM policy"). `launchctl print` then
// succeeds and reports no pid.
//
// One of three external commands this package runs; see Pfctl's note.

import Foundation

public protocol ServiceInspector: Sendable {
    /// Is launchd running this job right now — not merely holding it?
    func isRunning(label: String) throws -> Bool
    /// Does launchd hold this job at all? A periodic job (the watchdog) is
    /// loaded but between runs most of the time, so "running" is the wrong
    /// question for it — and a plist on disk that launchd does not hold
    /// (after `bootout`, or the Login Items switch) runs nothing.
    func isLoaded(label: String) throws -> Bool
}

public struct Launchctl: ServiceInspector, Sendable {
    public static let defaultPath = "/bin/launchctl"

    public let executable: String

    public init(executable: String = Launchctl.defaultPath) {
        self.executable = executable
    }

    public func isRunning(label: String) throws -> Bool {
        guard let output = try printJob(label) else { return false }
        return Launchctl.reportsPid(in: output)
    }

    public func isLoaded(label: String) throws -> Bool {
        try printJob(label) != nil
    }

    /// `launchctl print system/<label>`: nil when launchd does not hold the
    /// job (it exits non-zero), the description when it does.
    private func printJob(_ label: String) throws -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["print", "system/\(label)"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// A running job reports its pid; a job launchd is holding but not
    /// starting does not. Matching on "pid = " rather than "state = running"
    /// because the state wording has changed between releases and this has
    /// not. Separate from the call so it can be tested without launchd.
    static func reportsPid(in output: String) -> Bool {
        output.contains("pid = ")
    }
}
