// TrafficRecord — one calendar day of traffic, as the daily report sees it:
// which program connected where, what the gate refused, what knocked from
// outside, which names were looked up, and how long the gate was closed.
//
// Built from pf's log (BlockedAttempts.swift): one record per connection,
// attributed to its program by a socket scan. Kept by the root daemon in
// /var/db/tidegate/traffic/, one root-only file a day, for `retentionDays`.
//
// WATCH OUT: this is a browsing history. It stays on this Mac, readable by
// root and handed only to the pinned menu app (Control.swift).
// GOTCHA: only traffic while Tidegate is on is seen; when it is off pf logs
// nothing. The report says so rather than look complete.

import Foundation

/// How the traffic record and the report are written as JSON, by the root
/// service and read by the menu app and the command line. One definition:
/// if the two sides ever disagreed, the menu could not read the service.
public enum ReportJSON {
    /// Dates as seconds since 1970: compact, and exact.
    public static func encoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}

/// A program, as the report names it.
public struct ProgramLabel: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case apple, developer, unvouched }

    /// What a person would call it: the app's or executable's name.
    public let name: String
    /// The executable's path; "" if it could not be read.
    public let path: String
    public let kind: Kind
    /// Apple: the code identifier. Developer: the team. Unvouched: the
    /// code's own claim, which proves nothing.
    public let signedBy: String
    /// Launched from an app you use (a Terminal download, a build).
    public let startedByUser: Bool
    /// General tools only (`Rules.isGeneralTool`): the script it ran
    /// and what started it, so the report can name the culprit, not just
    /// `curl` (docs/09 A9). Never other arguments: those can hold passwords.
    public var runBy: String? = nil

    public init(name: String, path: String, kind: Kind, signedBy: String, startedByUser: Bool,
                runBy: String? = nil) {
        self.name = name
        self.path = path
        self.kind = kind
        self.signedBy = signedBy
        self.startedByUser = startedByUser
        self.runBy = runBy
    }

    public init(program: Program, path: String) {
        let kind: Kind
        let signedBy: String
        switch program.signer {
        case .apple(let identifier): (kind, signedBy) = (.apple, identifier)
        case .developer(let team, _): (kind, signedBy) = (.developer, team)
        case .unvouched(let identifier): (kind, signedBy) = (.unvouched, identifier)
        }
        let name = Self.displayName(path: path, fallback: signedBy)
        self.init(name: name, path: path, kind: kind, signedBy: signedBy,
                  startedByUser: program.startedByUser)
    }

    /// One program, across runs: the same file signed the same way.
    public var key: String { "\(kind.rawValue)|\(signedBy)|\(path)" }

    /// "Slack" for /Applications/Slack.app/Contents/MacOS/Slack; the file
    /// name for anything outside a bundle.
    static func displayName(path: String, fallback: String) -> String {
        let parts = path.split(separator: "/")
        if let app = parts.last(where: { $0.hasSuffix(".app") }) { return String(app.dropLast(4)) }
        return parts.last.map(String.init) ?? fallback
    }
}

/// Connections that share everything but their time and local port.
public struct TrafficEntry: Codable, Equatable, Sendable {
    public enum Direction: String, Codable, Sendable { case outbound, inbound }

    public let direction: Direction
    /// pf let it through (false: the gate refused it).
    public let allowed: Bool
    /// nil for incoming, and for a program that was gone before it could be
    /// identified (a short connection, a one-second scan later).
    public let program: ProgramLabel?
    public let remote: String
    public let port: Int
    public let transport: String
    public let whileAway: Bool
    /// The far end shares this Mac's IPv6 network (/64): a neighbour with a
    /// global address. nil in records from before 2026-12-15.
    public var onLink: Bool? = nil
    public internal(set) var count: Int
    public internal(set) var first: Date
    public internal(set) var last: Date

    var key: String {
        [direction.rawValue, allowed ? "1" : "0", owner, transport, remote, String(port),
         whileAway ? "away" : "here"].joined(separator: " ")
    }

    /// The program, and whether you started it this time: a binary you ran
    /// once from Terminal must not lend that label to the same binary
    /// running later from a LaunchAgent (review, 2026-12-15).
    var owner: String {
        guard let program else { return "-" }
        // The same tool run by two scripts is two entries: each is evidence.
        return program.key + (program.runBy.map { " by \($0)" } ?? "")
            + (program.startedByUser ? " you" : " background")
    }

    /// Where an entry's servers go once its program has too many to list.
    public static let otherServers = "other servers"
}

/// A name some program asked the system resolver about.
public struct NameLookup: Codable, Equatable, Sendable {
    public internal(set) var count: Int
    public internal(set) var first: Date
    public internal(set) var last: Date
}

public struct TrafficDay: Codable, Equatable, Sendable {
    /// Local calendar day, yyyy-MM-dd.
    public let day: String
    public internal(set) var entries: [String: TrafficEntry] = [:]
    public internal(set) var lookups: [String: NameLookup] = [:]
    /// Time Tidegate was on, and of that, closed (away) and open.
    public internal(set) var secondsOn: Double = 0
    public internal(set) var secondsClosed: Double = 0
    /// Connections not kept at all: lost in a flood before they could be
    /// recorded, or past every cap below. Nonzero: the report is incomplete,
    /// and says so as a finding worth a look.
    public internal(set) var notRecorded: Int = 0
    /// Names past the lookup cap: the names table is incomplete.
    public internal(set) var lookupsNotRecorded: Int = 0
    /// Connections whose first try the gate dropped and whose retry it let
    /// through (opened on demand, away or in Strict). Waits, not refusals.
    public internal(set) var waited: Int = 0
    /// Entries per program (TrafficEntry.owner), for the per-program cap.
    public internal(set) var entriesPerOwner: [String: Int] = [:]

    /// Caps, so a flood (a port scan, a runaway program) cannot fill the
    /// disk or slow the daemon. 20,000 distinct entries is several times a
    /// heavy day of browsing (measure in the VM, docs/09).
    public static let maximumEntries = 20_000
    public static let maximumLookups = 10_000
    /// One program's share. Past it, its new servers fold into one "other
    /// servers" entry, so a flood from one program cannot crowd out the rest
    /// of the day (one did, in review: everything after it went unrecorded).
    public static let maximumPerOwner = 4_000
    /// Room for those fold-in entries beyond the cap: a few per program.
    static let foldRoom = 2_000

    public init(day: String) { self.day = day }

    mutating func add(_ entry: TrafficEntry) {
        if merge(entry, into: entry.key) { return }
        let owned = entriesPerOwner[entry.owner, default: 0]
        if owned < Self.maximumPerOwner && entries.count < Self.maximumEntries {
            entries[entry.key] = entry
            entriesPerOwner[entry.owner] = owned + 1
            return
        }
        let folded = TrafficEntry(
            direction: entry.direction, allowed: entry.allowed, program: entry.program,
            remote: TrafficEntry.otherServers, port: 0, transport: entry.transport,
            whileAway: entry.whileAway, count: entry.count, first: entry.first, last: entry.last
        )
        if merge(folded, into: folded.key) { return }
        if entries.count < Self.maximumEntries + Self.foldRoom {
            entries[folded.key] = folded
        } else {
            notRecorded += entry.count
        }
    }

    /// Add to an existing entry; false if there is none.
    private mutating func merge(_ entry: TrafficEntry, into key: String) -> Bool {
        guard var existing = entries[key] else { return false }
        existing.count += entry.count
        existing.first = min(existing.first, entry.first)
        existing.last = max(existing.last, entry.last)
        entries[key] = existing
        return true
    }

    mutating func addLookup(_ name: String, at time: Date) {
        if var existing = lookups[name] {
            existing.count += 1
            existing.last = max(existing.last, time)
            lookups[name] = existing
        } else if lookups.count < Self.maximumLookups {
            lookups[name] = NameLookup(count: 1, first: time, last: time)
        } else {
            lookupsNotRecorded += 1
        }
    }
}

/// Keeps today's TrafficDay, saves it now and then, and starts a new one at
/// midnight. Thread-safe: the pflog reader and the gate timer both call in.
public final class TrafficRecorder: @unchecked Sendable {
    /// Days kept on disk. Two weeks: enough to tell a new program from a
    /// usual one, short enough that the history is not a liability.
    public static let retentionDays = 14
    /// How often today's file is rewritten. A crash loses at most this much.
    public static let saveEverySeconds = 60.0
    /// A gap longer than this between time reports is the Mac asleep, which
    /// is not time on.
    static let longestTick = 5.0

    private let directory: String
    private let calendar: Calendar
    private let lock = NSLock()
    private var today: TrafficDay
    private var lastTick: Date?
    private var lastSave: Date

    /// `autoupdatingCurrent`: a time-zone change moves midnight with it,
    /// as it does for the menu app asking for "today".
    public init(directory: String = InstallPaths.trafficDirectory, now: Date = Date(),
                calendar: Calendar = .autoupdatingCurrent) {
        self.directory = directory
        self.calendar = calendar
        let day = Self.dayName(now, calendar: calendar)
        // A restart carries on with the day so far, rather than start over.
        today = Self.load(day: day, directory: directory) ?? TrafficDay(day: day)
        lastSave = now
    }

    /// One logged connection. `program` is nil for incoming, or when the
    /// owner could not be found.
    public func add(_ record: PflogRecord, program: ProgramLabel?, away: Bool, at time: Date) {
        let entry = TrafficEntry(
            direction: record.direction == .outbound ? .outbound : .inbound,
            allowed: record.action == .pass,
            program: record.direction == .outbound ? program : nil,
            remote: record.remoteAddress,
            // Incoming: the port knocked on here. Outgoing: the service asked for.
            port: record.direction == .outbound ? record.remotePort : record.localPort,
            transport: record.transport == .tcp ? "tcp" : "udp",
            whileAway: away,
            onLink: Destination.sameIPv6Network(record.remoteAddress, record.localAddress) ? true : nil,
            count: 1, first: time, last: time
        )
        lock.lock()
        rollOver(at: time)
        today.add(entry)
        if let name = record.dnsQuestion, record.direction == .outbound { today.addLookup(name, at: time) }
        lock.unlock()
    }

    /// One connection that waited for the gate and was then let through.
    public func addWaited(at time: Date) {
        lock.lock()
        rollOver(at: time)
        today.waited += 1
        lock.unlock()
    }

    /// Records the flood the reader could not keep up with.
    public func lost(_ count: Int, at time: Date) {
        guard count > 0 else { return }
        lock.lock()
        rollOver(at: time)
        today.notRecorded += count
        lock.unlock()
    }

    /// Called by the gate's timer: time on, and time closed.
    public func tick(enabled: Bool, open: Bool, at time: Date) {
        lock.lock()
        defer { lock.unlock() }
        rollOver(at: time)
        if let lastTick, enabled {
            let elapsed = time.timeIntervalSince(lastTick)
            if elapsed > 0, elapsed < Self.longestTick {
                today.secondsOn += elapsed
                if !open { today.secondsClosed += elapsed }
            }
        }
        lastTick = time
        guard time.timeIntervalSince(lastSave) >= Self.saveEverySeconds || time < lastSave else { return }
        lastSave = time
        // Encoded outside the lock: a full day is megabytes and takes a good
        // fraction of a second, which must not hold up the pflog reader.
        let snapshot = today
        lock.unlock()
        write(snapshot)
        lock.lock()
    }

    public var current: TrafficDay { lock.lock(); defer { lock.unlock() }; return today }

    public func save() { lock.lock(); saveLocked(); lock.unlock() }

    /// A saved day, or nil if there is none (or it is damaged).
    public static func load(day: String, directory: String = InstallPaths.trafficDirectory) -> TrafficDay? {
        guard let data = FileManager.default.contents(atPath: path(day: day, directory: directory)) else {
            return nil
        }
        return try? ReportJSON.decoder().decode(TrafficDay.self, from: data)
    }

    /// Program keys seen on an earlier day, for "new program". Cached by the
    /// file's size and date: past days do not change, and decoding two weeks
    /// of full days on every request took seconds (review, 2026-12-15).
    public static func programKeys(day: String, directory: String = InstallPaths.trafficDirectory)
        -> Set<String>? {
        let path = path(day: day, directory: directory)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let stamp = "\(attributes[.size] ?? 0) \((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        keyCache.lock.lock()
        if let cached = keyCache.days[path], cached.stamp == stamp {
            keyCache.lock.unlock()
            return cached.keys
        }
        keyCache.lock.unlock()
        guard let day = load(day: day, directory: directory) else { return nil }
        let keys = Set(day.entries.values.compactMap(\.program?.key))
        keyCache.lock.lock()
        keyCache.days[path] = (stamp, keys)
        keyCache.lock.unlock()
        return keys
    }

    /// Program keys from the kept days before `day`; nil if there are none.
    public static func programsSeen(before day: String, directory: String = InstallPaths.trafficDirectory)
        -> Set<String>? {
        let earlier = dayNames(directory: directory).filter { $0 < day }
        guard !earlier.isEmpty else { return nil }
        return earlier.reduce(into: Set<String>()) { seen, name in
            seen.formUnion(programKeys(day: name, directory: directory) ?? [])
        }
    }

    private static func dayNames(directory: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5) )}
            .filter(AuditReport.isDayName)
    }

    private final class KeyCache: @unchecked Sendable {
        let lock = NSLock()
        var days: [String: (stamp: String, keys: Set<String>)] = [:]
    }
    private static let keyCache = KeyCache()

    public static func dayName(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func path(day: String, directory: String) -> String { "\(directory)/\(day).json" }

    private func rollOver(at time: Date) {
        let day = Self.dayName(time, calendar: calendar)
        guard day != today.day else { return }
        saveLocked()
        today = Self.load(day: day, directory: directory) ?? TrafficDay(day: day)
        prune(keepingFrom: day)
    }

    private func saveLocked() { write(today) }

    private func write(_ day: TrafficDay) {
        do {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let text = String(decoding: try ReportJSON.encoder().encode(day), as: UTF8.self)
            // 0600: a browsing history, for root (and through it, the menu).
            try AtomicFile.write(text, to: Self.path(day: day.day, directory: directory), mode: 0o600)
        } catch {
            // The report will show the gap; enforcement does not depend on it.
        }
    }

    /// Delete days older than the retention window.
    private func prune(keepingFrom day: String) {
        guard let todayDate = Self.date(of: day, calendar: calendar),
              let oldest = calendar.date(byAdding: .day, value: -Self.retentionDays, to: todayDate)
        else { return }
        let cutoff = Self.dayName(oldest, calendar: calendar)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        for name in names where name.hasSuffix(".json") && String(name.dropLast(5)) < cutoff {
            try? FileManager.default.removeItem(atPath: "\(directory)/\(name)")
        }
    }

    static func date(of day: String, calendar: Calendar) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}

/// From pf's log to the recorder: queues records as the reader hears them,
/// then once a second finds their programs with one socket scan and
/// records them. The reader thread never waits on a scan.
public final class TrafficCollector: @unchecked Sendable {
    /// Records waiting for the next pass. A flood past this is counted as
    /// not recorded rather than grow memory. A second of heavy browsing is
    /// a few hundred connections.
    public static let capacity = 4096
    /// How long a pid's identity is reused. Checking a signature costs
    /// milliseconds; a busy browser opens hundreds of connections a minute.
    /// GOTCHA: a pid reused within this window is reported under the old
    /// program's name. Rare, and it only mislabels a report line.
    public static let identityCacheSeconds = 30.0
    /// A dropped first try is held this long for its retry to pass. The
    /// kernel retries after about 1 s, then 3 s, then 7 s; a pass in time
    /// makes it one connection that waited, not a refusal (away, Strict).
    public static let waitSeconds = 10.0
    /// How long the gate's openings are remembered: past the wait above, so
    /// a held drop can still be matched to its opening when it expires.
    public static let openedMemorySeconds = 60.0

    public struct Pending: Sendable {
        let record: PflogRecord
        let away: Bool
        let time: Date
    }

    /// One connection: its retries share the local port and the far end.
    struct Flow: Hashable {
        let transport: SocketEntry.Transport
        let localPort: Int
        let remote: String
        let remotePort: Int

        init(_ record: PflogRecord) {
            transport = record.transport
            localPort = record.localPort
            remote = record.remoteAddress
            remotePort = record.remotePort
        }

        init(_ attempt: BlockedAttempt) {
            transport = attempt.transport
            localPort = attempt.localPort
            remote = attempt.remoteAddress
            remotePort = attempt.remotePort
        }
    }

    private let recorder: TrafficRecorder
    private let lock = NSLock()
    private var pending: [Pending] = []
    /// Debugging A10 only: told who each drop, pass and refusal was
    /// labelled as. nil (the normal case) costs nothing.
    public var trace: (@Sendable (String) -> Void)?
    private var lost = 0
    private var identities: [pid_t: (label: ProgramLabel?, at: Date)] = [:]
    /// Dropped first tries waiting to see whether their retry passes. Only
    /// flush() touches it, on one queue.
    private var dropped: [Flow: (item: Pending, program: ProgramLabel?)] = [:]
    /// Attempts the gate let through, and when. Written on the gate's
    /// queue, under the lock.
    private var opened: [Flow: Date] = [:]

    public init(recorder: TrafficRecorder) { self.recorder = recorder }

    /// What the gate decided: each attempt it let through. One whose retry
    /// never comes was given up by its program, not refused: curl tries
    /// IPv4 and IPv6 at once and drops the slower (docs/09, A10).
    public func gateOpened(_ outcomes: [AwayOpener.Outcome], at time: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        for outcome in outcomes where outcome.verdict?.allowed == true {
            opened[Flow(outcome.attempt)] = time
        }
    }

    /// Packets the kernel dropped before we could read them.
    public func lost(_ count: Int) {
        lock.lock(); lost += count; lock.unlock()
    }

    /// Called on the reader's thread for every logged packet.
    public func add(_ record: PflogRecord, away: Bool, at time: Date = Date()) {
        // Only a connection's first packet is a connection: retries of a
        // refused SYN are, and a reply that pf logged is not.
        guard record.opensConnection else { return }
        lock.lock(); defer { lock.unlock() }
        if pending.count < Self.capacity {
            pending.append(Pending(record: record, away: away, time: time))
        } else {
            lost += 1
        }
    }

    /// Record everything queued. `scan` and `identify` are injected so tests
    /// need no root.
    public func flush(
        now: Date = Date(),
        scan: () -> [SocketEntry] = SocketScanner.all,
        identify: (pid_t) -> ProgramLabel?
    ) {
        lock.lock()
        let batch = pending
        let lostCount = lost
        pending = []
        lost = 0
        lock.unlock()
        recorder.lost(lostCount, at: now)

        let needsOwners = batch.contains { $0.record.direction == .outbound }
        let sockets = needsOwners ? scan() : []
        for item in batch {
            let record = item.record
            guard record.direction == .outbound else {
                recorder.add(record, program: nil, away: item.away, at: item.time)
                continue
            }
            let flow = Flow(record)
            if record.action == .drop {
                // A retry of a drop already held is the same connection.
                guard dropped[flow] == nil else { continue }
                let program = owner(of: record, in: sockets, now: now, identify: identify)
                trace?("TRAFFIC drop " + Self.describe(flow, record, sockets, program))
                if dropped.count < Self.capacity {
                    dropped[flow] = (item, program)
                } else {
                    recorder.add(record, program: program, away: item.away, at: item.time)
                }
                continue
            }
            let waited = dropped.removeValue(forKey: flow) != nil
            if waited { recorder.addWaited(at: item.time) }
            let program = owner(of: record, in: sockets, now: now, identify: identify)
            trace?("TRAFFIC pass (\(waited ? "matched a held drop" : "no held drop")) "
                   + Self.describe(flow, record, sockets, program))
            recorder.add(record, program: program, away: item.away, at: item.time)
        }
        lock.lock()
        let openedByGate = opened
        opened = opened.filter { now.secondsForExpiry(since: $0.value) < Self.openedMemorySeconds }
        lock.unlock()
        // Drops whose retry never passed are refusals, unless the gate let
        // them through and the program simply never used the opening.
        for (flow, held) in dropped where now.secondsForExpiry(since: held.item.time) >= Self.waitSeconds {
            dropped[flow] = nil
            if openedByGate[flow] != nil {
                trace?("TRAFFIC abandoned (opened, never used) "
                       + "\(flow.transport) :\(flow.localPort) -> \(flow.remote):\(flow.remotePort)")
                continue
            }
            trace?("TRAFFIC refused (no pass in \(Int(Self.waitSeconds)) s) "
                   + "\(flow.transport) :\(flow.localPort) -> \(flow.remote):\(flow.remotePort) "
                   + "label=\(Self.describe(held.program))")
            recorder.add(held.item.record, program: held.program,
                         away: held.item.away, at: held.item.time)
        }
        lock.lock()
        identities = identities.filter { now.secondsForExpiry(since: $0.value.at) < Self.identityCacheSeconds }
        lock.unlock()
    }

    private static func describe(_ flow: Flow, _ record: PflogRecord, _ sockets: [SocketEntry],
                                 _ program: ProgramLabel?) -> String {
        let pid = SocketScanner.owner(transport: flow.transport, localPort: flow.localPort,
                                      remoteAddress: flow.remote, remotePort: flow.remotePort, in: sockets)
        return "\(flow.transport) :\(flow.localPort) -> \(flow.remote):\(flow.remotePort) "
            + "anchor=\(record.ruleset) pid=\(pid.map(String.init) ?? "none") label=\(describe(program))"
    }

    private static func describe(_ program: ProgramLabel?) -> String {
        guard let program else { return "none" }
        return "\(program.name)[\(program.startedByUser ? "you" : "background")]"
            + (program.runBy.map { " runBy=\($0)" } ?? "")
    }

    private func owner(of record: PflogRecord, in sockets: [SocketEntry], now: Date,
                       identify: (pid_t) -> ProgramLabel?) -> ProgramLabel? {
        guard let pid = SocketScanner.owner(
            transport: record.transport, localPort: record.localPort,
            remoteAddress: record.remoteAddress, remotePort: record.remotePort, in: sockets
        ) else { return nil }
        return cachedIdentity(pid, now: now, identify: identify)
    }

    private func cachedIdentity(_ pid: pid_t, now: Date, identify: (pid_t) -> ProgramLabel?) -> ProgramLabel? {
        lock.lock()
        if let cached = identities[pid], now.secondsForExpiry(since: cached.at) < Self.identityCacheSeconds {
            lock.unlock()
            return cached.label
        }
        lock.unlock()
        let label = identify(pid)
        lock.lock(); identities[pid] = (label, now); lock.unlock()
        return label
    }
}

public extension ProgramLabel {
    /// Who a running process is, for the report: its signer, path, and
    /// whether you started it (the same test the gate uses).
    /// `awaySince` as the gate passes it, so "started by you" in the report
    /// means what the gate decided by (in the VM, 2026-12-15, the report
    /// said "yes" for a download the gate had refused as started after).
    static func of(pid: pid_t, knownApps: Set<String>, awaySince: Date? = nil) -> ProgramLabel? {
        guard let program = ProcessAttribution.program(pid: pid, knownApps: knownApps, awaySince: awaySince)
        else { return nil }
        var label = ProgramLabel(program: program, path: ProcessFacts.path(of: pid) ?? "")
        if Rules.isGeneralTool(label) {
            label.runBy = runBy(pid: pid)
        }
        return label
    }

    /// Shells and interpreters: their first plain argument is the script.
    static let interpreters: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "tcsh", "csh", "fish", "python", "python3", "Python",
        "perl", "ruby", "osascript", "node", "php", "tclsh", "expect", "swift",
    ]

    /// "running /tmp/x.py, started by bash (/Users/a/Library/.x/run.sh)".
    static func runBy(
        pid: pid_t,
        arguments: (pid_t) -> [String]? = ProcessFacts.arguments(of:),
        parent: (pid_t) -> pid_t? = ProcessFacts.parent(of:),
        path: (pid_t) -> String? = ProcessFacts.path(of:)
    ) -> String? {
        var parts: [String] = []
        if let script = script(pid, arguments: arguments, path: path) { parts.append("running \(script)") }
        if let parentPID = parent(pid), parentPID > 0 {
            let name = parentPID == 1 ? "launchd (a background job)"
                : path(parentPID).map { displayName(path: $0, fallback: "pid \(parentPID)") } ?? "pid \(parentPID)"
            let parentScript = parentPID == 1 ? nil : script(parentPID, arguments: arguments, path: path)
            parts.append("started by \(name)" + (parentScript.map { " (\($0))" } ?? ""))
            // A launchd job that runs `sh -c '… curl …'` is the usual shape
            // of a background job, malware's included; naming only the shell
            // would hide the part that matters (docs/09, A9). A shell you
            // opened in Terminal has Terminal or login above it, not launchd.
            if parentPID != 1, parent(parentPID) == 1 {
                parts.append("which launchd started (a background job)")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// The script an interpreter runs: its first argument that is not an
    /// option. "inline code" when an option group holds `c` or `e` (`-c`,
    /// `-lc`, `-e`): what follows is the code itself, and may hold a
    /// password, so it is never recorded.
    ///
    /// GOTCHA: a command line is the program's own claim; malware can name
    /// any script. Evidence to look at, never proof.
    static func script(_ pid: pid_t, arguments: (pid_t) -> [String]?, path: (pid_t) -> String?) -> String? {
        guard let executable = path(pid),
              interpreters.contains(displayName(path: executable, fallback: "")),
              let argv = arguments(pid) else { return nil }
        for argument in argv.dropFirst() {
            let isShortOptions = argument.hasPrefix("-") && !argument.hasPrefix("--")
            if isShortOptions && argument.dropFirst().contains(where: { $0 == "c" || $0 == "e" }) {
                return "inline code"
            }
            if !argument.hasPrefix("-") { return argument }
        }
        return nil
    }
}

public extension AuditReport {
    /// A strict yyyy-MM-dd: the day names a file, so nothing else may pass.
    static func isDayName(_ text: String) -> Bool {
        let digits = text.split(separator: "-", omittingEmptySubsequences: false)
        return text.count == 10 && digits.map(\.count) == [4, 2, 2]
            && digits.allSatisfy { $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }

    /// The report for one day: today's from the live recorder, earlier days
    /// from disk. nil when the day is malformed or nothing was kept.
    static func forDay(_ day: String, recorder: TrafficRecorder,
                       directory: String = InstallPaths.trafficDirectory) -> AuditReport? {
        guard isDayName(day) else { return nil }
        let current = recorder.current
        let record = day == current.day ? current : TrafficRecorder.load(day: day, directory: directory)
        guard let record else { return nil }
        return build(record, seenBefore: TrafficRecorder.programsSeen(before: day, directory: directory))
    }
}
