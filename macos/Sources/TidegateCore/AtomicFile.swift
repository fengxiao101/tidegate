// AtomicFile — writing a file that a reader never sees half of.
//
// Both files this project writes become authority: the anchor file IS the
// firewall at boot, and the lock state holds the wait you are serving. A torn
// write to the first breaks pf for every system component; a torn write to the
// second loses a wait or an emergency count.
//
// The Python counterpart is tidegate/files.py's write_atomic, and this
// matches it deliberately — including O_EXCL|O_NOFOLLOW, which stops a symlink
// planted at the temporary path from redirecting the write somewhere we did
// not mean to touch.

import Darwin
import Foundation

public enum AtomicFile {
    public struct WriteError: Error, CustomStringConvertible {
        public let description: String
    }

    /// How a JSON file spells its dates. Fixed per file: changing it would
    /// make every file already on disk unreadable.
    public enum Dates: Sendable {
        /// Foundation's default, seconds since 2001: the settings files.
        case reference
        /// ISO 8601 text: the status file and the quick-pause request.
        case iso8601
    }

    /// `value` as readable JSON (indented, keys sorted, ending in a newline),
    /// written atomically: for the small settings files root keeps.
    public static func writeJSON<Value: Encodable>(_ value: Value, to path: String, mode: mode_t,
                                                   dates: Dates = .reference) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if dates == .iso8601 { encoder.dateEncodingStrategy = .iso8601 }
        try write(String(decoding: try encoder.encode(value), as: UTF8.self) + "\n", to: path, mode: mode)
    }

    /// What writeJSON wrote; nil if it is missing or unreadable.
    public static func readJSON<Value: Decodable>(_ type: Value.Type, from path: String,
                                                  dates: Dates = .reference) -> Value? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? decode(type, from: data, dates: dates)
    }

    /// For a caller that reads the bytes itself, or must say why they failed.
    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data,
                                                dates: Dates = .reference) throws -> Value {
        let decoder = JSONDecoder()
        if dates == .iso8601 { decoder.dateDecodingStrategy = .iso8601 }
        return try decoder.decode(type, from: data)
    }

    /// Write `text` to `path`, replacing whatever is there, atomically.
    ///
    /// The temporary file is created in the SAME directory, because rename is
    /// only atomic within one filesystem — /tmp is a different one, and would
    /// turn this into a copy with a window in the middle.
    public static func write(_ text: String, to path: String, mode: mode_t = 0o600) throws {
        let destination = URL(fileURLWithPath: path)
        let directory = destination.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        // Unique per write, not just per process: O_EXCL refuses an existing
        // name, so a temporary left by a crash would otherwise block every
        // later writer that happened to get the same pid, root's included.
        let temporary = directory.appendingPathComponent(
            ".\(destination.lastPathComponent).\(getpid()).\(UUID().uuidString).tmp"
        ).path

        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
        guard descriptor >= 0 else {
            throw WriteError(
                description: "could not create \(temporary): \(errnoText())"
            )
        }

        func fail(_ what: String) -> WriteError {
            let message = "\(what): \(errnoText())"
            close(descriptor)
            unlink(temporary)
            return WriteError(description: "could not write \(path) — \(message)")
        }

        // Explicit, not inherited: O_CREAT's mode is masked by whatever umask
        // the caller happened to have, and these files decide who can change
        // the firewall.
        guard fchmod(descriptor, mode) == 0 else { throw fail("fchmod") }

        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { buffer in
                Darwin.write(descriptor, buffer.baseAddress, buffer.count)
            }
            guard written > 0 else { throw fail("write") }
            offset += written
        }
        // Before the rename, so a power loss cannot leave the name pointing at
        // a file whose contents never reached the disk.
        guard fsync(descriptor) == 0 else { throw fail("fsync") }
        close(descriptor)

        guard rename(temporary, path) == 0 else {
            let message = errnoText()
            unlink(temporary)
            throw WriteError(description: "could not rename onto \(path): \(message)")
        }
    }
}

/// The C library's words for the last failed call. Read it before any other
/// system call (close, unlink), which may overwrite errno.
func errnoText() -> String {
    String(cString: strerror(errno))
}
