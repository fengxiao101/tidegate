// ExternalProbe — can a DIFFERENT process get out?
//
// Our own sockets are not the question. A developer report says pf's
// block-all rules were ignored for some processes on macOS 15.0-15.3.1 while
// tcpdump still showed the packets leaving (research doc 3.1). An in-process
// probe cannot see that at all: it would report "unreachable" and we would
// call the block proven.
//
// So the self-test asks a program we did not write, over a plain HTTP request
// to a literal IP — no DNS, no TLS, nothing that could fail for its own
// reasons and be mistaken for a block.

import Foundation

public enum ExternalProbe {
    public enum Result: Sendable, Equatable {
        case reachable
        case unreachable(exitCode: Int32)
        /// Could not ask. Never folded into `unreachable`: "no answer" and
        /// "blocked" are the two things this whole layer must not confuse.
        case unavailable(String)

        public var label: String {
            switch self {
            case .reachable: return "reachable"
            case .unreachable(let code): return "unreachable (curl exit \(code))"
            case .unavailable(let why): return "not checked (\(why))"
            }
        }
    }

    public static let curlPath = "/usr/bin/curl"

    /// A HEAD request to 1.1.1.1 over HTTP. Plain HTTP on purpose: a TLS or
    /// certificate failure would exit non-zero after the connection
    /// succeeded, which would read as blocked when it was not.
    public static func run(
        url: String = "http://1.1.1.1",
        timeout: Int = 3
    ) -> Result {
        guard FileManager.default.isExecutableFile(atPath: curlPath) else {
            return .unavailable("\(curlPath) is not there")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: curlPath)
        process.arguments = [
            "--head", "--silent", "--output", "/dev/null",
            "--max-time", "\(timeout)", url,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return .unavailable("could not run curl: \(error.localizedDescription)")
        }
        return process.terminationStatus == 0
            ? .reachable
            : .unreachable(exitCode: process.terminationStatus)
    }
}
