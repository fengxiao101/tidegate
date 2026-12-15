// SocketScanner — which process owns a connection, from the kernel's own
// tables. This is what `lsof -i` does, through libproc: the kernel's
// per-process list of open files, where every socket shows its protocol,
// ports, addresses and TCP state.
//
// It is how the smart-away gate (docs/08, level 3) knows who is asking
// without Apple's Network Extension: a connection pf dropped sits in
// SYN_SENT, retrying, and its owner can be looked up.
//
// GOTCHA: an ordinary process sees only its own user's processes; root sees
// all. The daemon is root. Whether root sees every process on macOS 27 is
// VM-TEST (docs/09, L3-a).

import Darwin
import Foundation

public struct SocketEntry: Hashable, Sendable {
    public enum Transport: Sendable { case tcp, udp }

    public let pid: pid_t
    public let transport: Transport
    public let localPort: Int
    /// nil for an unconnected UDP socket, which has no single peer.
    public let remoteAddress: String?
    public let remotePort: Int
    /// TCP only: true while the first packet has not been answered, which
    /// is where a connection pf dropped waits.
    public let connecting: Bool
    /// Something else holds this socket too: another process, a copy in
    /// transit over a Unix socket, or a dup. The kernel's PROC_FP_SHARED.
    public let shared: Bool

    public init(pid: pid_t, transport: Transport, localPort: Int, remoteAddress: String?,
                remotePort: Int, connecting: Bool, shared: Bool = false) {
        self.pid = pid
        self.transport = transport
        self.localPort = localPort
        self.remoteAddress = remoteAddress
        self.remotePort = remotePort
        self.connecting = connecting
        self.shared = shared
    }
}

public enum SocketScanner {
    /// Every internet socket of every process we may inspect.
    public static func all() -> [SocketEntry] {
        allProcesses().flatMap(sockets(of:))
    }

    /// Who owns the socket a logged packet came from: the one process whose
    /// socket has exactly this local port, transport, remote address and
    /// remote port. nil if none, or if several processes share it.
    ///
    /// Exact on purpose (review, 2026-12-15): matching a listening socket or
    /// an unconnected UDP socket "to anywhere" let malware send from a port a
    /// trusted app also held (SO_REUSEPORT on 5353, or the same port on
    /// another address) and be credited to that app. A UDP socket that never
    /// called connect() is therefore never anyone's: its packets are refused
    /// while the gate is closed (QUIC then falls back to TCP).
    ///
    /// A shared socket is nobody's either (G15, closed 2026-12-15): malware
    /// could start a connection, hand it to a trusted program (inherited
    /// across exec, or passed over a Unix socket) and keep a copy to use once
    /// the gate opens for the trusted one. Keeping that copy is what marks
    /// the socket shared. Measured 2026-12-15: none of 94 live connections
    /// on a working Mac was shared (docs/01 §23).
    public static func owner(
        transport: SocketEntry.Transport, localPort: Int, remoteAddress: String, remotePort: Int,
        in entries: [SocketEntry]? = nil
    ) -> pid_t? {
        let matches = (entries ?? all()).filter { entry in
            entry.transport == transport && entry.localPort == localPort
                && entry.remoteAddress == remoteAddress && entry.remotePort == remotePort
        }
        guard !matches.contains(where: \.shared) else { return nil }
        let pids = Set(matches.map(\.pid))
        return pids.count == 1 ? pids.first : nil
    }

    public static func allProcesses() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        // Headroom: processes start between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard filled > 0 else { return [] }
        return Array(pids.prefix(Int(filled))).filter { $0 > 0 }
    }

    public static func sockets(of pid: pid_t) -> [SocketEntry] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let capacity = Int(size) / MemoryLayout<proc_fdinfo>.stride + 16
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let used = proc_pidinfo(
            pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(capacity * MemoryLayout<proc_fdinfo>.stride)
        )
        guard used > 0 else { return [] }
        let listed = Int(used) / MemoryLayout<proc_fdinfo>.stride
        return descriptors.prefix(listed)
            .filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) }
            .compactMap { entry(pid: pid, fd: $0.proc_fd) }
    }

    private static func entry(pid: pid_t, fd: Int32) -> SocketEntry? {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.stride)
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { return nil }
        let socket = info.psi
        guard socket.soi_family == AF_INET || socket.soi_family == AF_INET6 else { return nil }
        let shared = info.pfi.fi_status & UInt32(PROC_FP_SHARED) != 0

        switch Int(socket.soi_kind) {
        case SOCKINFO_TCP:
            let tcp = socket.soi_proto.pri_tcp
            return make(pid, .tcp, tcp.tcpsi_ini, connecting: tcp.tcpsi_state == TSI_S_SYN_SENT, shared: shared)
        case SOCKINFO_IN where socket.soi_protocol == IPPROTO_UDP:
            return make(pid, .udp, socket.soi_proto.pri_in, connecting: false, shared: shared)
        default:
            return nil
        }
    }

    private static func make(
        _ pid: pid_t, _ transport: SocketEntry.Transport, _ inet: in_sockinfo, connecting: Bool,
        shared: Bool
    ) -> SocketEntry {
        // Ports are stored in network byte order inside an int.
        let remotePort = Int(UInt16(truncatingIfNeeded: inet.insi_fport).bigEndian)
        let localPort = Int(UInt16(truncatingIfNeeded: inet.insi_lport).bigEndian)
        let remote = address(inet.insi_faddr, isIPv4: inet.insi_vflag & UInt8(INI_IPV4) != 0)
        return SocketEntry(
            pid: pid, transport: transport, localPort: localPort,
            remoteAddress: remotePort == 0 ? nil : remote,
            remotePort: remotePort, connecting: connecting, shared: shared
        )
    }

    private static func address(
        _ value: in_sockinfo.__Unnamed_union_insi_faddr, isIPv4: Bool
    ) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        var copy = value
        let ok: Bool = withUnsafePointer(to: &copy) { pointer in
            if isIPv4 {
                var v4 = pointer.withMemoryRebound(to: in4in6_addr.self, capacity: 1) { $0.pointee.i46a_addr4 }
                return inet_ntop(AF_INET, &v4, &buffer, socklen_t(buffer.count)) != nil
            }
            var v6 = pointer.withMemoryRebound(to: in6_addr.self, capacity: 1) { $0.pointee }
            return inet_ntop(AF_INET6, &v6, &buffer, socklen_t(buffer.count)) != nil
        }
        guard ok else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// Facts about a process the gate needs, from the same kernel tables.
public enum ProcessFacts {
    public static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    /// The process macOS holds responsible for `pid`: the app an XPC helper
    /// works for (Safari for WebKit's networking process), or the app a
    /// child inherited it from. It is what Activity Monitor and privacy
    /// prompts attribute work to.
    ///
    /// GOTCHA: `responsibility_get_pid_responsible_for_pid` is not public API,
    /// though long-stable (measured 2026-12-15, docs/01 §21). Looked up at
    /// run time; if it ever goes, this returns nil and helpers are judged as
    /// themselves (Safari's pages then wait in strict mode: fail closed).
    public static func responsible(for pid: pid_t) -> pid_t? {
        guard let lookup = responsibleLookup else { return nil }
        let owner = lookup(pid)
        return owner > 0 ? owner : nil
    }

    private typealias ResponsibleLookup = @convention(c) (pid_t) -> pid_t
    private static let responsibleLookup: ResponsibleLookup? = {
        guard let handle = dlopen(nil, RTLD_NOW),
              let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleLookup.self)
    }()

    /// The executable's path, or nil if the process is gone.
    public static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))   // PROC_PIDPATHINFO_MAXSIZE
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// When the process started, from the kernel; nil if it is gone.
    public static func startTime(of pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }

    /// The process's command line (argv), from the kernel; nil if it is gone
    /// or not ours to read (root reads every process's).
    ///
    /// KERN_PROCARGS2 returns: argc (int32), the executable path, NUL
    /// padding, then argc NUL-terminated arguments, then the environment.
    public static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parseArguments(Array(buffer.prefix(size)))
    }

    static func parseArguments(_ bytes: [UInt8]) -> [String]? {
        guard bytes.count >= 4 else { return nil }
        let argc = Int(bytes.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var index = 4
        while index < bytes.count, bytes[index] != 0 { index += 1 }   // executable path
        while index < bytes.count, bytes[index] == 0 { index += 1 }   // padding
        var arguments: [String] = []
        while arguments.count < argc, index < bytes.count {
            let end = bytes[index...].firstIndex(of: 0) ?? bytes.count
            arguments.append(String(decoding: bytes[index..<end], as: UTF8.self))
            index = end + 1
        }
        return arguments.count == argc ? arguments : nil
    }

    /// pid, its parent, its parent's parent… up to (not including) launchd.
    /// Bounded, in case a cycle ever appears from pid reuse mid-walk.
    public static func ancestry(of pid: pid_t, limit: Int = 32) -> [pid_t] {
        var chain: [pid_t] = []
        var current: pid_t? = pid
        while let next = current, next > 1, chain.count < limit, !chain.contains(next) {
            chain.append(next)
            current = parent(of: next)
        }
        return chain
    }
}
