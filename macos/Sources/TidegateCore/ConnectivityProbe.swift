// ConnectivityProbe — "can this machine actually open a connection?"
//
// This is what lets Layer 1 make a claim Layer 0 cannot: on the Mac the
// enforcer and the blocked machine are the same computer, so after loading
// rules we can try to reach the internet ourselves and see it fail. The
// box can only ever report what it *intended*.
//
// A TCP connect, not an HTTP fetch: a captive portal or a cached response can
// make HTTP look alive when nothing routes. Reaching the handshake is the
// honest signal.
//
// GOTCHA: a failed connect does not prove *our* rules did it — the Wi-Fi may
// simply be off. The self-test therefore probes before and after, and only
// claims success when reachability actually changed.

import Darwin
import Foundation

/// One answer per probe target: could it be reached?
public typealias Survey = [(target: ProbeTarget, reachable: Bool)]

public struct ProbeTarget: Sendable, Equatable {
    public let host: String
    public let port: UInt16
    public let label: String

    public init(host: String, port: UInt16, label: String? = nil) {
        self.host = host
        self.port = port
        self.label = label ?? "\(host):\(port)"
    }

    /// Public resolvers on 443: always listening, no login, and not a site
    /// whose outage would make the self-test lie.
    public static let defaults = [
        ProbeTarget(host: "1.1.1.1", port: 443, label: "Cloudflare"),
        ProbeTarget(host: "8.8.8.8", port: 443, label: "Google"),
    ]
}

public enum ConnectivityProbe {
    /// Whether a TCP connection to `target` completes within `timeout`.
    ///
    /// Non-blocking connect plus poll(), because a blocking connect to a
    /// blackholed address sits for the system timeout — over a minute — and a
    /// self-test that appears to hang invites pulling the plug mid-test.
    public static func canReach(
        _ target: ProbeTarget, timeout: TimeInterval = 3
    ) -> Bool {
        guard let descriptor = connectedSocket(to: target, timeout: timeout) else {
            return false
        }
        close(descriptor)
        return true
    }

    /// An open socket to `target`, or nil. The caller owns it and must close
    /// it. Factored out so `canReach` and `HeldConnection` share one copy of
    /// the non-blocking connect dance rather than two that can drift.
    static func connectedSocket(
        to target: ProbeTarget, timeout: TimeInterval
    ) -> Int32? {
        var hints = addrinfo(
            ai_flags: AI_NUMERICSERV,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(target.host, String(target.port), &hints, &list) == 0,
              let resolved = list
        else {
            // DNS or address parsing failed. That is itself unreachable as far
            // as the caller is concerned.
            return nil
        }
        defer { freeaddrinfo(resolved) }

        var candidate: UnsafeMutablePointer<addrinfo>? = resolved
        while let entry = candidate {
            if let descriptor = connects(entry.pointee, timeout: timeout) {
                return descriptor
            }
            candidate = entry.pointee.ai_next
        }
        return nil
    }

    private static func connects(_ info: addrinfo, timeout: TimeInterval) -> Int32? {
        let descriptor = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
        guard descriptor >= 0 else { return nil }

        let flags = fcntl(descriptor, F_GETFL, 0)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            close(descriptor)
            return nil
        }

        let started = connect(descriptor, info.ai_addr, info.ai_addrlen)
        if started == 0 { return descriptor }
        // Anything other than "in progress" is an immediate refusal, which is
        // an answer, not a reason to wait.
        guard errno == EINPROGRESS else {
            close(descriptor)
            return nil
        }

        var descriptors = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        let milliseconds = Int32(timeout * 1000)
        guard poll(&descriptors, 1, milliseconds) == 1 else {
            close(descriptor)
            return nil
        }

        // Writable can also mean "failed". SO_ERROR is the real verdict.
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &size) == 0,
              error == 0
        else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    /// Which of `targets` respond. Reported in full rather than as a bool, so
    /// "one of two reachable" can't be rounded to "connected".
    public static func survey(
        _ targets: [ProbeTarget] = ProbeTarget.defaults, timeout: TimeInterval = 3
    ) -> Survey {
        targets.map { ($0, canReach($0, timeout: timeout)) }
    }
}
