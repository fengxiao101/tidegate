// Presence — is someone using this Mac right now? The gate opens on it
// (GateController), and Strict uses it for "the app you are using"
// (docs/08 §6.1, §6.5).
//
// "Present" must include attending without touching anything, such as
// watching a video, being on a call or listening to music. Otherwise the gate
// would close on someone mid-film, which the product forbids.
//
// GOTCHA: apps hold sleep assertions for no reason (an Electron app holds one
// called "Electron" all day), so only DISPLAY-sleep assertions and audio
// actually playing count. Measured on this Mac with `pmset -g assertions`,
// 2026-12-14.

import Foundation
import IOKit
import IOKit.pwr_mgt

/// One power assertion, reduced to what the rule needs.
public struct Assertion: Sendable {
    public let type: String
    /// Who holds it. nil when the holder could not be identified.
    public let holder: Signer?
    /// e.g. ["audio-out", "BuiltInSpeakerDevice"] for coreaudiod.
    public let resources: [String]

    public init(type: String, holder: Signer?, resources: [String] = []) {
        self.type = type
        self.holder = holder
        self.resources = resources
    }
}

public enum PresenceRule {
    /// 5 min: long enough that reading a page is not "away", short enough
    /// that a Mac left alone closes soon. A setting later (docs/08 §6.1).
    public static let idleTimeoutSeconds = 300.0

    /// Assertion types apps take to keep the screen on: video, calls,
    /// presentations. Both spellings are in use (Chrome uses the old one).
    static let displaySleepTypes: Set<String> = [
        "PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion",
    ]

    /// Signed tools anyone can run to hold an assertion forever. They must
    /// not hold the gate open on their own.
    static let assertionTools: Set<String> = [
        "com.apple.caffeinate", "com.apple.pmset",
    ]

    public static func presence(
        idleSeconds: Double,
        attention: Bool,
        screenLocked: Bool,
        idleTimeout: Double = idleTimeoutSeconds
    ) -> Presence {
        if screenLocked { return .away }
        if attention || idleSeconds < idleTimeout { return .present }
        return .away
    }

    /// Someone is watching or listening: a vouched app keeps the display on,
    /// or audio is playing out.
    ///
    /// BYPASS: malware that plays silent audio, or a signed app it controls
    /// that holds a display assertion, keeps the gate open while you are
    /// away, until the display sleeps or the screen locks. Counted only while
    /// the menu app reports, since only it sees the display sleep (docs/09,
    /// G4, G18).
    public static func attention(_ assertions: [Assertion]) -> Bool {
        assertions.contains { assertion in
            if assertion.resources.contains("audio-out") { return true }
            guard displaySleepTypes.contains(assertion.type),
                  let holder = assertion.holder, holder.isVouched else { return false }
            if case .apple(let identifier) = holder, assertionTools.contains(identifier) {
                return false
            }
            return true
        }
    }
}

/// Reads the live signals. Works as root outside any login session
/// (checked with `ioreg` and `IOPMCopyAssertionsByProcess`, no sudo needed).
public enum PresenceSensor {
    /// Whether the console session's screen is locked, from the window
    /// server's own record in the I/O Registry (IOConsoleUsers), which root
    /// can read. The key is present only while locked.
    /// GOTCHA: not documented API, though long-stable (docs/01 §22). Missing
    /// reads as "not locked", and the menu app's report still applies.
    public static func screenLocked() -> Bool {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        guard let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString,
                                                          kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [[String: Any]] else { return false }
        return users.contains { user in
            (user["kCGSSessionOnConsoleKey"] as? Bool ?? false)
                && (user["CGSSessionScreenIsLocked"] as? Bool ?? false)
        }
    }

    /// Seconds since the last keyboard, mouse or trackpad input, or nil if
    /// IOKit would not say (treated as away by callers: fail closed).
    public static func idleSeconds() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(
            service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? NSNumber else { return nil }
        return value.doubleValue / 1_000_000_000  // nanoseconds
    }

    public static func assertions(signer: (pid_t) -> Signer? = CodeIdentity.signer(pid:))
        -> [Assertion] {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let byProcess = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else {
            return []
        }
        return byProcess.flatMap { pid, list in
            list.map { entry in
                Assertion(
                    type: entry["AssertType"] as? String ?? "",
                    holder: signer(pid_t(pid.int32Value)),
                    resources: (entry["ResourcesUsed"] as? [String]) ?? []
                )
            }
        }
    }
}
