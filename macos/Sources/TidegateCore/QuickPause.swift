// QuickPause — "Go offline now": the pause behind the menu's button.
//
// The menu asks the root service over XPC (Control.swift), and root writes
// the request file (InstallPaths.quickPause). A pause can only add a block:
// the service computes max(normal decision, quick pause), so lifting one
// cannot override a schedule or a locked session.

import Darwin
import Foundation
import notify

public struct QuickPauseRequest: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let notificationName = "app.tidegate.quick-pause.changed"
    /// A real request is ~250 bytes. The cap bounds what root will read:
    /// `--quick-pause` can name any path, including one a user controls.
    static let maxRequestBytes = 16_384

    public let version: Int
    public let id: UUID
    public let paused: Bool
    public let endsAt: Date?
    public let writtenAt: Date

    public init(paused: Bool, endsAt: Date? = nil, now: Date = Date(), id: UUID = UUID()) {
        self.version = Self.currentVersion
        self.id = id
        self.paused = paused
        self.endsAt = endsAt
        self.writtenAt = now
    }

    public var isActive: Bool {
        isActive(at: Date())
    }

    public func isActive(at now: Date) -> Bool {
        paused && (endsAt == nil || endsAt! > now)
    }

    /// Root reads this from a directory the user owns, so the user chooses
    /// what sits at `path`. A named pipe there would block an ordinary read
    /// forever and freeze the daemon's loop, so a schedule would never start:
    /// hence O_NONBLOCK and the regular-file check. O_NOFOLLOW and the link
    /// count stop root being pointed at a file the user could not read.
    public static func read(from path: String) throws -> QuickPauseRequest? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if descriptor < 0 && errno == ENOENT { return nil }
        guard descriptor >= 0 else {
            throw QuickPauseError(
                "could not open the quick-pause request: \(String(cString: strerror(errno)))"
            )
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)

        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1 else {
            throw QuickPauseError("the quick-pause request is not a plain file")
        }
        guard info.st_size <= maxRequestBytes else {
            throw QuickPauseError("the quick-pause request is larger than 16 KiB")
        }
        let data = try handle.read(upToCount: maxRequestBytes) ?? Data()
        let request = try JSONDecoder.tidegate.decode(QuickPauseRequest.self, from: data)
        guard request.version == currentVersion else {
            throw QuickPauseError(
                "quick-pause version \(request.version) is not supported"
            )
        }
        return request
    }

    public func write(to path: String) throws {
        let data = try JSONEncoder.tidegate.encode(self)
        guard let text = String(data: data, encoding: .utf8) else {
            throw QuickPauseError("could not encode the quick-pause request")
        }
        try AtomicFile.write(text + "\n", to: path, mode: 0o600)
    }

    /// Darwin notifications carry no payload. They only wake the service;
    /// the bounded JSON request remains the single source of truth.
    public static func notifyService() {
        notify_post(notificationName)
    }

    /// The service's side of `notifyService`. GOTCHA: CFNotificationCenter
    /// delivers only while a run loop spins, and the daemon sleeps on a
    /// semaphore, so its observer never fired. libnotify's dispatch variant
    /// needs no run loop.
    public static func listen(_ handler: @escaping @Sendable () -> Void) -> Listener? {
        var token: Int32 = 0
        let status = notify_register_dispatch(
            notificationName, &token, DispatchQueue.global()
        ) { _ in handler() }
        return status == NOTIFY_STATUS_OK ? Listener(token: token) : nil
    }

    public struct Listener: Sendable {
        let token: Int32
        public func cancel() { notify_cancel(token) }
    }
}

public struct QuickPauseError: Error, CustomStringConvertible, Sendable {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

public struct ServiceStatus: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case available
        case quickPause = "quick_pause"
        case scheduledOrLocked = "scheduled_or_locked"
        /// The on-demand gate's rules are loaded and verified.
        case gate
        case problem
    }

    /// The gate's live state, for the menu. Changes several times an hour,
    /// so the daemon rewrites the status whenever it does.
    public struct GateReport: Codable, Equatable, Sendable {
        public let open: Bool
        public let trustedNetwork: Bool
        /// Unknown programs refused while you were away, since the service
        /// started.
        public let blockedUnknown: Int

        public init(open: Bool, trustedNetwork: Bool, blockedUnknown: Int = 0) {
            self.open = open
            self.trustedNetwork = trustedNetwork
            self.blockedUnknown = blockedUnknown
        }
    }

    public let version: Int
    public let phase: Phase
    public let effectiveMode: Mode
    public let quickPauseActive: Bool
    public let quickPauseEndsAt: Date?
    public let requestID: UUID?
    public let verified: Bool
    public let detail: String
    public let updatedAt: Date
    public let gate: GateReport?

    public init(
        phase: Phase,
        effectiveMode: Mode,
        quickPauseActive: Bool,
        quickPauseEndsAt: Date?,
        requestID: UUID?,
        verified: Bool,
        detail: String,
        updatedAt: Date = Date(),
        gate: GateReport? = nil
    ) {
        self.version = 1
        self.phase = phase
        self.effectiveMode = effectiveMode
        self.quickPauseActive = quickPauseActive
        self.quickPauseEndsAt = quickPauseEndsAt
        self.requestID = requestID
        self.verified = verified
        self.detail = detail
        self.updatedAt = updatedAt
        self.gate = gate
    }

    /// What one daemon tick tells the menu. `verified` means rules were
    /// really loaded and pf is filtering; a dry run never qualifies, or a
    /// test run would show "Internet paused" with nothing blocked.
    public static func after(
        tick applied: Applied?,
        tickSummary: String,
        request: QuickPauseRequest?,
        requestError: String?,
        gate: GateReport? = nil,
        now: Date = Date()
    ) -> ServiceStatus {
        let quickPauseActive = request?.isActive(at: now) ?? false
        let enforced = applied.map { $0.committed && $0.ok } ?? false
        let verified = enforced && requestError == nil

        let phase: Phase
        if !verified {
            phase = .problem
        } else if applied?.quickPauseApplied == true {
            phase = .quickPause
        } else if applied?.gateApplied == true {
            phase = .gate
        } else if applied?.mode == .blockAll {
            phase = .scheduledOrLocked
        } else {
            phase = .available
        }

        var detail = tickSummary
        if let requestError {
            detail = "Could not read the menu request: \(requestError)"
        } else if let applied, !applied.committed {
            detail = "Dry run: nothing was applied. \(tickSummary)"
        }
        return ServiceStatus(
            phase: phase,
            effectiveMode: applied?.mode ?? .allow,
            quickPauseActive: quickPauseActive,
            quickPauseEndsAt: quickPauseActive ? request?.endsAt : nil,
            requestID: request?.id,
            verified: verified,
            detail: detail,
            updatedAt: now,
            gate: applied?.gateApplied == true ? gate : nil
        )
    }

    /// Missing is not an error: it is how a Mac without Tidegate looks.
    /// Anything else unreadable is, and must not pass for "not set up".
    public static func load(from path: String = InstallPaths.serviceStatus)
        -> (status: ServiceStatus?, error: String?) {
        guard FileManager.default.fileExists(atPath: path) else { return (nil, nil) }
        do {
            return (try read(from: path), nil)
        } catch {
            return (nil, "\(error)")
        }
    }

    public static func read(from path: String = InstallPaths.serviceStatus) throws
        -> ServiceStatus {
        try JSONDecoder.tidegate.decode(
            ServiceStatus.self,
            from: Data(contentsOf: URL(fileURLWithPath: path))
        )
    }

    public func write(to path: String = InstallPaths.serviceStatus) throws {
        let data = try JSONEncoder.tidegate.encode(self)
        guard let text = String(data: data, encoding: .utf8) else {
            throw QuickPauseError("could not encode service status")
        }
        try AtomicFile.write(text + "\n", to: path, mode: 0o644)
    }
}

private extension JSONEncoder {
    static var tidegate: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

private extension JSONDecoder {
    static var tidegate: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
