# audit — an append-only record of what the blocker did.
#
# Two jobs:
#
# 1. A commitment device needs a history. "Did I spend three emergencies this
#    week?" is not answerable from current state alone, and the honest answer
#    is the point of the exercise.
#
# 2. It is half of the lifetime emergency count, not just a record of it.
#    lock.json holds that count and has to be writable by root, so deleting it
#    would refill the one hard limit in the system. Because this log is only
#    ever appended to, Lock._floored takes the HIGHER of the two numbers and
#    writes it back — so a reset buys nothing, and `doctor` still reports that
#    it happened. Deleting both files is what it would take.
#
# BYPASS: this file is deletable too. Nothing on a box you control is
# tamper-proof. What it buys is that quietly resetting the count now takes two
# deliberate deletions rather than one, and leaves an obvious gap if you keep
# backups. Treat it as an honest ledger, not a vault.

from __future__ import annotations

import json
import logging
import os
import threading
from collections import Counter
from collections.abc import Iterator
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path

logger = logging.getLogger(__name__)

#: On persistent storage everywhere, which /var/lib is not: on OpenWrt /var is
#: a symlink to /tmp, which is RAM. This file floors the lifetime emergency
#: count, so in RAM every reboot refilled the allowance — measured: two left
#: before a reboot, three after. Written only when something happens, never
#: per tick, so keeping it on a router's flash costs nothing in wear.
DEFAULT_PATH = Path("/etc/tidegate/audit.jsonl")

# Event names. Strings rather than an enum because they are written to disk and
# read back by later versions, so the wire value is the thing that matters.
UNLOCK_REQUESTED = "unlock_requested"
UNLOCK_CONFIRMED = "unlock_confirmed"
UNLOCK_CANCELLED = "unlock_cancelled"
EMERGENCY_USED = "emergency_used"
ENFORCEMENT_CHANGED = "enforcement_changed"
FAILED_CLOSED = "failed_closed"
#: Enforcement torn down. `forced` in the detail means it happened while a
#: block was in force, i.e. it was an unlock that skipped the wait.
ENFORCEMENT_CLEARED = "enforcement_cleared"

#: Our table was gone from the kernel when we expected it to be there, and we
#: put it back. One command does it (`nft delete table inet tidegate`), but a
#: crash or an unlucky reboot can too, so the message reports what was seen and
#: names no culprit. Without this the daemon restores it silently, and
#: enforcement can be switched off in bursts leaving no trace.
ENFORCEMENT_RESTORED = "enforcement_restored"

#: The scheduler loaded a policy looser somewhere than the one it ran before
#: (strictness.py names how). The installer gates a change during a block,
#: but root can edit the file and restart the service by hand; this is the
#: record that leaves. Same wire name on the Mac.
POLICY_LOOSENED = "policy_loosened"


@dataclass(frozen=True)
class Event:
    at: datetime
    kind: str
    detail: dict


class AuditLog:
    """JSON Lines, one event per line, opened in append mode every time.

    Append mode rather than a held handle so a crash can't lose buffered
    events, and so several processes (the scheduler and a CLI invocation) can
    write without coordinating.
    """

    def __init__(self, path: Path | str = DEFAULT_PATH, *, dry_run: bool = False):
        self.path = Path(path)
        self.dry_run = dry_run
        #: count()'s cache: the file signature the counts were taken at.
        self._counted_for: tuple | None = None
        self._counts: Counter[str] = Counter()
        self._cache_lock = threading.Lock()

    def record(self, kind: str, at: datetime, **detail) -> None:
        """Append one event.

        Never raises: losing an audit line must not stop enforcement, and the
        caller is usually in the middle of applying rules. Failures are logged.
        """
        if self.dry_run:
            return
        line = json.dumps(
            {"at": at.isoformat(), "kind": kind, **detail},
            sort_keys=True,
            default=str,
        )
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with self.path.open("a", encoding="utf-8") as handle:
                handle.write(line + "\n")
        except OSError as exc:
            logger.warning("could not write audit event %s: %s", kind, exc)

    def _records(self) -> Iterator[dict]:
        """Every line that parses as a JSON object, one at a time. The one
        place the file is read, so `events` and `count` cannot disagree about
        what is in it. Streamed: reading the whole file into a list cost
        64 MB at 100k lines, on every status page load."""
        try:
            # Binary lines split on b"\n" only — never str.splitlines(),
            # which also breaks on \x0b, \x0c, \x1c-\x1e, \x85 and U+2028/9. A
            # flipped bit (0x0A to 0x0B) or a U+2028 inside a JSON string then
            # gave this layer a different count from the Mac's, for the same
            # file. Pinned by shared/conformance/ledger-cases.json.
            with self.path.open("rb") as handle:
                for number, raw in enumerate(handle, 1):
                    data = _parse_line(raw, number)
                    if data is not None:
                        yield data
        except FileNotFoundError:
            return
        except OSError as exc:
            logger.warning("could not read audit log: %s", exc)

    def events(self) -> list[Event]:
        """Every event whose timestamp is readable. A truncated last line
        shouldn't hide the history before it."""
        events: list[Event] = []
        for data in self._records():
            try:
                events.append(
                    Event(
                        at=datetime.fromisoformat(data["at"]),
                        kind=str(data["kind"]),
                        detail={k: v for k, v in data.items() if k not in ("at", "kind")},
                    )
                )
            except (KeyError, TypeError, ValueError):
                logger.warning("skipping audit event with an unreadable timestamp")
        return events

    def count(self, kind: str) -> int:
        """How many records of this kind, including any whose timestamp is
        damaged. This is what floors the emergency allowance, and there the
        timestamp is display: the kind is what was spent. Over-counting is the
        safe direction — and it is what the Mac's ledger counts for the same
        file, so the two layers agree.

        Every kind is counted in one pass and kept until the file changes:
        the floor is asked on every tick, transaction and status page load.
        """
        signature = _signature(self.path)
        with self._cache_lock:
            if signature is not None and self._counted_for == signature:
                return self._counts[kind]
        # Stat first, read second: lines appended in between are counted
        # under the older signature, which only ever over-counts, and the
        # next call sees a new signature and counts again.
        counts: Counter[str] = Counter(
            data["kind"] for data in self._records() if isinstance(data.get("kind"), str)
        )
        with self._cache_lock:
            self._counted_for, self._counts = signature, counts
        return counts[kind]

    def last(self, *kinds: str) -> Event | None:
        """Most recent event of any of `kinds`, or None.

        Order is file order, not timestamp order: the log is append-only,
        so a line later in the file was written later even if a clock
        change made its timestamp look earlier.
        """
        for event in reversed(self.events()):
            if event.kind in kinds:
                return event
        return None


def _parse_line(raw: bytes, number: int) -> dict | None:
    """One ledger line as a JSON object, or None if it is blank or is not one."""
    # errors="replace": a corrupt byte damages one line instead of raising
    # for the whole file — which used to stop the daemon before its first
    # apply and hide every event. A "\r" left by CRLF is JSON whitespace.
    line = raw.decode("utf-8", errors="replace")
    if not line.strip():
        return None
    try:
        data = json.loads(line)
    # ValueError covers JSONDecodeError and a number too long to convert;
    # RecursionError, nesting deeper than the stack. One such line once
    # stopped doctor and every unlock, emergencies included.
    except (ValueError, RecursionError):
        logger.warning("skipping unreadable audit line %d", number)
        return None
    return data if isinstance(data, dict) else None


def _signature(path: Path) -> tuple | None:
    """What changes whenever the file does: an append moves the size, a
    replacement the inode. None when it cannot be read, so nothing is cached."""
    try:
        info = os.stat(path)
    except OSError:
        return None
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns)
