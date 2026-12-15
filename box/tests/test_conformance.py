# Cross-language conformance tests.
#
# shared/conformance/*.json is the contract for the policy schema. The Swift
# implementation on macOS runs the same files, so a behavioural difference
# between the two layers becomes a failing test here rather than a schedule
# that silently disagrees with itself on different devices.
#
# The fixtures are hand-written from the spec, deliberately not generated from
# this code — generating them would only prove the code agrees with itself.
#
# If a case fails, decide which side is wrong before changing either. That
# decision is the point of having the file.

import json
import unittest
from datetime import datetime, timedelta
from pathlib import Path

from tidegate import lock, schedule
from tidegate.errors import PolicyError
from tidegate.policy import LockSettings, parse

#: tests/ -> box/ -> repo root -> shared/conformance
FIXTURES = Path(__file__).resolve().parents[2] / "shared" / "conformance"


def load_fixture(name):
    return json.loads((FIXTURES / name).read_text(encoding="utf-8"))


class FixturesPresent(unittest.TestCase):
    def test_fixture_directory_is_where_we_expect(self):
        # A silently-missing fixture file would make every generated test
        # vanish and the suite still pass, which is the worst outcome.
        self.assertTrue(
            (FIXTURES / "schedule-cases.json").is_file(),
            f"conformance fixtures not found at {FIXTURES}",
        )


class ScheduleConformance(unittest.TestCase):
    """One assertion per (case, client) pair from schedule-cases.json."""

    @classmethod
    def setUpClass(cls):
        cls.fixture = load_fixture("schedule-cases.json")
        cls.policies = {
            name: parse(document)
            for name, document in cls.fixture["policies"].items()
        }

    def test_every_case_matches_the_contract(self):
        failures = []
        checked = 0
        for case in self.fixture["cases"]:
            policy = self.policies[case["policy"]]
            moment = schedule.local_now(
                policy, now=datetime.fromisoformat(case["at"].replace("Z", "+00:00"))
            )
            def note():
                return f"\n      ({case['why']})" if case.get("why") else ""

            for client, expected in case["expect"].items():
                actual = schedule.effective_mode(policy, client, moment).name.lower()
                checked += 1
                if actual != expected:
                    failures.append(
                        f"{case['name']!r} / {client}: "
                        f"expected {expected}, got {actual}" + note()
                    )

            # Optional second question per case: when does that mode change?
            # The mode alone cannot catch an arithmetic error that only shows
            # up in the distance to the next boundary — which is what the
            # daemon sleeps on and what the UI counts down.
            for client, expected in (case.get("expect_minutes_until_change") or {}).items():
                actual = schedule.minutes_until_mode_change(policy, client, moment)
                checked += 1
                if actual != expected:
                    failures.append(
                        f"{case['name']!r} / {client} / minutes until change: "
                        f"expected {expected}, got {actual}" + note()
                    )
        self.assertEqual(
            failures,
            [],
            f"\n{len(failures)} of {checked} conformance assertions failed:\n  "
            + "\n  ".join(failures),
        )

    def test_the_fixture_actually_exercises_something(self):
        # Guards against a fixture file that parses but asserts nothing.
        self.assertGreaterEqual(len(self.fixture["cases"]), 15)
        # And against the countdown field being dropped or renamed, which
        # would take those assertions with it and still pass.
        with_countdowns = [
            case for case in self.fixture["cases"]
            if case.get("expect_minutes_until_change")
        ]
        self.assertGreaterEqual(len(with_countdowns), 10)
        self.assertTrue(
            any(
                minutes is None
                for case in self.fixture["cases"]
                for minutes in (case.get("expect_minutes_until_change") or {}).values()
            ),
            "no case expects 'nothing scheduled', so that branch is untested",
        )
        modes = {
            mode
            for case in self.fixture["cases"]
            for mode in case["expect"].values()
        }
        self.assertEqual(modes, {"allow", "soft", "block_all"})

    def test_every_policy_is_referenced(self):
        # An unreferenced fixture policy is dead weight that looks like coverage.
        used = {case["policy"] for case in self.fixture["cases"]}
        self.assertEqual(set(self.policies) - used, set())


class LockConformance(unittest.TestCase):
    """The commitment layer, step by step, from shared/conformance/lock-cases.json.

    Every step supplies its own monotonic reading, so nothing here waits and
    nothing depends on which platform's monotonic clock is underneath — the
    box's stops during suspend and the Mac's does not, on purpose.
    """

    @classmethod
    def setUpClass(cls):
        cls.fixture = load_fixture("lock-cases.json")

    @staticmethod
    def act(action, state, settings, instant, scope, restricted):
        if action == "request":
            return lock.begin_request(
                state, settings, instant, scope=scope, restricted=restricted
            )
        if action == "confirm":
            return lock.confirm_request(state, settings, instant)
        if action == "cancel":
            return lock.cancel_request(state, instant)
        if action == "emergency":
            return lock.spend_emergency(state, settings, instant, scope=scope)
        raise AssertionError(f"unknown action {action!r} in the fixture")

    def test_every_case_matches_the_contract(self):
        base = datetime.fromisoformat(
            self.fixture["wall_base"].replace("Z", "+00:00")
        )
        clients = tuple(self.fixture["clients"])
        failures = []
        checked = 0

        for case in self.fixture["cases"]:
            settings = LockSettings(**self.fixture["settings"][case["settings"]])
            state = lock.LockState()
            for number, step in enumerate(case["steps"], start=1):
                where = f"{case['name']!r} step {number}"
                monotonic = step["monotonic"] if "do" in step else step["at"]
                wall = base + timedelta(
                    seconds=step.get("wall_seconds", monotonic)
                )
                instant = lock.Instant.at(wall, monotonic, step.get("boot", "boot-1"))
                # What the schedule blocks now, if the step says: a wait no
                # longer covering a block is dropped before anything else,
                # as Lock._current does.
                restricted = (
                    frozenset(step["restricted"]) if "restricted" in step else None
                )
                if restricted is not None:
                    state = lock.drop_request_outside_block(state, restricted)

                if "do" in step:
                    scope = (
                        frozenset(step["scope"]) if "scope" in step else None
                    )
                    checked += 1
                    try:
                        # Rebinding only on success is what makes "a failed
                        # action changes nothing" true rather than asserted.
                        state = self.act(
                            step["do"], state, settings, instant, scope, restricted
                        )
                        if step.get("expect_error"):
                            failures.append(
                                f"{where}: expected an error containing "
                                f"{step['expect_error']!r}, but it succeeded"
                            )
                    except lock.LockError as error:
                        wanted = step.get("expect_error")
                        if wanted is None:
                            failures.append(f"{where}: unexpected error: {error}")
                        elif wanted not in str(error):
                            failures.append(
                                f"{where}: error {str(error)!r} does not mention "
                                f"{wanted!r}"
                            )

                # Reconcile before reading, and keep the result: that is what
                # every real caller does (`Lock.state` reads through it, the
                # scheduler's tick persists it). Reading raw stored state
                # instead would report IDLE after a reboot, because the restart
                # of the wait happens in reconcile and nowhere else.
                if any(key.startswith("expect_") for key in step):
                    state = lock.reconcile(state, instant)

                for key, expected in step.items():
                    if not key.startswith("expect_") or key == "expect_error":
                        continue
                    checked += 1
                    actual = self.read(key, state, instant, clients)
                    if actual != expected:
                        failures.append(
                            f"{where} / {key}: expected {expected!r}, got {actual!r}"
                            + (f"\n      ({case['why']})" if case.get("why") else "")
                        )

        self.assertEqual(
            failures,
            [],
            f"\n{len(failures)} of {checked} lock assertions failed:\n  "
            + "\n  ".join(failures),
        )

    @staticmethod
    def read(key, state, instant, clients):
        if key == "expect_phase":
            return lock.phase_of(state, instant).value
        if key == "expect_remaining_seconds":
            remaining = lock.remaining_seconds(state, instant)
            return None if remaining is None else int(remaining)
        if key == "expect_emergencies_used":
            return state.emergencies_used
        if key == "expect_emergency_grant":
            return lock.is_emergency_grant(state, instant)
        if key == "expect_granted_clients":
            return sorted(lock.granted_clients(state, instant, clients))
        raise AssertionError(f"unknown assertion {key!r} in the fixture")

    def test_the_fixture_actually_exercises_something(self):
        cases = self.fixture["cases"]
        self.assertGreaterEqual(len(cases), 10)
        actions = {
            step["do"] for case in cases for step in case["steps"] if "do" in step
        }
        self.assertEqual(
            actions,
            {"request", "confirm", "cancel", "emergency"},
            "every transition needs at least one case",
        )
        phases = {
            step["expect_phase"]
            for case in cases
            for step in case["steps"]
            if "expect_phase" in step
        }
        self.assertEqual(phases, {"idle", "waiting", "confirmable", "granted"})
        self.assertTrue(
            any(
                "wall_seconds" in step
                for case in cases
                for step in case["steps"]
            ),
            "no case moves the wall clock independently, so reboot handling is untested",
        )


class PolicyErrorConformance(unittest.TestCase):
    """Policies every implementation must refuse."""

    @classmethod
    def setUpClass(cls):
        cls.fixture = load_fixture("policy-errors.json")

    def test_every_invalid_policy_is_rejected(self):
        accepted = []
        for case in self.fixture["cases"]:
            try:
                parse(case["policy"])
            except PolicyError:
                continue
            accepted.append(f"{case['name']!r} was accepted but must be rejected")
        self.assertEqual(accepted, [], "\n  " + "\n  ".join(accepted))

    def test_the_error_mentions_the_offending_field(self):
        # A rejection that doesn't say what's wrong costs more than it saves.
        vague = []
        for case in self.fixture["cases"]:
            try:
                parse(case["policy"])
            except PolicyError as exc:
                if case["mentions"] not in str(exc):
                    vague.append(
                        f"{case['name']!r}: message {str(exc)!r} "
                        f"does not mention {case['mentions']!r}"
                    )
        self.assertEqual(vague, [], "\n  " + "\n  ".join(vague))


class PolicyWarningConformance(unittest.TestCase):
    """Policies that validate but probably aren't meant. The Mac's validate
    once warned about less than the box's; this keeps them the same."""

    def test_each_layer_warns_about_the_same_things(self):
        wrong = []
        for case in load_fixture("policy-warnings.json")["cases"]:
            warnings = parse(case["policy"]).warnings
            text = " | ".join(warnings)
            if not case["warns_about"] and warnings:
                wrong.append(f"{case['name']!r}: unexpected warning(s): {text}")
            for needle in case["warns_about"]:
                if needle not in text:
                    wrong.append(f"{case['name']!r}: no warning mentions {needle!r} ({text!r})")
        self.assertEqual(wrong, [], "\n  " + "\n  ".join(wrong))


class StrictnessConformance(unittest.TestCase):
    """Is a new policy at least as strict as the old, everywhere? The install
    gates let a tightening through during a block on that answer, so the two
    layers must give the same one."""

    def test_every_lock_setting_has_a_direction(self):
        # A setting the gate does not compare is a loosening it never sees.
        from dataclasses import fields
        from tidegate.strictness import LOCK_CHEAPER_WHEN
        self.assertEqual([name for name, _verb, _cheaper in LOCK_CHEAPER_WHEN],
                         [setting.name for setting in fields(LockSettings)])

    def test_each_case_matches_the_contract(self):
        from tidegate.strictness import loosenings
        fixture = load_fixture("strictness-cases.json")
        old = parse(fixture["old"])
        wrong = []
        for case in fixture["cases"]:
            found = loosenings(old, parse(case["new"]))
            if case["stricter"] and found:
                wrong.append(f"{case['name']!r}: called looser: {found}")
            if not case["stricter"] and not found:
                wrong.append(f"{case['name']!r}: called stricter")
            for needle in case["mentions"]:
                if not any(needle in line for line in found):
                    wrong.append(f"{case['name']!r}: nothing mentions {needle!r} in {found}")
        self.assertEqual(wrong, [], "\n  " + "\n  ".join(wrong))



class OneReleaseNumber(unittest.TestCase):
    """Both layers ship as one release, so they must name one version."""

    def test_the_box_and_the_mac_carry_the_same_version(self):
        import re
        import tidegate
        swift = (Path(__file__).resolve().parents[2]
                 / "macos/Sources/TidegateCore/Release.swift").read_text()
        mac = re.search(r'version = "([^"]+)"', swift)
        self.assertIsNotNone(mac, "no version in Release.swift")
        self.assertEqual(mac.group(1), tidegate.__version__)


if __name__ == "__main__":
    unittest.main()
