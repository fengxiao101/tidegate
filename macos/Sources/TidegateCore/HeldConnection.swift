// HeldConnection — a connection opened BEFORE the block and used during it.
//
// Why this is a separate question from "can I connect?": pf decides per
// packet, except for packets that match an existing state entry, which skip
// rule evaluation entirely. So loading a block can leave already-established
// connections running — and "I just keep the tab open" is the first thing
// anyone tries. A self-test that only opens fresh connections would call that
// blocked.
//
// Plain HTTP on port 80, not 443: we need to send a request and read a reply,
// and doing that over TLS would mean a handshake whose own failures look like
// a block. A literal IP, so no DNS is involved either.
//
// GOTCHA: `block drop` discards silently, so a blocked connection goes QUIET
// rather than closing. A closed connection means the far end hung up — that is
// not evidence of blocking, and must not be counted as such.

import Darwin
import Foundation

public final class HeldConnection {
    public enum Attempt: Sendable, Equatable {
        /// Data came back: this connection still works.
        case responded(bytes: Int)
        /// Nothing came back before the timeout — what `block drop` looks like.
        case silent
        /// The far end hung up. Proves nothing either way.
        case closed
        case failed(String)

        public var label: String {
            switch self {
            case .responded(let bytes): return "still carrying data (\(bytes) bytes)"
            case .silent: return "silent"
            case .closed: return "closed by the far end — inconclusive"
            case .failed(let why): return "not checked (\(why))"
            }
        }
    }

    /// Port 80 so a request and a reply need no TLS.
    public static let defaultTarget = ProbeTarget(
        host: "1.1.1.1", port: 80, label: "held connection"
    )

    private var descriptor: Int32?

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit { close() }

    public static func open(
        to target: ProbeTarget = HeldConnection.defaultTarget,
        timeout: TimeInterval = 3
    ) -> HeldConnection? {
        guard let descriptor = ConnectivityProbe.connectedSocket(
            to: target, timeout: timeout
        ) else { return nil }
        return HeldConnection(descriptor: descriptor)
    }

    /// Send a request on the existing connection and see whether a reply
    /// arrives. Keep-alive, so the same connection can be used again.
    public func exchange(
        host: String = "1.1.1.1", timeout: TimeInterval = 3
    ) -> Attempt {
        guard let descriptor else { return .failed("already closed") }
        let request = "HEAD / HTTP/1.1\r\nHost: \(host)\r\nConnection: keep-alive\r\n\r\n"
        let bytes = Array(request.utf8)
        let written = bytes.withUnsafeBytes { buffer in
            send(descriptor, buffer.baseAddress, buffer.count, 0)
        }
        if written < 0 {
            // EPIPE/ECONNRESET mean the connection is gone, which is not the
            // same as blocked.
            return errno == EPIPE || errno == ECONNRESET
                ? .closed
                : .failed("send failed: \(String(cString: strerror(errno)))")
        }

        var descriptors = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptors, 1, Int32(timeout * 1000))
        if ready == 0 { return .silent }
        guard ready == 1 else {
            return .failed("poll failed: \(String(cString: strerror(errno)))")
        }

        var buffer = [UInt8](repeating: 0, count: 1024)
        let read = recv(descriptor, &buffer, buffer.count, 0)
        if read > 0 { return .responded(bytes: read) }
        if read == 0 { return .closed }
        return errno == ECONNRESET
            ? .closed
            : .failed("recv failed: \(String(cString: strerror(errno)))")
    }

    public func close() {
        guard let open = descriptor else { return }
        descriptor = nil
        Darwin.close(open)
    }
}
