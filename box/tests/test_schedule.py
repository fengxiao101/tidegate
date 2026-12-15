# Schedule arithmetic tests.
#
# This is the module most worth testing: the midnight-crossing case is the
# classic scheduler bug, and a wrong answer here means the block silently
# doesn't happen. Network enforcement itself can't be unit tested honestly —
# that has a manual procedure in box/README.md.

import unittest
from datetime import datetime
from zoneinfo import ZoneInfo

from tidegate import schedule
from tidegate.policy import Mode, parse


def build_policy(windows, clients=None):
    """A minimal valid policy, so each test shows only what it cares about."""
    return parse(
        {
            "version": 1,
            "timezone": "UTC",
            "clients": clients
            or {
                "phone": {"label": "iPhone", "mac": "aa:bb:cc:dd:ee:ff"},
                "laptop": {"label": "MacBook", "mac": "11:22:33:44:55:66"},
            },
            "windows": windows,
        }
    )


def at(day, hour, minute=0):
    """A datetime on a known weekday. 2026-12-07 is a Monday, so `day` is an
    offset from Monday and matches date.weekday() numbering."""
    return datetime(2026, 12, 7 + day, hour, minute)


MONDAY, TUESDAY, WEDNESDAY, SATURDAY, SUNDAY = 0, 1, 2, 5, 6


class SameDayWindows(unittest.TestCase):
    def setUp(self):
        self.policy = build_policy(
            [
                {
                    "name": "deep work",
                    "mode": "block_all",
                    "days": ["mon"],
                    "start": "09:00",
                    "end": "12:00",
                }
            ]
        )

    def mode(self, moment):
        return schedule.effective_mode(self.policy, "phone", moment)

    def test_start_minute_is_blocked(self):
        self.assertIs(self.mode(at(MONDAY, 9, 0)), Mode.BLOCK_ALL)

    def test_middle_is_blocked(self):
        self.assertIs(self.mode(at(MONDAY, 10, 30)), Mode.BLOCK_ALL)

    def test_end_minute_is_open(self):
        # Half-open interval: back-to-back windows must not both claim 12:00.
        self.assertIs(self.mode(at(MONDAY, 12, 0)), Mode.ALLOW)

    def test_before_start_is_open(self):
        self.assertIs(self.mode(at(MONDAY, 8, 59)), Mode.ALLOW)

    def test_other_weekday_is_open(self):
        self.assertIs(self.mode(at(TUESDAY, 10, 0)), Mode.ALLOW)


class MidnightCrossingWindows(unittest.TestCase):
    """22:30 Monday -> 06:30 Tuesday, listed on Monday only."""

    def setUp(self):
        self.policy = build_policy(
            [
                {
                    "name": "sleep",
                    "mode": "block_all",
                    "days": ["mon"],
                    "start": "22:30",
                    "end": "06:30",
                }
            ]
        )

    def mode(self, moment):
        return schedule.effective_mode(self.policy, "phone", moment)

    def test_evening_half_on_listed_day(self):
        self.assertIs(self.mode(at(MONDAY, 23, 0)), Mode.BLOCK_ALL)

    def test_morning_half_carries_into_next_day(self):
        # Tuesday 02:00 is inside a window that started Monday, even though
        # Tuesday is not in the day list.
        self.assertIs(self.mode(at(TUESDAY, 2, 0)), Mode.BLOCK_ALL)

    def test_morning_half_ends_on_time(self):
        self.assertIs(self.mode(at(TUESDAY, 6, 30)), Mode.ALLOW)

    def test_monday_morning_is_open(self):
        # Sunday is not a listed day, so Monday 02:00 must NOT be blocked.
        # Getting this wrong is the bug this whole test class exists for.
        self.assertIs(self.mode(at(MONDAY, 2, 0)), Mode.ALLOW)

    def test_tuesday_evening_is_open(self):
        self.assertIs(self.mode(at(TUESDAY, 23, 0)), Mode.ALLOW)

    def test_week_wraps_from_sunday_to_monday(self):
        policy = build_policy(
            [
                {
                    "name": "sleep",
                    "mode": "block_all",
                    "days": ["sun"],
                    "start": "22:30",
                    "end": "06:30",
                }
            ]
        )
        # Monday 02:00 belongs to Sunday's window. (today - 1) % 7 must wrap.
        self.assertIs(
            schedule.effective_mode(policy, "phone", at(MONDAY + 7, 2, 0)),
            Mode.BLOCK_ALL,
        )


class DayAliases(unittest.TestCase):
    def test_weekdays_excludes_weekend(self):
        policy = build_policy(
            [
                {
                    "name": "work",
                    "mode": "block_all",
                    "days": ["weekdays"],
                    "start": "09:00",
                    "end": "17:00",
                }
            ]
        )
        self.assertIs(
            schedule.effective_mode(policy, "phone", at(MONDAY, 10)), Mode.BLOCK_ALL
        )
        self.assertIs(
            schedule.effective_mode(policy, "phone", at(SATURDAY, 10)), Mode.ALLOW
        )

    def test_everyday_covers_the_weekend(self):
        policy = build_policy(
            [
                {
                    "name": "always",
                    "mode": "block_all",
                    "days": ["everyday"],
                    "start": "09:00",
                    "end": "17:00",
                }
            ]
        )
        self.assertIs(
            schedule.effective_mode(policy, "phone", at(SUNDAY, 10)), Mode.BLOCK_ALL
        )


class Precedence(unittest.TestCase):
    def test_most_restrictive_overlapping_window_wins(self):
        # A soft window overlapping a hard one must not unblock anything,
        # regardless of the order they appear in the file.
        policy = build_policy(
            [
                {
                    "name": "soft",
                    "mode": "soft",
                    "days": ["mon"],
                    "start": "09:00",
                    "end": "17:00",
                },
                {
                    "name": "hard",
                    "mode": "block_all",
                    "days": ["mon"],
                    "start": "10:00",
                    "end": "11:00",
                },
            ]
        )
        self.assertIs(
            schedule.effective_mode(policy, "phone", at(MONDAY, 10, 30)), Mode.BLOCK_ALL
        )
        self.assertIs(
            schedule.effective_mode(policy, "phone", at(MONDAY, 13, 0)), Mode.SOFT
        )


class ClientScoping(unittest.TestCase):
    def setUp(self):
        self.policy = build_policy(
            [
                {
                    "name": "laptop only",
                    "mode": "block_all",
                    "days": ["mon"],
                    "start": "09:00",
                    "end": "12:00",
                    "clients": ["laptop"],
                }
            ]
        )

    def test_listed_client_is_blocked(self):
        self.assertIs(
            schedule.effective_mode(self.policy, "laptop", at(MONDAY, 10)),
            Mode.BLOCK_ALL,
        )

    def test_unlisted_client_is_unaffected(self):
        self.assertIs(
            schedule.effective_mode(self.policy, "phone", at(MONDAY, 10)), Mode.ALLOW
        )

    def test_clients_in_mode_reports_only_matching(self):
        blocked = schedule.clients_in_mode(self.policy, at(MONDAY, 10), Mode.BLOCK_ALL)
        self.assertEqual(blocked, frozenset({"laptop"}))

    def test_omitted_clients_means_everyone(self):
        policy = build_policy(
            [
                {
                    "name": "all",
                    "mode": "block_all",
                    "days": ["mon"],
                    "start": "09:00",
                    "end": "12:00",
                }
            ]
        )
        blocked = schedule.clients_in_mode(policy, at(MONDAY, 10), Mode.BLOCK_ALL)
        self.assertEqual(blocked, frozenset({"phone", "laptop"}))


class DevicesThePolicyDoesNotList(unittest.TestCase):
    """unknown_devices_blocked: only a window for every client can reach a
    device nobody named, and only an unlock for everyone lifts it."""

    EVERYONE = {"name": "night", "mode": "block_all", "days": ["mon"],
                "start": "09:00", "end": "12:00"}

    def blocked(self, window, granted=frozenset(), moment=None):
        policy = build_policy([window])
        return schedule.unknown_devices_blocked(
            policy, moment or at(MONDAY, 10), frozenset(granted))

    def test_a_window_for_every_client_covers_them(self):
        self.assertTrue(self.blocked(self.EVERYONE))

    def test_outside_the_window_they_pass(self):
        self.assertFalse(self.blocked(self.EVERYONE, moment=at(MONDAY, 13)))

    def test_a_window_naming_clients_does_not(self):
        # It names who it is for, and a stranger is not on the list.
        self.assertFalse(self.blocked({**self.EVERYONE, "clients": ["phone"]}))

    def test_a_soft_window_does_not(self):
        self.assertFalse(self.blocked({**self.EVERYONE, "mode": "soft"}))

    def test_an_unlock_for_some_clients_does_not_lift_it(self):
        # The stranger may be the phone under a new random MAC.
        self.assertTrue(self.blocked(self.EVERYONE, granted={"phone"}))

    def test_an_unlock_for_everyone_does(self):
        self.assertFalse(self.blocked(self.EVERYONE, granted={"phone", "laptop"}))


class Countdown(unittest.TestCase):
    def setUp(self):
        self.policy = build_policy(
            [
                {
                    "name": "deep work",
                    "mode": "block_all",
                    "days": ["mon"],
                    "start": "09:00",
                    "end": "12:00",
                }
            ]
        )

    def test_minutes_until_block_starts(self):
        minutes = schedule.minutes_until_mode_change(self.policy, "phone", at(MONDAY, 8, 30))
        self.assertEqual(minutes, 30)

    def test_minutes_until_block_ends(self):
        minutes = schedule.minutes_until_mode_change(self.policy, "phone", at(MONDAY, 11, 0))
        self.assertEqual(minutes, 60)

    def test_no_windows_means_no_change(self):
        policy = build_policy([])
        self.assertIsNone(
            schedule.minutes_until_mode_change(policy, "phone", at(MONDAY, 11, 0))
        )

    def test_formatting(self):
        self.assertEqual(schedule.format_countdown(None), "no change scheduled")
        self.assertEqual(schedule.format_countdown(45), "changes in 45m")
        self.assertEqual(schedule.format_countdown(60), "changes in 1h")
        self.assertEqual(schedule.format_countdown(95), "changes in 1h 35m")


class StateReporting(unittest.TestCase):
    def test_state_names_the_window_responsible(self):
        policy = build_policy(
            [
                {
                    "name": "deep work",
                    "mode": "block_all",
                    "days": ["mon"],
                    "start": "09:00",
                    "end": "12:00",
                }
            ]
        )
        states = {s.key: s for s in schedule.client_states(policy, at(MONDAY, 10))}
        self.assertTrue(states["phone"].is_blocked)
        self.assertEqual(states["phone"].reasons, ("deep work",))

    def test_open_client_has_no_reasons(self):
        policy = build_policy([])
        states = schedule.client_states(policy, at(MONDAY, 10))
        self.assertTrue(all(s.reasons == () for s in states))


class RealElapsedTimeAcrossDST(unittest.TestCase):
    """Spring-forward: 2027-03-14 in New York, where 02:00 becomes 03:00 and
    the Sunday is 23 hours long.

    Every assertion here passes with wall-clock arithmetic and is an hour
    wrong. The countdown is what the commitment layer shows ("unlocks in N
    min") and what the Mac agent sleeps on, so an hour is not cosmetic.
    """

    ZONE = ZoneInfo("America/New_York")
    # Sunday 00:00 EST, before the gap. Monday 09:00 EDT, after it.
    SUNDAY_MIDNIGHT = datetime(2027, 3, 14, 0, 0, tzinfo=ZONE)
    MONDAY_NINE = datetime(2027, 3, 15, 9, 0, tzinfo=ZONE)
    # 32 hours, not the 33 the wall clock shows.
    REAL_MINUTES = 32 * 60

    def test_the_fixture_really_does_straddle_the_gap(self):
        # Guards every assertion below: if this span stopped crossing a DST
        # change, the rest would still pass and prove nothing.
        wall_clock = (self.MONDAY_NINE - self.SUNDAY_MIDNIGHT).total_seconds() / 60
        self.assertEqual(wall_clock, 33 * 60)
        elapsed = self.MONDAY_NINE.timestamp() - self.SUNDAY_MIDNIGHT.timestamp()
        self.assertEqual(elapsed / 60, self.REAL_MINUTES)

    def test_advance_moves_real_time_not_the_clock_face(self):
        self.assertEqual(
            schedule.advance(self.SUNDAY_MIDNIGHT, self.REAL_MINUTES),
            self.MONDAY_NINE,
        )
        # The wall-clock answer lands an hour late, which is the bug.
        self.assertEqual(
            schedule.advance(self.SUNDAY_MIDNIGHT, 33 * 60).hour, 10
        )

    def test_advance_leaves_naive_datetimes_alone(self):
        # No zone, no DST to get wrong — and the tests above use naive times.
        self.assertEqual(schedule.advance(at(MONDAY, 9), 90), at(MONDAY, 10, 30))

    def test_seconds_between_is_elapsed_not_wall_clock(self):
        self.assertEqual(
            schedule.real_seconds_between(self.SUNDAY_MIDNIGHT, self.MONDAY_NINE),
            self.REAL_MINUTES * 60,
        )

    def test_countdown_to_a_window_counts_real_minutes(self):
        policy = parse(
            {
                "version": 1,
                "timezone": "America/New_York",
                "clients": {"laptop": {"label": "MacBook", "mac": "11:22:33:44:55:66"}},
                "windows": [
                    {
                        "name": "monday morning",
                        "mode": "block_all",
                        "days": ["mon"],
                        "start": "09:00",
                        "end": "12:00",
                        "clients": ["laptop"],
                    }
                ],
            }
        )
        self.assertEqual(
            schedule.minutes_until_mode_change(policy, "laptop", self.SUNDAY_MIDNIGHT),
            self.REAL_MINUTES,
        )

    def test_minutes_remaining_counts_real_minutes(self):
        self.assertEqual(
            schedule.minutes_remaining(self.MONDAY_NINE, self.SUNDAY_MIDNIGHT),
            self.REAL_MINUTES,
        )


if __name__ == "__main__":
    unittest.main()
