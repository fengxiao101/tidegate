// Subprocess — runs one of the system tools this package depends on (pfctl,
// launchctl, route, arp, scutil, ifconfig, curl, osascript) and waits for it.
//
// One place, so every caller gets the two things that are easy to get wrong:
//   - stdout and stderr are read at the same time. Read one after the other,
//     a tool that fills the second pipe (a few KB) blocks writing to it
//     while we wait on the first, and both hang for good;
//   - stdin is always closed, so a tool reading `-f -` sees its input end;
//   - our ends of the pipes are closed before returning.
//
// GOTCHA: a Pipe's handles close only when Foundation frees them, and a loop
// with no autorelease pool (the daemon's) never does. Left to that, every
// run leaked two descriptors, and the daemon hit "Too many open files" about
// two hours in, failing closed (docs/09, E8).

import Foundation

public enum Subprocess {
    public struct Result: Sendable {
        public let status: Int32
        public let stdout: String
        public let stderr: String
    }

    /// Run `executable` with `arguments`, feeding `input` on stdin. Throws
    /// only if it could not be started. `environment` nil inherits ours.
    @discardableResult
    public static func run(_ executable: String, _ arguments: [String], input: String? = nil,
                           environment: [String: String]? = nil) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let out = Pipe(), err = Pipe(), stdin = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = stdin

        try process.run()
        let stderr = readInBackground(err)
        if let input { stdin.fileHandleForWriting.write(Data(input.utf8)) }
        try? stdin.fileHandleForWriting.close()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let errors = stderr()
        try? out.fileHandleForReading.close()
        try? err.fileHandleForReading.close()
        return Result(status: process.terminationStatus,
                      stdout: String(decoding: stdout, as: UTF8.self),
                      stderr: String(decoding: errors, as: UTF8.self))
    }

    /// Reads a pipe to its end on another thread; the result waits for it.
    private static func readInBackground(_ pipe: Pipe) -> () -> Data {
        let done = DispatchSemaphore(value: 0)
        let box = DataBox()
        DispatchQueue.global().async {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        return { done.wait(); return box.data }
    }

    private final class DataBox: @unchecked Sendable { var data = Data() }
}
