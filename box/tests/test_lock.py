# Lock state machine tests.
#
# The commitment layer is the product, so these are the tests that matter most.
# Driving the monotonic clock directly (Instant.at) is what makes them possible
# at all — a wall-clock design would need either real waiting or a time mock.
#
# Properties defended here:
#   - a wait cannot be shortened by moving the wall clock
#   - a reboot restarts a wait and ends an unlock (both the safe direction)
#   - maturing never auto-grants
#   - an unconfirmed request expires, and starting over costs the full delay
#   - emergencies are finite and counted for the lifetime of the box

import fcntl
import json
import logging
import os
import tempfile
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from pathlib import Path

from tidegate import audit
from tidegate import lock as L
from tidegate.lock import Instant, Lock, LockState, LockStore, Phase
from tidegate.policy import LockSettings


def setUpModule():
    # Silence deliberate warnings; assertLogs overrides this where asserted.
    logging.getLogger("tidegate.lock").setLevel(logging.CRITICAL)


def tearDownModule():
    logging.getLogger("tidegate.lock").setLevel(logging.NOTSET)


SETTINGS = LockSettings(
    unlock_delay_minutes=15,
    confirm_window_minutes=5,
    unlock_duration_minutes=30,
    emergency_allowance=2,
)

WALL0 = datetime(2026, 12, 7, 9, 0, tzinfo=timezone.utc)
MONO0 = 10_000.0
CLIENTS = ("phone", "laptop")


def at(minutes=0.0, *, wall_minutes=None):
    """A reading `minutes` of monotonic time after the start.

    `wall_minutes` lets a test move the wall clock independently, which is how
    we check that wall time has no say in whether a wait has been served.
    """
    wall_delta = minutes if wall_minutes is None else wall_minutes
    return Instant.at(WALL0 + timedelta(minutes=wall_delta), MONO0 + minutes * 60)


def after_reboot(minutes=0.0):
    """A reading where the monotonic clock has reset, as it does on boot."""
    return Instant.at(WALL0 + timedelta(minutes=minutes), 5.0)


class RequestFlow(unittest.TestCase):
    def test_starts_idle(self):
        self.assertIs(L.phase_of(LockState(), at()), Phase.IDLE)

    def test_request_begins_a_wait(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        self.assertIs(L.phase_of(state, at()), Phase.WAITING)

    def test_still_waiting_one_minute_early(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        self.assertIs(L.phase_of(state, at(14)), Phase.WAITING)

    def test_becomes_confirmable_when_the_wait_is_served(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        self.assertIs(L.phase_of(state, at(15)), Phase.CONFIRMABLE)

    def test_does_not_grant_itself(self):
        # The central mechanic: waiting out the delay must not unblock anything
        # on its own, or you'd get unblocked while distracted.
        state = L.begin_request(LockState(), SETTINGS, at())
        self.assertEqual(L.granted_clients(state, at(17), CLIENTS), frozenset())

    def test_confirming_grants_a_bounded_unlock(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        state = L.confirm_request(state, SETTINGS, at(16))
        self.assertIs(L.phase_of(state, at(16)), Phase.GRANTED)
        self.assertEqual(L.granted_clients(state, at(45), CLIENTS), frozenset(CLIENTS))

    def test_grant_expires_and_blocks_return(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        state = L.confirm_request(state, SETTINGS, at(16))
        self.assertEqual(L.granted_clients(state, at(46), CLIENTS), frozenset())
        self.assertIs(L.phase_of(state, at(46)), Phase.IDLE)


class WallClockCannotShortenAWait(unittest.TestCase):
    """The reason the whole module measures monotonic time."""

    def test_jumping_the_wall_clock_forward_does_not_serve_the_wait(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        # One monotonic minute later, but the wall clock says an hour passed.
        moved = at(1, wall_minutes=60)
        self.assertIs(L.phase_of(state, moved), Phase.WAITING)

    def test_a_huge_wall_jump_still_cannot_confirm(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        with self.assertRaises(L.LockError) as caught:
            L.confirm_request(state, SETTINGS, at(1, wall_minutes=10_000))
        self.assertIn("still waiting", str(caught.exception))

    def test_moving_the_wall_clock_back_does_not_extend_an_unlock(self):
        state = L.spend_emergency(LockState(), SETTINGS, at())
        # 31 monotonic minutes in, so the 30-minute grant is over, even though
        # the wall clock has been wound back.
        self.assertIs(L.phase_of(state, at(31, wall_minutes=-600)), Phase.IDLE)

    def test_displayed_deadline_follows_the_current_wall_reading(self):
        # Shown deadlines are derived from remaining monotonic seconds, not a
        # stored wall timestamp, so they stay right after a clock change.
        state = L.begin_request(LockState(), SETTINGS, at())
        instant = at(5, wall_minutes=500)
        deadline = L.deadline_of(state, instant)
        self.assertEqual(deadline - instant.wall, timedelta(minutes=10))


class RebootHandling(unittest.TestCase):
    def test_reboot_while_waiting_restarts_the_wait(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        with self.assertLogs("tidegate.lock", level="WARNING"):
            state = L.reconcile(state, after_reboot(14))
        # A fresh 15 minutes from the reboot, not 1 minute left.
        self.assertIs(L.phase_of(state, Instant.at(state.pending.requested_at, 5.0 + 14 * 60)), Phase.WAITING)

    def test_reboot_while_waiting_restarts_the_wait_instead_of_maturing_it(self):
        # The danger is a reboot that makes a young request look old enough to
        # confirm. It costs the full delay again instead — and the answer is
        # the same whether or not the caller reconciled first, which is the
        # point of reads reconciling for themselves.
        state = L.begin_request(LockState(), SETTINGS, at())
        moment = after_reboot(99)
        self.assertIs(L.phase_of(state, moment), Phase.WAITING)
        self.assertEqual(
            L.remaining_seconds(state, moment), SETTINGS.unlock_delay_minutes * 60
        )
        self.assertIs(L.phase_of(L.reconcile(state, moment), moment), Phase.WAITING)

    def test_reboot_while_unlocked_ends_the_unlock(self):
        state = L.spend_emergency(LockState(), SETTINGS, at())
        self.assertEqual(L.granted_clients(state, after_reboot(1), CLIENTS), frozenset())

    def test_reconcile_clears_a_grant_after_reboot(self):
        state = L.spend_emergency(LockState(), SETTINGS, at())
        with self.assertLogs("tidegate.lock", level="WARNING"):
            state = L.reconcile(state, after_reboot(1))
        self.assertIsNone(state.grant)

    def test_rebooting_does_not_refund_an_emergency(self):
        state = L.spend_emergency(LockState(), SETTINGS, at())
        state = L.reconcile(state, after_reboot(1))
        self.assertEqual(state.emergencies_used, 1)


class RefusedTransitions(unittest.TestCase):
    def test_cannot_confirm_before_the_wait_is_served(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        with self.assertRaises(L.LockError) as caught:
            L.confirm_request(state, SETTINGS, at(5))
        message = str(caught.exception)
        self.assertIn("still waiting", message)
        # Exactly 10, not 11: the rounding bug this once had.
        self.assertIn("10 minute", message)

    def test_cannot_confirm_from_idle(self):
        with self.assertRaises(L.LockError):
            L.confirm_request(LockState(), SETTINGS, at())

    def test_cannot_request_twice(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        with self.assertRaises(L.LockError):
            L.begin_request(state, SETTINGS, at(1))

    def test_cannot_request_while_already_unlocked(self):
        state = L.spend_emergency(LockState(), SETTINGS, at())
        with self.assertRaises(L.LockError):
            L.begin_request(state, SETTINGS, at(1))

    def test_cannot_cancel_nothing(self):
        with self.assertRaises(L.LockError):
            L.cancel_request(LockState(), at())

    def test_naive_wall_time_is_refused(self):
        with self.assertRaises(L.LockError):
            Instant.now(datetime(2026, 12, 7, 9, 0))


class Expiry(unittest.TestCase):
    def test_unconfirmed_request_expires(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        self.assertIs(L.phase_of(state, at(20)), Phase.IDLE)

    def test_starting_over_costs_the_full_delay_again(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        state = L.reconcile(state, at(25))
        state = L.begin_request(state, SETTINGS, at(25))
        self.assertIs(L.phase_of(state, at(39)), Phase.WAITING)
        self.assertIs(L.phase_of(state, at(40)), Phase.CONFIRMABLE)

    def test_reconcile_clears_records_the_clock_passed(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        self.assertIsNone(L.reconcile(state, at(30)).pending)

    def test_cancel_returns_to_idle(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        self.assertIs(L.phase_of(L.cancel_request(state, at(2)), at(2)), Phase.IDLE)


class Emergencies(unittest.TestCase):
    def test_emergency_grants_immediately(self):
        state = L.spend_emergency(LockState(), SETTINGS, at())
        self.assertIs(L.phase_of(state, at()), Phase.GRANTED)
        self.assertTrue(state.grant.emergency)

    def test_emergency_is_counted(self):
        self.assertEqual(L.spend_emergency(LockState(), SETTINGS, at()).emergencies_used, 1)

    def test_spending_one_is_logged_loudly_with_the_count(self):
        # An allowance you can't see isn't a real limit.
        with tempfile.TemporaryDirectory() as tmp:
            lock = Lock(SETTINGS, LockStore(Path(tmp) / "lock.json"))
            with self.assertLogs("tidegate.lock", level="WARNING") as logged:
                lock.emergency(at())
        self.assertIn("emergency unlock used", logged.output[0])
        self.assertIn("1 of 2", logged.output[0])

    def test_a_dry_run_says_it_would_and_not_that_it_did(self):
        with tempfile.TemporaryDirectory() as tmp:
            lock = Lock(SETTINGS, LockStore(Path(tmp) / "lock.json", dry_run=True))
            with self.assertLogs("tidegate.lock", level="WARNING") as logged:
                lock.emergency(at())
        self.assertIn("dry run", logged.output[0])
        self.assertNotIn("unlock used", logged.output[0])

    def test_allowance_runs_out(self):
        state = L.spend_emergency(LockState(), SETTINGS, at())
        state = L.spend_emergency(state, SETTINGS, at(60))
        with self.assertRaises(L.LockError) as caught:
            L.spend_emergency(state, SETTINGS, at(120))
        self.assertIn("no emergency unlocks left", str(caught.exception))

    def test_emergency_cancels_a_pending_request(self):
        state = L.begin_request(LockState(), SETTINGS, at())
        self.assertIsNone(L.spend_emergency(state, SETTINGS, at(1)).pending)


class Scope(unittest.TestCase):
    def test_default_scope_is_every_client(self):
        state = L.spend_emergency(LockState(), SETTINGS, at())
        self.assertEqual(L.granted_clients(state, at(), CLIENTS), frozenset(CLIENTS))

    def test_scoped_unlock_covers_only_its_clients(self):
        state = L.begin_request(LockState(), SETTINGS, at(), scope=frozenset({"laptop"}))
        state = L.confirm_request(state, SETTINGS, at(16))
        self.assertEqual(L.granted_clients(state, at(16), CLIENTS), frozenset({"laptop"}))

    def test_scope_survives_the_wait(self):
        state = L.begin_request(LockState(), SETTINGS, at(), scope=frozenset({"phone"}))
        state = L.confirm_request(state, SETTINGS, at(16))
        self.assertEqual(state.grant.scope, frozenset({"phone"}))

    def test_a_scope_naming_a_removed_client_is_filtered_out(self):
        # The policy can change while a grant is live; callers must never get a
        # key they can't look up.
        state = L.spend_emergency(LockState(), SETTINGS, at(), scope=frozenset({"gone"}))
        self.assertEqual(L.granted_clients(state, at(), CLIENTS), frozenset())


class Persistence(unittest.TestCase):
    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.path = Path(self._dir.name) / "lock.json"

    def tearDown(self):
        self._dir.cleanup()

    def store(self):
        return LockStore(self.path)

    def test_round_trips_a_pending_request(self):
        state = L.begin_request(LockState(), SETTINGS, at(), scope=frozenset({"laptop"}))
        self.store().save(state)
        loaded = self.store().load()
        self.assertEqual(
            loaded.pending.monotonic_at_request, state.pending.monotonic_at_request
        )
        self.assertEqual(loaded.pending.scope, frozenset({"laptop"}))

    def test_a_restart_cannot_shorten_a_wait(self):
        # The monotonic baseline is stored, not recomputed, so reloading
        # mid-wait leaves the deadline exactly where it was.
        self.store().save(L.begin_request(LockState(), SETTINGS, at()))
        reloaded = self.store().load()
        self.assertIs(L.phase_of(reloaded, at(14)), Phase.WAITING)
        self.assertIs(L.phase_of(reloaded, at(15)), Phase.CONFIRMABLE)

    def test_round_trips_a_grant_and_the_emergency_count(self):
        state = L.spend_emergency(LockState(), SETTINGS, at())
        self.store().save(state)
        loaded = self.store().load()
        self.assertTrue(loaded.grant.emergency)
        self.assertEqual(loaded.emergencies_used, 1)

    def test_missing_file_is_idle(self):
        self.assertIs(L.phase_of(self.store().load(), at()), Phase.IDLE)

    def test_corrupt_file_is_idle_not_an_exception(self):
        # Enforcement must survive a damaged record. Losing a pending request
        # costs the user their wait; it can never unblock anything.
        self.path.write_text("{ not json")
        with self.assertLogs("tidegate.lock", level="ERROR"):
            self.assertIs(L.phase_of(self.store().load(), at()), Phase.IDLE)

    def test_non_object_file_is_idle(self):
        self.path.write_text("[1, 2, 3]")
        with self.assertLogs("tidegate.lock", level="ERROR"):
            self.assertIs(L.phase_of(self.store().load(), at()), Phase.IDLE)

    def test_partial_record_is_idle(self):
        self.path.write_text('{"version": 2, "pending": {"requested_at": "nope"}}')
        with self.assertLogs("tidegate.lock", level="ERROR"):
            self.assertIs(L.phase_of(self.store().load(), at()), Phase.IDLE)

    def test_v1_record_is_discarded_but_keeps_the_emergency_count(self):
        # v1 stored wall deadlines; there is no honest conversion to monotonic.
        # Discarding the wait is safe, but forgetting spent emergencies would
        # silently refill the one hard limit.
        self.path.write_text(
            '{"version": 1, "emergencies_used": 2,'
            ' "pending": {"unlockable_at": "2026-12-07T09:15:00+00:00"}}'
        )
        with self.assertLogs("tidegate.lock", level="WARNING"):
            state = self.store().load()
        self.assertIsNone(state.pending)
        self.assertEqual(state.emergencies_used, 2)


class LockFacade(unittest.TestCase):
    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.lock = Lock(SETTINGS, LockStore(Path(self._dir.name) / "lock.json"))

    def tearDown(self):
        self._dir.cleanup()

    def test_full_cycle_persists_at_each_step(self):
        self.lock.request(at())
        self.assertIs(L.phase_of(self.lock.state(at(1)), at(1)), Phase.WAITING)
        self.lock.confirm(at(16))
        self.assertEqual(self.lock.granted_clients(at(16), CLIENTS), frozenset(CLIENTS))

    def test_emergencies_remaining_counts_down(self):
        self.assertEqual(self.lock.emergencies_remaining(self.lock.state()), 2)
        self.lock.emergency(at())
        self.assertEqual(self.lock.emergencies_remaining(self.lock.state()), 1)

    def test_tick_prunes_an_expired_grant(self):
        self.lock.emergency(at())
        self.lock.tick(at(60))
        self.assertIsNone(self.lock.state().grant)

    def test_state_reconciles_when_given_an_instant(self):
        # Every public path reconciles, so no caller can act on a stale record.
        self.lock.emergency(at())
        self.assertIsNone(self.lock.state(at(60)).grant)

    def test_a_tick_that_changes_nothing_writes_nothing(self):
        # last_seen_at moves every tick; counting it as a change rewrote the
        # file every 30 s, which is flash wear on a router for no information.
        self.lock.request(at())
        saved = []
        original = self.lock.store.save
        self.lock.store.save = lambda state: (saved.append(state), original(state))
        self.lock.tick(at(1))
        self.lock.tick(at(2))
        self.assertEqual(saved, [])

    def test_a_tick_that_changes_something_still_writes(self):
        self.lock.emergency(at())
        self.lock.tick(at(60))
        self.assertIsNone(self.lock.store.load().grant)

    def test_dry_run_store_never_writes(self):
        path = Path(self._dir.name) / "dry.json"
        Lock(SETTINGS, LockStore(path, dry_run=True)).request(at())
        self.assertFalse(path.exists())



class AWaitCountsOnlyDuringABlock(unittest.TestCase):
    """Measured by the fourth review: a request at 21:44, confirmed at 22:03,
    lifted a 22:00 block for half an hour having waited while nothing was
    blocked. The wait is the price of an unlock, so it is paid in a block."""

    #: The schedule: phone blocked from 22:00, i.e. from wall minute 60 on
    #: this fixture's clock (WALL0 is 09:00; only the shape matters here).
    BLOCK_STARTS = WALL0 + timedelta(minutes=60)

    def restricted_at(self, wall):
        return frozenset({"phone"}) if wall >= self.BLOCK_STARTS else frozenset()

    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.addCleanup(self._dir.cleanup)
        self.lock = Lock(SETTINGS, LockStore(Path(self._dir.name) / "lock.json"),
                         restricted_at=self.restricted_at)

    def test_a_request_before_the_block_is_refused(self):
        with self.assertRaisesRegex(L.LockError, "nothing this unlock would lift"):
            self.lock.request(at(44))
        self.assertIsNone(self.lock.state(at(44)).pending)

    def test_a_request_during_the_block_is_taken(self):
        self.lock.request(at(60))
        self.lock.confirm(at(75))
        self.assertIn("phone", self.lock.granted_clients(at(75), CLIENTS))

    def test_a_request_for_clients_that_are_free_is_refused(self):
        with self.assertRaises(L.LockError):
            self.lock.request(at(60), scope=frozenset({"laptop"}))
        self.lock.request(at(60), scope=frozenset({"phone", "laptop"}))

    def test_a_pending_request_is_dropped_when_its_block_ends(self):
        ends = WALL0 + timedelta(minutes=70)
        self.lock.restricted_at = lambda wall: (
            frozenset({"phone"}) if self.BLOCK_STARTS <= wall < ends else frozenset())
        self.lock.request(at(60))
        # Read paths see it gone at once; the tick persists that.
        self.assertIsNone(self.lock.state(at(71)).pending)
        self.lock.tick(at(71))
        self.assertIsNone(self.lock.store.load().pending)
        with self.assertRaisesRegex(L.LockError, "nothing to confirm"):
            self.lock.confirm(at(76))

    def test_the_reviewers_evening_cannot_be_replayed(self):
        # The real schedule, end to end: a 22:00-06:00 block.
        from tidegate import schedule
        from tidegate.policy import parse
        policy = parse({"version": 1, "timezone": "UTC",
                        "clients": {"phone": {"mac": "aa:bb:cc:dd:ee:ff"}},
                        "windows": [{"name": "night", "mode": "block_all", "days": ["everyday"],
                                     "start": "22:00", "end": "06:00"}]})
        lock = Lock(policy.lock, LockStore(Path(self._dir.name) / "evening.json"),
                    restricted_at=lambda wall: schedule.restricted_now(policy, wall))
        evening = datetime(2026, 12, 14, 21, 44, tzinfo=timezone.utc)

        def clock(minutes):
            return Instant.at(evening + timedelta(minutes=minutes), MONO0 + minutes * 60)

        with self.assertRaises(L.LockError):
            lock.request(clock(0))
        with self.assertRaises(L.LockError):
            lock.confirm(clock(19.5))
        self.assertEqual(lock.granted_clients(clock(20), ("phone",)), frozenset())

    def test_soft_blocks_count_as_blocks(self):
        # An unlock lifts soft mode too, so a wait during one is a real wait.
        from tidegate import schedule
        from tidegate.policy import parse
        policy = parse({"version": 1, "timezone": "UTC",
                        "clients": {"phone": {"mac": "aa:bb:cc:dd:ee:ff"}},
                        "windows": [{"name": "focus", "mode": "soft", "days": ["everyday"],
                                     "start": "00:00", "end": "24:00"}],
                        "blocked_domains": ["example.com"]})
        self.assertEqual(schedule.restricted_now(policy, WALL0), frozenset({"phone"}))

    def test_covers_a_block(self):
        restricted = frozenset({"phone"})
        self.assertTrue(L.covers_a_block(None, restricted))
        self.assertFalse(L.covers_a_block(None, frozenset()))
        self.assertTrue(L.covers_a_block(frozenset({"phone", "laptop"}), restricted))
        self.assertFalse(L.covers_a_block(frozenset({"laptop"}), restricted))


class Transactions(unittest.TestCase):
    """Serialization of read-change-write.

    Two processes write the lock: the scheduler every tick, the CLI on every
    transition. A lost update there either voids an unlock the user was told
    they had, or -- the dangerous direction -- refunds a spent lifetime
    emergency.
    """

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.path = Path(self.directory.name) / "lock.json"
        self.addCleanup(self.directory.cleanup)

    def test_a_transaction_excludes_everyone_else_while_it_runs(self):
        # The guarantee in one assertion: while a transaction is open, another
        # attempt to take the lock fails. flock contends between descriptors
        # rather than processes, so this needs no second process.
        store = LockStore(self.path)
        with store.transaction() as (state, put):
            handle = os.open(str(self.path) + ".lock", os.O_RDWR)
            try:
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            finally:
                os.close(handle)
            put(state)

    def test_a_transaction_sees_writes_that_landed_before_it(self):
        # Why the change runs INSIDE the lock rather than on state read before
        # it: a stale copy is how a spent emergency gets refunded.
        store = LockStore(self.path)
        store.save(LockState(emergencies_used=2))
        with store.transaction() as (state, put):
            self.assertEqual(state.emergencies_used, 2)
            put(state)

    def test_a_failed_transaction_releases_the_lock_and_writes_nothing(self):
        store = LockStore(self.path)
        store.save(LockState(emergencies_used=1))
        with self.assertRaises(RuntimeError):
            with store.transaction() as (state, put):
                put(replace(state, emergencies_used=99))
                raise RuntimeError("boom")
        # Released: the next transaction must not hang.
        with store.transaction() as (state, put):
            put(state)
        self.assertEqual(store.load().emergencies_used, 1)

    def test_the_sentinel_is_root_only_too(self):
        # A world-writable sentinel would let anyone hold the lock open and
        # stall every transition.
        store = LockStore(self.path)
        with store.transaction() as (state, put):
            put(state)
        mode = (Path(str(self.path) + ".lock")).stat().st_mode & 0o777
        self.assertEqual(mode, 0o600)

    def test_a_dry_run_creates_no_sentinel(self):
        store = LockStore(self.path, dry_run=True)
        with store.transaction() as (state, put):
            put(replace(state, emergencies_used=9))
        self.assertFalse(self.path.exists())
        self.assertFalse(Path(str(self.path) + ".lock").exists())

    def test_every_transition_goes_through_a_transaction(self):
        # Structural, not behavioural: a transition added later that calls
        # store.save directly would reintroduce the race silently.
        import inspect

        source = inspect.getsource(Lock)
        for name in ("def tick", "def request", "def confirm", "def cancel",
                     "def emergency"):
            body = source.split(name, 1)[1].split("\n    def ", 1)[0]
            self.assertIn(
                "self._transaction(instant)", body,
                f"Lock.{name.removeprefix('def ')} writes without the lock",
            )


class TheLedgerIsTheFloor(unittest.TestCase):
    """The lifetime emergency allowance survives deleting the store.

    Before this, the ledger only made a reset *detectable*. It now prevents
    the refund outright, because the count is the higher of the two records.
    """

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        root = Path(self.directory.name)
        self.store_path = root / "lock.json"
        self.settings = LockSettings(
            unlock_delay_minutes=0,
            confirm_window_minutes=5,
            unlock_duration_minutes=30,
            emergency_allowance=1,
        )
        self.lock = Lock(
            self.settings,
            LockStore(self.store_path),
            audit.AuditLog(root / "audit.jsonl"),
        )

    def test_deleting_the_store_does_not_refill_the_allowance(self):
        self.lock.emergency(at())
        self.store_path.unlink()
        self.assertEqual(self.lock.state().emergencies_used, 1)
        with self.assertRaises(L.LockError):
            self.lock.emergency(at())

    def test_a_damaged_store_does_not_refill_the_allowance(self):
        self.lock.emergency(at())
        self.store_path.write_text("{ not json", encoding="utf-8")
        # load() degrades to a fresh record on purpose -- the enforcer must
        # keep enforcing -- so the ledger is what stops this being a refund.
        with self.assertLogs("tidegate.lock", level="WARNING"):
            self.assertEqual(self.lock.state().emergencies_used, 1)
        with self.assertRaises(L.LockError):
            self.lock.emergency(at())

    def test_the_corrected_count_is_written_back_on_the_next_transition(self):
        self.lock.emergency(at())
        self.store_path.unlink()
        self.lock.request(at())
        self.assertEqual(LockStore(self.store_path).load().emergencies_used, 1)

    def test_the_floor_never_lowers_the_count(self):
        # A ledger with fewer lines than the store -- someone truncated it --
        # must not hand back emergencies the store says were spent.
        self.lock.store.save(LockState(emergencies_used=5))
        self.assertEqual(self.lock.state().emergencies_used, 5)

    def test_a_lock_without_a_ledger_still_works(self):
        bare = Lock(self.settings, LockStore(self.store_path))
        bare.emergency(at())
        self.assertEqual(bare.state().emergencies_used, 1)


class TransactionWrites(unittest.TestCase):
    def test_a_transaction_that_changes_nothing_does_not_rewrite_the_file(self):
        with tempfile.TemporaryDirectory() as name:
            path = Path(name) / "lock.json"
            store = LockStore(path)
            store.save(LockState(emergencies_used=1))
            before = path.stat().st_mtime_ns
            with store.transaction() as (state, put):
                put(state)
            self.assertEqual(before, path.stat().st_mtime_ns)


class StateFromBeforeBootsWereRecorded(unittest.TestCase):
    """Version 2 files have no boot identifier on their baselines.

    There is no way to know whether such a grant was taken in this boot, so it
    is treated as a reboot: the grant ends, a wait restarts. Guessing "same
    boot" instead would quietly reopen the hole version 3 closed.
    """

    def test_a_version_2_grant_ends_rather_than_running_on(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "lock.json"
            path.write_text(json.dumps({
                "version": 2,
                "emergencies_used": 1,
                "grant": {
                    "granted_at": "2026-12-07T09:00:00+00:00",
                    "monotonic_at_grant": 30.0,
                    "duration_seconds": 1800.0,
                    "scope": None,
                    "emergency": True,
                },
            }))
            state = LockStore(path).load()
            self.assertIsNone(state.grant.boot_at_grant)
            later = Instant.at(datetime(2026, 12, 7, 9, 1, tzinfo=timezone.utc), 45.0)
            self.assertIsNone(L.reconcile(state, later).grant)
            self.assertEqual(state.emergencies_used, 1, "the lifetime count survives")

    def test_a_version_3_round_trip_keeps_the_boot(self):
        with tempfile.TemporaryDirectory() as directory:
            store = LockStore(Path(directory) / "lock.json")
            now = Instant.at(datetime(2026, 12, 7, 9, 0, tzinfo=timezone.utc), 30.0, "boot-a")
            state = L.begin_request(L.LockState(), SETTINGS, now)
            store.save(state)
            self.assertEqual(store.load().pending.boot_at_request, "boot-a")


class ACorruptByteDoesNotStopEnforcement(unittest.TestCase):
    """SD cards flip bits. The daemon must still apply after one does.

    Found by an independent audit: an invalid UTF-8 byte in lock.json or the
    ledger raised UnicodeDecodeError straight through the daemon before its
    first apply. nftables does not survive a reboot, so a power blip plus one
    bad byte meant nothing was enforced and the status page was down.
    """

    def test_a_corrupt_lock_file_reads_as_idle(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "lock.json"
            path.write_bytes(b'{"version": 3, "emergencies_used": \xff\xfe}')
            self.assertEqual(LockStore(path).load(), LockState())

    def test_a_corrupt_ledger_line_loses_that_line_only(self):
        # Same four lines as the Mac's test. Damage inside the timestamp
        # still counts (over-counting is the safe direction for a floor);
        # damage that breaks the structure is skipped, never fatal.
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "audit.jsonl"
            good = b'{"at": "2026-12-07T09:00:00Z", "kind": "emergency_used"}\n'
            damaged = b'{"at": "\xff\xfe", "kind": "emergency_used"}\n'
            broken = b'{"at": "x", "kind": "emergency_used"\xff\n'
            path.write_bytes(good + damaged + broken + good)
            self.assertEqual(audit.AuditLog(path).count(audit.EMERGENCY_USED), 3)


if __name__ == "__main__":
    unittest.main()
