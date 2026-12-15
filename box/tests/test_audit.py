# Audit log tests.
#
# The log exists so that resetting the lock store is detectable, so the
# property that matters is that it only ever grows, and that a damaged line
# can't hide the history around it.

import logging
import os
import tempfile
import unittest
from unittest import mock
from datetime import datetime, timedelta, timezone
from pathlib import Path

from tidegate import audit

T0 = datetime(2026, 12, 7, 9, 0, tzinfo=timezone.utc)


class Recording(unittest.TestCase):
    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.path = Path(self._dir.name) / "audit.jsonl"
        self.log = audit.AuditLog(self.path)

    def tearDown(self):
        self._dir.cleanup()

    def test_records_and_reads_back(self):
        self.log.record(audit.EMERGENCY_USED, T0, used_total=1)
        events = self.log.events()
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0].kind, audit.EMERGENCY_USED)
        self.assertEqual(events[0].detail["used_total"], 1)

    def test_appends_rather_than_replacing(self):
        for index in range(3):
            self.log.record(audit.EMERGENCY_USED, T0 + timedelta(hours=index))
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 3)

    def test_counts_only_the_requested_kind(self):
        self.log.record(audit.EMERGENCY_USED, T0)
        self.log.record(audit.UNLOCK_REQUESTED, T0)
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 1)

    def test_missing_file_is_empty_not_an_error(self):
        self.assertEqual(audit.AuditLog(self.path / "nope").events(), [])

    def test_one_corrupt_line_does_not_hide_the_others(self):
        # A truncated final write is the realistic case, and it must not cost
        # us the record of everything before it.
        self.log.record(audit.EMERGENCY_USED, T0)
        with self.path.open("a") as handle:
            handle.write("{ truncated\n")
        self.log.record(audit.EMERGENCY_USED, T0 + timedelta(hours=1))
        with self.assertLogs("tidegate.audit", level="WARNING"):
            self.assertEqual(self.log.count(audit.EMERGENCY_USED), 2)

    def test_a_write_failure_never_raises(self):
        # The caller is usually mid-apply; losing a log line must not stop
        # enforcement.
        blocked = audit.AuditLog(Path("/proc/nonexistent/audit.jsonl"))
        with self.assertLogs("tidegate.audit", level="WARNING"):
            blocked.record(audit.EMERGENCY_USED, T0)

    def test_dry_run_writes_nothing(self):
        audit.AuditLog(self.path, dry_run=True).record(audit.EMERGENCY_USED, T0)
        self.assertFalse(self.path.exists())

    def test_sets_are_serialised_not_rejected(self):
        # scope arrives as a sorted list from Lock, but `default=str` is the
        # backstop for anything else non-JSON that slips in.
        self.log.record(audit.UNLOCK_REQUESTED, T0, scope=["laptop"])
        self.assertEqual(self.log.events()[0].detail["scope"], ["laptop"])


class CountingIsCheap(unittest.TestCase):
    """count() floors the emergency allowance on every tick, transaction and
    status page load. It read and parsed the whole file into a list each
    time: 64 MB at 100k lines, which an unauthenticated button loop could
    write, and 8 page loads at once reached 332 MB on a 128 MB router."""

    #: A request and a cancel: what the button loop wrote.
    NOISE = (b'{"at": "2026-12-14T17:24:13.933595-05:00", "kind": "unlock_requested", '
             b'"scope": null}\n'
             b'{"at": "2026-12-14T17:24:13.950704-05:00", "kind": "unlock_cancelled"}\n')

    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.addCleanup(self._dir.cleanup)
        self.path = Path(self._dir.name) / "audit.jsonl"
        self.log = audit.AuditLog(self.path)

    def test_memory_does_not_grow_with_the_file(self):
        import tracemalloc
        self.path.write_bytes(self.NOISE * 10_000)  # 20k lines, 1.6 MB
        tracemalloc.start()
        try:
            self.assertEqual(self.log.count(audit.EMERGENCY_USED), 0)
            _now, peak = tracemalloc.get_traced_memory()
        finally:
            tracemalloc.stop()
        # Measured ~10 MB when it read the file into a list; streamed, a few KB.
        self.assertLess(peak, 1_000_000)

    def test_an_unchanged_file_is_not_read_again(self):
        self.log.record(audit.EMERGENCY_USED, T0)
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 1)
        with mock.patch.object(audit, "_parse_line") as parse:
            self.assertEqual(self.log.count(audit.EMERGENCY_USED), 1)
            self.assertEqual(self.log.count(audit.UNLOCK_REQUESTED), 0)
        parse.assert_not_called()

    def test_a_new_line_is_counted_at_once(self):
        # The cache must never hide a spent emergency: that would refill it.
        self.log.record(audit.EMERGENCY_USED, T0)
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 1)
        self.log.record(audit.EMERGENCY_USED, T0)
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 2)

    def test_a_replaced_file_is_counted_again(self):
        self.log.record(audit.EMERGENCY_USED, T0)
        self.log.count(audit.EMERGENCY_USED)
        replacement = self.path.with_name("new.jsonl")
        replacement.write_text(
            '{"at": "2026-12-07T09:00:00+00:00", "kind": "emergency_used"}\n' * 3)
        os.replace(replacement, self.path)
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 3)

    def test_an_append_reads_only_the_new_lines(self):
        # B9: a full re-read after every line cost 0.5 s of CPU at 100k lines.
        self.path.write_bytes(self.NOISE * 1000)
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 0)
        self.log.record(audit.EMERGENCY_USED, T0)
        with mock.patch.object(audit, "_parse_line", wraps=audit._parse_line) as parse:
            self.assertEqual(self.log.count(audit.EMERGENCY_USED), 1)
        self.assertEqual(parse.call_count, 1, "only the appended line")

    def test_a_line_still_being_written_is_counted_once(self):
        # Counted if it already parses, as a full read does (the Mac agrees,
        # ledger-cases.json), and not again once its newline arrives.
        line = b'{"at": "2026-12-07T09:00:00+00:00", "kind": "emergency_used"}'
        self.path.write_bytes(line)
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 1)
        with self.path.open("ab") as handle:
            handle.write(b"\n")
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 1)
        self.log.record(audit.EMERGENCY_USED, T0)
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 2)

    def test_a_shorter_file_is_counted_again(self):
        self.log.record(audit.EMERGENCY_USED, T0)
        self.log.record(audit.EMERGENCY_USED, T0)
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 2)
        with self.path.open("r+b") as handle:
            handle.truncate(0)
            handle.write(b'{"at": "2026-12-07T09:00:00+00:00", "kind": "emergency_used"}\n')
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 1)

    def test_a_kind_that_is_not_a_string_is_skipped_not_fatal(self):
        self.path.write_text('{"kind": ["emergency_used"]}\n{"kind": "emergency_used"}\n')
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 1)


class LockWritesToTheLedger(unittest.TestCase):
    """The integration that matters: spending an emergency must leave a trace
    outside the file that holds the count."""

    def setUp(self):
        from tidegate.lock import Instant, Lock, LockStore
        from tidegate.policy import LockSettings

        self._dir = tempfile.TemporaryDirectory()
        root = Path(self._dir.name)
        self.log = audit.AuditLog(root / "audit.jsonl")
        self.lock = Lock(
            LockSettings(unlock_delay_minutes=15, emergency_allowance=2),
            LockStore(root / "lock.json"),
            self.log,
        )
        self.store_path = root / "lock.json"
        self.instant = Instant.at(T0, 1000.0)
        logging.getLogger("tidegate.lock").setLevel(logging.CRITICAL)

    def tearDown(self):
        self._dir.cleanup()
        logging.getLogger("tidegate.lock").setLevel(logging.NOTSET)

    def test_emergency_is_recorded(self):
        self.lock.emergency(self.instant)
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 1)

    def test_request_and_cancel_are_recorded(self):
        self.lock.request(self.instant)
        self.lock.cancel(self.instant)
        self.assertEqual(self.log.count(audit.UNLOCK_REQUESTED), 1)
        self.assertEqual(self.log.count(audit.UNLOCK_CANCELLED), 1)

    def test_ledger_outlives_the_lock_store(self):
        # The whole point: deleting the store refills the allowance, and the
        # log is what makes that visible.
        self.lock.emergency(self.instant)
        self.store_path.unlink()
        self.assertEqual(self.lock.store.load().emergencies_used, 0)
        self.assertEqual(self.log.count(audit.EMERGENCY_USED), 1)


if __name__ == "__main__":
    unittest.main()
