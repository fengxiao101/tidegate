// ConformanceTests — holds this Swift core to the same answers as the Python
// tidegate, by running the same shared/conformance fixtures.
//
// A failure here means the Mac and the box would disagree about whether the
// owner is blocked. That is worse than either being wrong on its own: the
// schedule looks enforced on one device and isn't on the other.

import XCTest
@testable import TidegateCore

final class ScheduleConformanceTests: XCTestCase {
    func testEveryCaseMatchesTheContract() throws {
        let fixture = try Fixtures.load("schedule-cases.json")
        let rawPolicies = try XCTUnwrap(fixture["policies"] as? [String: [String: Any]])
        let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]])

        var policies: [String: Policy] = [:]
        for (name, document) in rawPolicies {
            policies[name] = try Policy.parse(document)
        }

        var failures: [String] = []
        var checked = 0

        for testCase in cases {
            let name = testCase["name"] as? String ?? "(unnamed)"
            let policyName = try XCTUnwrap(testCase["policy"] as? String)
            let policy = try XCTUnwrap(
                policies[policyName], "case '\(name)' names unknown policy '\(policyName)'"
            )
            let moment = try policy.localMoment(
                at: try Fixtures.instant(try XCTUnwrap(testCase["at"] as? String))
            )
            let expectations = try XCTUnwrap(testCase["expect"] as? [String: String])

            func note() -> String {
                (testCase["why"] as? String).map { "\n      (\($0))" } ?? ""
            }

            for (client, expected) in expectations {
                let actual = policy.effectiveMode(for: client, at: moment).rawValue
                checked += 1
                if actual != expected {
                    failures.append(
                        "'\(name)' / \(client): expected \(expected), got \(actual)"
                        + note()
                    )
                }
            }

            // Optional second question per case: when does that mode change?
            // The mode alone cannot catch an arithmetic error that only shows
            // up in the distance to the next boundary — which is what the
            // daemon sleeps on and what the UI counts down.
            let countdowns = testCase["expect_minutes_until_change"] as? [String: Any] ?? [:]
            for (client, raw) in countdowns {
                // A fixture value that is neither a number nor null would read
                // as "no change scheduled" and quietly assert the opposite of
                // what was written.
                let expected: Int?
                if raw is NSNull {
                    expected = nil
                } else if let minutes = raw as? Int {
                    expected = minutes
                } else {
                    failures.append("'\(name)' / \(client): "
                        + "expect_minutes_until_change is neither a number nor null")
                    continue
                }
                let actual = try policy.minutesUntilModeChange(
                    for: client, at: moment.instant
                )
                checked += 1
                if actual != expected {
                    failures.append(
                        "'\(name)' / \(client) / minutes until change: expected "
                        + "\(expected.map(String.init) ?? "none"), got "
                        + "\(actual.map(String.init) ?? "none")" + note()
                    )
                }
            }
        }

        XCTAssertEqual(
            failures.count, 0,
            "\n\(failures.count) of \(checked) conformance assertions failed:\n  "
            + failures.joined(separator: "\n  ")
        )
        XCTAssertGreaterThan(checked, 0, "the fixture asserted nothing")
    }
}

final class PolicyErrorConformanceTests: XCTestCase {
    func testEveryInvalidPolicyIsRejected() throws {
        let fixture = try Fixtures.load("policy-errors.json")
        let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]])

        var problems: [String] = []
        for testCase in cases {
            let name = testCase["name"] as? String ?? "(unnamed)"
            let document = try XCTUnwrap(testCase["policy"] as? [String: Any])
            let mentions = try XCTUnwrap(testCase["mentions"] as? String)

            do {
                _ = try Policy.parse(document)
                problems.append("'\(name)' was accepted but must be rejected")
            } catch let error as PolicyError {
                // A rejection that doesn't name the offending field costs the
                // owner more than it saves.
                if !error.description.contains(mentions) {
                    problems.append(
                        "'\(name)': message '\(error.description)' "
                        + "does not mention '\(mentions)'"
                    )
                }
            }
        }
        XCTAssertEqual(problems.count, 0, "\n  " + problems.joined(separator: "\n  "))
        XCTAssertGreaterThan(cases.count, 0, "the fixture asserted nothing")
    }
}

/// Policies that validate but probably aren't meant. This layer's validate
/// once warned about less than the box's; the shared fixture keeps them equal.
final class PolicyWarningConformanceTests: XCTestCase {
    func testEachLayerWarnsAboutTheSameThings() throws {
        let fixture = try Fixtures.load("policy-warnings.json")
        let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]])

        var problems: [String] = []
        for testCase in cases {
            let name = testCase["name"] as? String ?? "(unnamed)"
            let document = try XCTUnwrap(testCase["policy"] as? [String: Any])
            let expected = try XCTUnwrap(testCase["warns_about"] as? [String])
            let warnings = try Policy.parse(document).warnings
            let text = warnings.joined(separator: " | ")
            if expected.isEmpty && !warnings.isEmpty {
                problems.append("'\(name)': unexpected warning(s): \(text)")
            }
            for needle in expected where !text.contains(needle) {
                problems.append("'\(name)': no warning mentions '\(needle)' ('\(text)')")
            }
        }
        XCTAssertEqual(problems.count, 0, "\n  " + problems.joined(separator: "\n  "))
        XCTAssertGreaterThan(cases.count, 0, "the fixture asserted nothing")
    }
}

/// Is a new policy at least as strict as the old, everywhere? The install
/// gates let a tightening through during a block on that answer, so the two
/// layers must give the same one.
final class StrictnessConformanceTests: XCTestCase {
    func testEachCaseMatchesTheContract() throws {
        let fixture = try Fixtures.load("strictness-cases.json")
        let old = try Policy.parse(try XCTUnwrap(fixture["old"] as? [String: Any]))
        let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]])
        var problems: [String] = []
        for testCase in cases {
            let name = testCase["name"] as? String ?? "(unnamed)"
            let new = try Policy.parse(try XCTUnwrap(testCase["new"] as? [String: Any]))
            let stricter = try XCTUnwrap(testCase["stricter"] as? Bool)
            let mentions = try XCTUnwrap(testCase["mentions"] as? [String])
            let found = Strictness.loosenings(from: old, to: new)
            if stricter && !found.isEmpty { problems.append("'\(name)': called looser: \(found)") }
            if !stricter && found.isEmpty { problems.append("'\(name)': called stricter") }
            for needle in mentions where !found.contains(where: { $0.contains(needle) }) {
                problems.append("'\(name)': nothing mentions '\(needle)' in \(found)")
            }
        }
        XCTAssertEqual(problems.count, 0, "\n  " + problems.joined(separator: "\n  "))
        XCTAssertGreaterThan(cases.count, 0, "the fixture asserted nothing")
    }
}
