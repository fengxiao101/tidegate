// The commitment layer, step by step, from shared/conformance/lock-cases.json.
//
// The same file drives box/tests/test_conformance.py. Every step
// supplies its own monotonic reading, so nothing here waits and nothing
// depends on which platform's monotonic clock is underneath — the box's stops
// during suspend and this one does not, deliberately (Lock.swift).

import XCTest
@testable import TidegateCore

final class LockConformanceTests: XCTestCase {
    private func act(
        _ action: String,
        _ state: LockState,
        _ settings: LockSettings,
        _ instant: Instant,
        _ scope: Set<String>?,
        _ restricted: Set<String>?
    ) throws -> LockState {
        switch action {
        case "request":
            return try Lock.beginRequest(state, settings: settings, at: instant, scope: scope,
                                         restricted: restricted)
        case "confirm":
            return try Lock.confirmRequest(state, settings: settings, at: instant)
        case "cancel":
            return try Lock.cancelRequest(state, at: instant)
        case "emergency":
            return try Lock.spendEmergency(
                state, settings: settings, at: instant, scope: scope
            )
        default:
            throw LockError("unknown action '\(action)' in the fixture")
        }
    }

    private func settings(from raw: [String: Any]) -> LockSettings {
        var settings = LockSettings()
        settings.unlockDelayMinutes = raw["unlock_delay_minutes"] as? Int ?? 15
        settings.confirmWindowMinutes = raw["confirm_window_minutes"] as? Int ?? 5
        settings.unlockDurationMinutes = raw["unlock_duration_minutes"] as? Int ?? 30
        settings.emergencyAllowance = raw["emergency_allowance"] as? Int ?? 5
        return settings
    }

    /// One reading per assertion key. Returned as a string so a mismatch
    /// prints what it actually was rather than an opaque type.
    private func read(
        _ key: String, _ state: LockState, _ instant: Instant, _ clients: Set<String>
    ) throws -> String {
        switch key {
        case "expect_phase":
            return Lock.phase(of: state, at: instant).rawValue
        case "expect_remaining_seconds":
            return Lock.remainingSeconds(state, at: instant)
                .map { String(Int($0)) } ?? "null"
        case "expect_emergencies_used":
            return String(state.emergenciesUsed)
        case "expect_emergency_grant":
            return String(Lock.isEmergencyGrant(state, at: instant))
        case "expect_granted_clients":
            return Lock.grantedClients(state, at: instant, allClients: clients)
                .sorted().joined(separator: ",")
        default:
            throw LockError("unknown assertion '\(key)' in the fixture")
        }
    }

    private func expected(_ key: String, _ value: Any) -> String {
        if value is NSNull { return "null" }
        if let list = value as? [String] { return list.sorted().joined(separator: ",") }
        if let number = value as? NSNumber {
            // JSONSerialization hands back booleans and numbers both as
            // NSNumber, and `as? Bool` matches 0 and 1 happily — so ask the
            // object what it is rather than guessing. Getting this wrong made
            // four cases compare "true" against "1".
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return String(number.boolValue)
            }
            return String(number.intValue)
        }
        return "\(value)"
    }

    func testEveryCaseMatchesTheContract() throws {
        let fixture = try Fixtures.load("lock-cases.json")
        let base = try Fixtures.instant(try XCTUnwrap(fixture["wall_base"] as? String))
        let allSettings = try XCTUnwrap(fixture["settings"] as? [String: [String: Any]])
        let clients = Set(try XCTUnwrap(fixture["clients"] as? [String]))
        let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]])

        var failures: [String] = []
        var checked = 0

        for testCase in cases {
            let name = testCase["name"] as? String ?? "(unnamed)"
            let settings = settings(
                from: try XCTUnwrap(allSettings[try XCTUnwrap(testCase["settings"] as? String)])
            )
            var state = LockState()

            for (index, step) in try XCTUnwrap(testCase["steps"] as? [[String: Any]])
                .enumerated() {
                let where_ = "'\(name)' step \(index + 1)"
                let action = step["do"] as? String
                let monotonic = try XCTUnwrap(
                    (action != nil ? step["monotonic"] : step["at"]) as? Int,
                    "\(where_): no monotonic reading"
                )
                let wallSeconds = step["wall_seconds"] as? Int ?? monotonic
                let instant = Instant.at(
                    wall: base.addingTimeInterval(Double(wallSeconds)),
                    monotonic: Double(monotonic),
                    boot: step["boot"] as? String ?? "boot-1"
                )
                // What the schedule blocks now, if the step says: a wait no
                // longer covering a block is dropped before anything else,
                // as LockKeeper.current does.
                let restricted = (step["restricted"] as? [String]).map(Set.init)
                if let restricted {
                    state = Lock.dropRequestOutsideBlock(state, restricted: restricted)
                }

                if let action {
                    checked += 1
                    let wanted = step["expect_error"] as? String
                    do {
                        // Rebinding only on success is what makes "a failed
                        // action changes nothing" true rather than asserted.
                        state = try act(
                            action, state, settings, instant, (step["scope"] as? [String]).map(Set.init),
                            restricted
                        )
                        if let wanted {
                            failures.append(
                                "\(where_): expected an error containing '\(wanted)', "
                                + "but it succeeded"
                            )
                        }
                    } catch let error as LockError {
                        if let wanted {
                            if !error.description.contains(wanted) {
                                failures.append(
                                    "\(where_): error '\(error.description)' does not "
                                    + "mention '\(wanted)'"
                                )
                            }
                        } else {
                            failures.append("\(where_): unexpected error: \(error)")
                        }
                    }
                }

                // Reconcile before reading, and keep the result: what every
                // real caller does. Reading raw stored state would report
                // idle after a reboot, because restarting the wait happens in
                // reconcile alone.
                if step.keys.contains(where: { $0.hasPrefix("expect_") }) {
                    state = Lock.reconcile(state, at: instant).state
                }

                for (key, value) in step
                where key.hasPrefix("expect_") && key != "expect_error" {
                    checked += 1
                    let actual = try read(key, state, instant, clients)
                    let wanted = expected(key, value)
                    if actual != wanted {
                        var line = "\(where_) / \(key): expected \(wanted), got \(actual)"
                        if let why = testCase["why"] as? String { line += "\n      (\(why))" }
                        failures.append(line)
                    }
                }
            }
        }

        XCTAssertEqual(
            failures.count, 0,
            "\n\(failures.count) of \(checked) lock assertions failed:\n  "
            + failures.joined(separator: "\n  ")
        )
        XCTAssertGreaterThan(checked, 50, "the fixture asserted almost nothing")
    }
}
