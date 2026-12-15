# Enforcer tests, with a fake nft so they run anywhere.
#
# The fail-closed path is the most important behaviour in this package: when we
# can't apply the rules we wanted, we must over-block loudly rather than
# under-block quietly.

import errno
import logging
import tempfile
import unittest
from unittest import mock
from datetime import datetime, timezone
from pathlib import Path

from tidegate import audit, lock as L, proc, ruleset
from tidegate.enforcer import Enforcer
from tidegate.lock import Instant, Lock, LockStore
from tidegate.nft import Nft
from tidegate.errors import EnforcementError
from tidegate.policy import parse

POLICY = parse(
    {
        "version": 1,
        "timezone": "UTC",
        "clients": {
            "phone": {"label": "iPhone", "mac": "aa:bb:cc:dd:ee:ff"},
            "laptop": {"label": "MacBook", "mac": "11:22:33:44:55:66"},
        },
        "windows": [
            {
                "name": "deep work",
                "mode": "block_all",
                "days": ["mon"],
                "start": "09:00",
                "end": "12:00",
                "clients": ["laptop"],
            }
        ],
    }
)

# POLICY's timezone is UTC, so these match what local_now() produces.
MONDAY_10AM = datetime(2026, 12, 7, 10, 0, tzinfo=timezone.utc)
MONDAY_1PM = datetime(2026, 12, 7, 13, 0, tzinfo=timezone.utc)


class FakeNft:
    """Records what would have been applied. `fail_times` makes the first N
    applies raise, so we can exercise the fallback paths.

    Models one piece of the kernel's statefulness on purpose: whether our
    table is currently loaded. Without it the fake could not represent
    someone running `nft delete table inet tidegate` behind the daemon's
    back, which is the whole point of the tamper check."""

    dry_run = False  # as the real Nft: this fake loads, it does not preview

    def __init__(self, *, fail_times=0):
        self.applied = []
        self.deleted = False
        self.fail_times = fail_times
        self.loaded = False

    def check(self, ruleset):
        # The real Nft validates here; the fake accepts anything, so that
        # these tests exercise apply failures rather than syntax ones.
        return None

    def apply(self, ruleset):
        if self.fail_times > 0:
            self.fail_times -= 1
            raise EnforcementError("simulated nft failure")
        self.applied.append(ruleset)
        self.loaded = True

    def table_is_loaded(self):
        return self.loaded

    def remove_table_behind_our_back(self):
        """Someone with root ran `nft delete table inet tidegate`."""
        self.loaded = False

    def delete_table(self):
        self.deleted = True
        self.loaded = False


class HappyPath(unittest.TestCase):
    def test_blocks_the_scheduled_client(self):
        nft = FakeNft()
        result = Enforcer(POLICY, nft=nft).apply(now=MONDAY_10AM)
        self.assertTrue(result.ok)
        self.assertEqual(result.blocked, frozenset({"laptop"}))
        self.assertIn("11:22:33:44:55:66", nft.applied[0])

    def test_blocks_nobody_outside_the_window(self):
        result = Enforcer(POLICY, nft=FakeNft()).apply(now=MONDAY_1PM)
        self.assertEqual(result.blocked, frozenset())
        self.assertEqual(result.summary(), "nothing blocked")

    def test_first_apply_counts_as_changed(self):
        self.assertTrue(Enforcer(POLICY, nft=FakeNft()).apply(now=MONDAY_10AM).changed)

    def test_reapplying_the_same_state_is_not_a_change(self):
        # The scheduler logs on change, so a false positive here would mean a
        # log line every tick forever.
        enforcer = Enforcer(POLICY, nft=FakeNft())
        enforcer.apply(now=MONDAY_10AM)
        self.assertFalse(enforcer.apply(now=MONDAY_10AM).changed)

    def test_moving_out_of_a_window_is_a_change(self):
        enforcer = Enforcer(POLICY, nft=FakeNft())
        enforcer.apply(now=MONDAY_10AM)
        self.assertTrue(enforcer.apply(now=MONDAY_1PM).changed)


class SyntaxPrecheck(unittest.TestCase):
    """Rules are validated before loading, so a generation bug reports itself
    rather than looking like a mysterious apply failure."""

    class RecordingNft:
        def __init__(self, reject=False):
            self.checked = []
            self.applied = []
            self.reject = reject

        def check(self, ruleset):
            self.checked.append(ruleset)
            if self.reject:
                raise EnforcementError("syntax error at line 9")

        def apply(self, ruleset):
            self.applied.append(ruleset)

        def delete_table(self):
            pass

    def test_every_apply_is_checked_first(self):
        nft = self.RecordingNft()
        Enforcer(POLICY, nft=nft).apply(now=MONDAY_10AM)
        self.assertEqual(len(nft.checked), 1)
        self.assertEqual(nft.checked[0], nft.applied[0])

    def test_a_rejected_ruleset_is_never_loaded(self):
        nft = self.RecordingNft(reject=True)
        with self.assertLogs("tidegate.enforcer", level="ERROR"):
            result = Enforcer(POLICY, nft=nft).apply(now=MONDAY_10AM)
        # The desired ruleset was not loaded...
        self.assertNotIn(nft.checked[0], nft.applied)
        # ...but we still failed closed rather than leaving the network open.
        self.assertFalse(result.ok)
        self.assertIn("syntax error at line 9", result.panicked_with)


class FailClosed(unittest.TestCase):
    def test_falls_back_to_blocking_everyone(self):
        nft = FakeNft(fail_times=1)
        with self.assertLogs("tidegate.enforcer", level="ERROR"):
            result = Enforcer(POLICY, nft=nft).apply(now=MONDAY_1PM)
        self.assertFalse(result.ok)
        self.assertEqual(result.blocked, frozenset({"phone", "laptop"}))
        self.assertIn("aa:bb:cc:dd:ee:ff", nft.applied[0])

    def test_failure_is_visible_in_the_summary(self):
        with self.assertLogs("tidegate.enforcer", level="ERROR") as logged:
            result = Enforcer(POLICY, nft=FakeNft(fail_times=1)).apply(now=MONDAY_1PM)
        self.assertIn("blocking every client", logged.output[0])
        self.assertIn("FAILED CLOSED", result.summary())
        self.assertIsNotNone(result.panicked_with)

    def test_raises_when_the_fallback_also_fails(self):
        # Both attempts failed, so we don't know what's loaded. Returning a
        # Result would imply something is enforced when nothing may be.
        with self.assertLogs("tidegate.enforcer", level="ERROR"):
            with self.assertRaises(EnforcementError) as caught:
                Enforcer(POLICY, nft=FakeNft(fail_times=2)).apply(now=MONDAY_1PM)
        self.assertIn("nft delete table inet tidegate", str(caught.exception))

    def test_dns_failure_does_not_trigger_fail_closed(self):
        # DNS is convenience, not enforcement. Over-blocking because a
        # sinkhole file couldn't be written would be the wrong trade.
        class BrokenDns:
            def write(self, policy, *, active):
                raise OSError("read-only filesystem")

        with self.assertLogs("tidegate.enforcer", level="WARNING") as logged:
            result = Enforcer(POLICY, nft=FakeNft(), dns_writer=BrokenDns()).apply(
                now=MONDAY_10AM
            )
        self.assertIn("DNS blocklist not in effect", logged.output[0])
        self.assertTrue(result.ok)


class LockIntegration(unittest.TestCase):
    """The lock and the schedule meeting: a grant must actually lift a block."""

    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.lock = Lock(POLICY.lock, LockStore(Path(self._dir.name) / "lock.json"))
        logging.getLogger("tidegate.lock").setLevel(logging.CRITICAL)

    def tearDown(self):
        self._dir.cleanup()
        logging.getLogger("tidegate.lock").setLevel(logging.NOTSET)

    def enforce(self, now):
        return Enforcer(POLICY, nft=FakeNft(), lock=self.lock).apply(now=now)

    def seed(self, wall, **kwargs):
        """Grant an unlock using the real monotonic clock, because that's the
        clock the enforcer will read when it checks."""
        return self.lock.emergency(Instant.now(wall), **kwargs)

    def test_without_a_grant_the_schedule_wins(self):
        self.assertEqual(self.enforce(MONDAY_10AM).blocked, frozenset({"laptop"}))

    def test_a_grant_lifts_the_block(self):
        self.seed(MONDAY_10AM)
        result = self.enforce(MONDAY_10AM)
        self.assertEqual(result.blocked, frozenset())
        self.assertEqual(result.granted, frozenset({"phone", "laptop"}))

    def test_granted_clients_are_absent_from_the_nft_rules(self):
        self.seed(MONDAY_10AM)
        self.assertNotIn("11:22:33:44:55:66", self.enforce(MONDAY_10AM).ruleset_text)

    def test_a_scoped_grant_lifts_only_its_client(self):
        self.seed(MONDAY_10AM, scope=frozenset({"phone"}))
        # The laptop is the one actually blocked at 10am, so unlocking the
        # phone must change nothing about it.
        result = self.enforce(MONDAY_10AM)
        self.assertEqual(result.blocked, frozenset({"laptop"}))

    def test_an_unconfirmed_request_does_not_unblock(self):
        # Waiting is not unlocking. This is the whole mechanic.
        self.lock.request(Instant.now(MONDAY_10AM))
        self.assertEqual(self.enforce(MONDAY_10AM).blocked, frozenset({"laptop"}))

    def test_blocks_return_when_the_grant_expires(self):
        # Expiry is monotonic, so advancing the wall clock alone must NOT end
        # the grant — that's the property, and it's why this test can't simply
        # jump an hour ahead. Grant lifetime itself is covered in test_lock.
        self.seed(MONDAY_10AM)
        later = datetime(2026, 12, 7, 11, 0, tzinfo=timezone.utc)
        self.assertEqual(self.enforce(later).blocked, frozenset())
        # Reconciling after a reboot does end it.
        self.lock.tick(Instant.at(later, 1.0))
        self.assertEqual(self.enforce(later).blocked, frozenset({"laptop"}))

    def test_summary_names_the_unlock_rather_than_saying_nothing_blocked(self):
        self.seed(MONDAY_1PM)
        self.assertIn("unlocked", self.enforce(MONDAY_1PM).summary())

    def test_a_broken_lock_store_grants_nothing_and_keeps_enforcing(self):
        # Safe direction in both senses: a damaged lock must not unblock the
        # network, and must not stop us blocking either.
        class BrokenLock:
            settings = POLICY.lock

            def tick(self, now):
                raise OSError("read-only filesystem")

            def granted_clients(self, now, all_clients):
                raise AssertionError("must not be reached after tick() fails")

        with self.assertLogs("tidegate.enforcer", level="ERROR"):
            result = Enforcer(POLICY, nft=FakeNft(), lock=BrokenLock()).apply(
                now=MONDAY_10AM
            )
        self.assertTrue(result.ok)
        self.assertEqual(result.blocked, frozenset({"laptop"}))
        self.assertEqual(result.granted, frozenset())

    def test_no_lock_configured_grants_nothing(self):
        result = Enforcer(POLICY, nft=FakeNft(), lock=None).apply(now=MONDAY_10AM)
        self.assertEqual(result.granted, frozenset())
        self.assertEqual(result.blocked, frozenset({"laptop"}))


class Clear(unittest.TestCase):
    """`clear` while a block is on IS an unlock, so it has to be gated.

    An earlier version of this class called clear() with no `now` and so read
    the real clock: it passed only because the suite happened to run outside
    the window. Every test here pins the time.
    """

    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.log = audit.AuditLog(Path(self._dir.name) / "audit.jsonl")
        logging.getLogger("tidegate.enforcer").setLevel(logging.CRITICAL)

    def tearDown(self):
        self._dir.cleanup()
        logging.getLogger("tidegate.enforcer").setLevel(logging.NOTSET)

    def make(self, nft, lock=None):
        return Enforcer(POLICY, nft=nft, lock=lock, log=self.log)

    def kinds(self):
        return [event.kind for event in self.log.events()]

    def test_clear_outside_a_block_removes_the_table(self):
        nft = FakeNft()
        enforcer = self.make(nft)
        enforcer.apply(now=MONDAY_1PM)
        enforcer.clear(now=MONDAY_1PM)
        self.assertTrue(nft.deleted)
        # Next apply must re-report as changed, not assume rules survived.
        self.assertTrue(enforcer.apply(now=MONDAY_1PM).changed)

    def test_clear_is_refused_while_a_block_is_in_force(self):
        nft = FakeNft()
        enforcer = self.make(nft)
        enforcer.apply(now=MONDAY_10AM)
        with self.assertRaises(EnforcementError) as caught:
            enforcer.clear(now=MONDAY_10AM)
        message = str(caught.exception)
        self.assertIn("laptop", message)
        self.assertIn("unlock request", message)
        # The crucial part: the block is still on.
        self.assertFalse(nft.deleted)

    def test_a_refused_clear_is_not_recorded_as_having_happened(self):
        enforcer = self.make(FakeNft())
        enforcer.apply(now=MONDAY_10AM)
        with self.assertRaises(EnforcementError):
            enforcer.clear(now=MONDAY_10AM)
        self.assertNotIn(audit.ENFORCEMENT_CLEARED, self.kinds())

    def test_force_clears_and_marks_the_entry_forced(self):
        nft = FakeNft()
        enforcer = self.make(nft)
        enforcer.apply(now=MONDAY_10AM)
        enforcer.clear(now=MONDAY_10AM, force=True)
        self.assertTrue(nft.deleted)
        entry = self.log.last(audit.ENFORCEMENT_CLEARED)
        self.assertIsNotNone(entry)
        self.assertTrue(entry.detail["forced"])
        self.assertEqual(entry.detail["was_blocking"], ["laptop"])

    def test_clearing_with_nothing_blocked_is_not_forced_even_with_the_flag(self):
        # Otherwise `--force` out of habit would poison the ledger with
        # bypasses that never happened, and doctor would cry wolf.
        enforcer = self.make(FakeNft())
        enforcer.apply(now=MONDAY_1PM)
        enforcer.clear(now=MONDAY_1PM, force=True)
        self.assertFalse(self.log.last(audit.ENFORCEMENT_CLEARED).detail["forced"])

    def test_an_active_grant_makes_clear_ungated(self):
        # The grant has already lifted the block, so there is nothing left to
        # bypass and no reason to demand --force.
        store = L.LockStore(Path(self._dir.name) / "lock.json")
        lock = Lock(POLICY.lock, store, self.log)
        lock.emergency(Instant.now(MONDAY_10AM))
        nft = FakeNft()
        enforcer = self.make(nft, lock=lock)
        enforcer.clear(now=MONDAY_10AM)
        self.assertTrue(nft.deleted)


class TamperingWithTheKernelIsRecorded(unittest.TestCase):
    """Someone with root on the box can remove our table with one command.

    The daemon puts it back on the next tick, which is the right behaviour --
    but it used to do so silently, so enforcement could be switched off in
    bursts and leave nothing behind. Measured in a container: a flush gives
    internet immediately and the block returns within one tick, with no audit
    entry at all. That is the gap these tests hold shut.
    """

    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.log = audit.AuditLog(Path(self._dir.name) / "audit.jsonl")
        # The restore path warns on purpose; silence it so a passing run is
        # not full of alarms.
        logging.getLogger("tidegate.enforcer").setLevel(logging.CRITICAL)

    def tearDown(self):
        self._dir.cleanup()
        logging.getLogger("tidegate.enforcer").setLevel(logging.NOTSET)

    def kinds(self):
        return [event.kind for event in self.log.events()]

    def test_a_removed_table_is_recorded_when_we_restore_it(self):
        enforcer = Enforcer(POLICY, nft=FakeNft(), log=self.log)
        enforcer.apply(now=MONDAY_10AM)
        enforcer.nft.remove_table_behind_our_back()
        enforcer.apply(now=MONDAY_10AM)
        self.assertIn(audit.ENFORCEMENT_RESTORED, self.kinds())

    def test_an_ordinary_tick_records_no_such_thing(self):
        # The check runs every tick forever, so a false positive here would
        # fill the log with alarms and teach the owner to ignore it.
        enforcer = Enforcer(POLICY, nft=FakeNft(), log=self.log)
        for _ in range(3):
            enforcer.apply(now=MONDAY_10AM)
        self.assertNotIn(audit.ENFORCEMENT_RESTORED, self.kinds())

    def test_the_first_apply_is_not_treated_as_tampering(self):
        # At startup and after a reboot the table is legitimately absent.
        # Reporting that as tampering would cry wolf on every boot.
        enforcer = Enforcer(POLICY, nft=FakeNft(), log=self.log)
        self.assertFalse(enforcer.nft.table_is_loaded())
        enforcer.apply(now=MONDAY_10AM)
        self.assertNotIn(audit.ENFORCEMENT_RESTORED, self.kinds())

    def test_a_deliberate_clear_is_not_treated_as_tampering_either(self):
        # `clear` is the sanctioned exit and records its own event. Counting
        # it a second time as tampering would make the log lie.
        enforcer = Enforcer(POLICY, nft=FakeNft(), log=self.log)
        enforcer.apply(now=MONDAY_10AM)
        enforcer.clear(force=True)
        enforcer.apply(now=MONDAY_10AM)
        self.assertNotIn(audit.ENFORCEMENT_RESTORED, self.kinds())


class LedgerRecords(unittest.TestCase):
    """The ledger has to answer "was the block ever actually in force?".
    Current state cannot, which is the whole reason it exists."""

    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.log = audit.AuditLog(Path(self._dir.name) / "audit.jsonl")
        logging.getLogger("tidegate.enforcer").setLevel(logging.CRITICAL)

    def tearDown(self):
        self._dir.cleanup()
        logging.getLogger("tidegate.enforcer").setLevel(logging.NOTSET)

    def test_a_change_in_enforcement_is_recorded(self):
        enforcer = Enforcer(POLICY, nft=FakeNft(), log=self.log)
        enforcer.apply(now=MONDAY_10AM)
        entry = self.log.last(audit.ENFORCEMENT_CHANGED)
        self.assertIsNotNone(entry)
        self.assertEqual(entry.detail["blocked"], ["laptop"])

    def test_an_unchanged_apply_is_not_recorded_twice(self):
        # A tick every 30 seconds must not write a line every 30 seconds, or
        # the ledger becomes unreadable and the real events get buried.
        enforcer = Enforcer(POLICY, nft=FakeNft(), log=self.log)
        enforcer.apply(now=MONDAY_10AM)
        enforcer.apply(now=MONDAY_10AM)
        enforcer.apply(now=MONDAY_10AM)
        changes = [k for k in (e.kind for e in self.log.events())
                   if k == audit.ENFORCEMENT_CHANGED]
        self.assertEqual(len(changes), 1)

    def test_failing_closed_is_recorded(self):
        enforcer = Enforcer(POLICY, nft=FakeNft(fail_times=1), log=self.log)
        result = enforcer.apply(now=MONDAY_10AM)
        self.assertFalse(result.ok)
        entry = self.log.last(audit.FAILED_CLOSED)
        self.assertIsNotNone(entry)
        self.assertIn("reason", entry.detail)

    def test_a_lasting_failure_is_recorded_once(self):
        # Every tick fails the same way and the panic rules load each time:
        # one record for the failure, not one per tick.
        panic = ruleset.build_panic(POLICY)

        class OnlyThePanicRulesLoad(FakeNft):
            def apply(self, text):
                if text != panic:
                    raise EnforcementError("simulated nft failure")
                super().apply(text)

        enforcer = Enforcer(POLICY, nft=OnlyThePanicRulesLoad(), log=self.log)
        for _ in range(3):
            self.assertFalse(enforcer.apply(now=MONDAY_10AM).ok)
        failures = [e for e in self.log.events() if e.kind == audit.FAILED_CLOSED]
        self.assertEqual(len(failures), 1)

    def test_no_ledger_configured_still_enforces(self):
        # The record is valuable, but losing it must never change what the
        # firewall does.
        result = Enforcer(POLICY, nft=FakeNft(), log=None).apply(now=MONDAY_10AM)
        self.assertEqual(result.blocked, frozenset({"laptop"}))



class AnyFailureFailsClosed(unittest.TestCase):
    """Only EnforcementError used to fail closed. A UnicodeEncodeError from
    nft.check, or any error while building the rules, escaped apply(): the
    daemon logged it every tick with nothing loaded at all. Found by the third
    adversarial review."""

    def test_an_unexpected_error_from_nft_still_loads_the_panic_rules(self):
        class Garbled(FakeNft):
            def check(self, ruleset):
                if "Blocked" in ruleset:
                    raise UnicodeEncodeError("utf-8", "\ud800", 0, 1, "surrogates not allowed")
        nft = Garbled()
        result = Enforcer(POLICY, nft=nft).apply(now=MONDAY_10AM)
        self.assertFalse(result.ok)
        self.assertTrue(nft.applied, "nothing was loaded at all")
        self.assertIn("drop", nft.applied[-1])

    def test_an_error_while_building_the_rules_fails_closed(self):
        nft = FakeNft()
        enforcer = Enforcer(POLICY, nft=nft)
        enforcer.desired = lambda *a, **k: (_ for _ in ()).throw(TypeError("boom"))
        result = enforcer.apply(now=MONDAY_10AM)
        self.assertFalse(result.ok)
        self.assertTrue(nft.applied, "nothing was loaded at all")


class AFailureToSpawnIsAnEnforcementError(unittest.TestCase):
    """fork() fails with EAGAIN or ENOMEM when the box is out of threads or
    memory. That OSError used to escape the fallback's handler, losing the
    'network state is unknown' report and its recovery line."""

    def spawn_fails(self):
        exhausted = OSError(errno.EAGAIN, "Resource temporarily unavailable")
        return mock.patch("subprocess.run", side_effect=exhausted)

    def test_proc_reports_it_as_enforcement_failing(self):
        with self.spawn_fails():
            with self.assertRaises(EnforcementError) as caught:
                proc.run(["nft", "list", "ruleset"])
        self.assertIn("could not start", str(caught.exception))

    def test_the_fallback_reports_unknown_state_rather_than_crashing(self):
        nft = Nft()
        with self.spawn_fails(), mock.patch.object(proc, "exists", return_value=True):
            with self.assertLogs("tidegate.enforcer", level="ERROR"):
                with self.assertRaises(EnforcementError) as caught:
                    Enforcer(POLICY, nft=nft).apply(now=MONDAY_10AM)
        self.assertIn("Network state is unknown", str(caught.exception))


class APanicRulesetThatCannotBeBuiltStillBlocks(unittest.TestCase):
    """build_panic shares build()'s code, so whatever broke the normal rules
    could break the fallback too, and then nothing was loaded at all."""

    def test_it_falls_back_to_dropping_all_forwarded_traffic(self):
        nft = FakeNft()
        broken = EnforcementError("refusing to write unsafe client keys")
        with mock.patch.object(ruleset, "build", side_effect=broken):
            with self.assertLogs("tidegate.enforcer", level="ERROR"):
                result = Enforcer(POLICY, nft=nft).apply(now=MONDAY_10AM)
        self.assertFalse(result.ok)
        self.assertTrue(nft.applied, "nothing was loaded at all")
        self.assertIn("policy drop;", nft.applied[-1])


class AnUnreadableBlocklistIsOnlyAWarning(unittest.TestCase):
    def test_a_decode_error_from_the_dns_writer_does_not_escape_apply(self):
        class Garbled:
            def write(self, policy, *, active):
                raise UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid start byte")

        with self.assertLogs("tidegate.enforcer", level="WARNING"):
            result = Enforcer(POLICY, nft=FakeNft(), dns_writer=Garbled()).apply(
                now=MONDAY_10AM
            )
        self.assertTrue(result.ok)



#: POLICY's window, but for every client: the only kind that reaches a
#: device the policy does not list.
EVERYONE = parse({
    "version": 1, "timezone": "UTC",
    "clients": {"phone": {"label": "iPhone", "mac": "aa:bb:cc:dd:ee:ff"},
                "laptop": {"label": "MacBook", "mac": "11:22:33:44:55:66"}},
    "windows": [{"name": "deep work", "mode": "block_all", "days": ["mon"],
                 "start": "09:00", "end": "12:00"}],
})


class UnknownDevicesFollowWindowsForEveryClient(unittest.TestCase):
    def applied(self, policy, now, **kwargs):
        nft = FakeNft()
        result = Enforcer(policy, nft=nft, **kwargs).apply(now=now)
        return result, nft.applied[-1]

    def test_dropped_inside_a_window_for_every_client(self):
        result, text = self.applied(EVERYONE, MONDAY_10AM, unknown_devices_on="br-lan")
        self.assertIn('iifname "br-lan"', text)
        self.assertIn("devices not in the policy", result.summary())

    def test_left_alone_outside_it(self):
        _, text = self.applied(EVERYONE, MONDAY_1PM, unknown_devices_on="br-lan")
        self.assertNotIn("iifname", text)

    def test_left_alone_by_a_window_that_names_its_clients(self):
        _, text = self.applied(POLICY, MONDAY_10AM, unknown_devices_on="br-lan")
        self.assertNotIn("iifname", text)

    def test_left_alone_when_the_flag_is_off(self):
        _, text = self.applied(EVERYONE, MONDAY_10AM)
        self.assertNotIn("iifname", text)

    def test_the_panic_ruleset_keeps_them_blocked(self):
        nft = FakeNft(fail_times=1)
        with self.assertLogs("tidegate.enforcer", level="ERROR"):
            Enforcer(EVERYONE, nft=nft, unknown_devices_on="br-lan").apply(now=MONDAY_1PM)
        self.assertIn('iifname "br-lan"', nft.applied[-1])


class OpenConnectionsEndWhenABlockStarts(unittest.TestCase):
    """B2: with flow offloading, a connection open before a window skips our
    rules. The enforcer asks for a client's connections to be ended once, at
    the tick its block starts -- not every tick, which would cut a client's
    connections every 30 seconds for no gain."""

    class RecordingConntrack:
        def __init__(self, events, fail=False):
            self.calls = []
            self.events = events
            self.fail = fail

        def end_connections(self, policy, client_keys):
            self.events.append("conntrack")
            self.calls.append(frozenset(client_keys))
            if self.fail:
                raise EnforcementError("conntrack exploded")

    def setUp(self):
        self.events = []
        nft = FakeNft()
        original_apply = nft.apply

        def apply(text):
            original_apply(text)
            self.events.append("nft")

        nft.apply = apply
        self.nft = nft
        self.conntrack = self.RecordingConntrack(self.events)
        self.enforcer = Enforcer(POLICY, nft=nft, conntrack=self.conntrack)

    def test_at_the_window_start(self):
        self.enforcer.apply(now=MONDAY_10AM)
        self.assertEqual(self.conntrack.calls, [frozenset({"laptop"})])

    def test_not_on_every_tick_of_the_same_window(self):
        self.enforcer.apply(now=MONDAY_10AM)
        self.enforcer.apply(now=MONDAY_10AM)
        self.enforcer.apply(now=datetime(2026, 12, 7, 11, 0, tzinfo=timezone.utc))
        self.assertEqual(len(self.conntrack.calls), 1)

    def test_not_while_nothing_is_blocked(self):
        self.enforcer.apply(now=MONDAY_1PM)
        self.assertEqual(self.conntrack.calls, [])

    def test_again_when_the_next_window_starts(self):
        self.enforcer.apply(now=MONDAY_10AM)
        self.enforcer.apply(now=MONDAY_1PM)
        self.enforcer.apply(now=datetime(2026, 12, 14, 10, 0, tzinfo=timezone.utc))
        self.assertEqual(len(self.conntrack.calls), 2)

    def test_only_after_the_drop_is_loaded(self):
        # Ended first, a connection could simply reopen before the rule lands.
        self.enforcer.apply(now=MONDAY_10AM)
        self.assertEqual(self.events, ["nft", "conntrack"])

    def test_a_failure_never_fails_the_block(self):
        self.conntrack.fail = True
        with self.assertLogs("tidegate.enforcer", level="WARNING") as logged:
            result = self.enforcer.apply(now=MONDAY_10AM)
        self.assertTrue(result.ok)
        self.assertIn("conntrack exploded", logged.output[0])

    def test_a_panic_ends_the_newly_blocked_too(self):
        enforcer = Enforcer(POLICY, nft=FakeNft(fail_times=1), conntrack=self.conntrack)
        with self.assertLogs("tidegate.enforcer", level="ERROR"):
            enforcer.apply(now=MONDAY_1PM)
        self.assertEqual(self.conntrack.calls, [frozenset({"phone", "laptop"})])


if __name__ == "__main__":
    unittest.main()
