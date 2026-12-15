// FileTrust — is this root daemon taking orders from someone who isn't root?
//
// Everything Layer 1 reads as root is an instruction: the policy sets the
// schedule, the anchor file becomes the firewall at boot, the plist says what
// launchd runs. A file another account can rewrite is that account's
// instruction — so a user-writable policy is an unlock that needs no
// password, no wait and no ledger entry. The macOS threat model assumes the
// owner does NOT hold root (docs/02); these checks are what makes that
// assumption mean something.
//
// Directories count too, and for the same reason: whoever can write the
// directory can replace the file inside it, or plant one that isn't there yet.

import Darwin
import Foundation

public struct FileTrust {
    public struct Problem: Sendable, CustomStringConvertible {
        public let path: String
        public let detail: String
        public var description: String { "\(path) \(detail)" }
    }

    /// Problems with `path` and every directory above it. Empty means only
    /// root can change what the daemon will read there.
    ///
    /// A path that does not exist is not itself a problem — its directories
    /// still are, because a writable directory is where a missing file gets
    /// planted.
    public static func problems(with path: String) -> [Problem] {
        // Symlinks are resolved first: a link's own mode is irrelevant, the
        // target's is what an attacker would be rewriting. /etc is a symlink
        // to /private/etc on macOS, so this is the common case, not an edge.
        // GOTCHA: NSString's resolvingSymlinksInPath strips "/private" again
        // and so checked the /etc link, never /private/etc; realpath(3) does not.
        var url = URL(fileURLWithPath: realPath(path)).standardizedFileURL
        var found: [Problem] = []
        while true {
            if let problem = problem(at: url.path) { found.append(problem) }
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }  // reached "/"
            url = parent
        }
        return found
    }

    /// realpath(3) of the deepest part of `path` that exists, with the rest
    /// (a file not created yet) appended unchanged.
    static func realPath(_ path: String) -> String {
        var existing = URL(fileURLWithPath: path).standardizedFileURL
        var missing: [String] = []
        while existing.path != "/" {
            if let resolved = realpath(existing.path, nil) {
                defer { free(resolved) }
                return ([String(cString: resolved)] + missing.reversed()).joined(separator: "/")
            }
            missing.append(existing.lastPathComponent)
            existing.deleteLastPathComponent()
        }
        return "/" + missing.reversed().joined(separator: "/")
    }

    private static func problem(at path: String) -> Problem? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return Problem(path: path, detail: "cannot be inspected, so it cannot be trusted")
        }
        return verdict(
            path: path,
            owner: (attributes[.ownerAccountID] as? NSNumber)?.intValue ?? -1,
            ownerName: attributes[.ownerAccountName] as? String,
            mode: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0,
            isDirectory: (attributes[.type] as? FileAttributeType) == .typeDirectory
        )
    }

    /// The rule itself, separated from reading the filesystem so it can be
    /// tested for every combination — including ones that need root to create.
    static func verdict(
        path: String,
        owner: Int,
        ownerName: String? = nil,
        mode: Int,
        isDirectory: Bool
    ) -> Problem? {
        if owner != 0 {
            return Problem(path: path, detail: "is owned by \(ownerName ?? "uid \(owner)"), not root")
        }
        // GOTCHA: a world-writable directory is acceptable when the sticky bit
        // is set — /tmp is 1777. Sticky means others may add their own files
        // but cannot replace or delete root's. Without this exception every
        // path under /tmp would read as a hole, and the real holes would be
        // lost in the noise.
        let sticky = isDirectory && (mode & 0o1000) != 0
        guard mode & 0o022 != 0, !sticky else { return nil }
        let who = mode & 0o002 != 0 ? "anyone" : "its group"
        return Problem(
            path: path,
            detail: String(format: "is mode %o, so %@ can write it", mode, who)
        )
    }
}
