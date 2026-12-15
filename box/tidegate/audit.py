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
        #: count()'s cache: which file (device, inode), how far into it the
        #: counts go (a line boundary), and the counts up to there.
        self._counted_file: tuple | None = None
        self._counted_to = 0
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

    def _lines(self, offset: int = 0) -> Iterator[tuple[int, bytes]]:
        """(number, raw line) from byte `offset`, one at a time. The one place
        the file is read, so `events` and `count` cannot disagree about what
        is in it. Streamed: reading the whole file into a list cost 64 MB at
        100k lines, on every status page load."""
        try:
            # Binary lines split on b"\n" only — never str.splitlines(),
            # which also breaks on \x0b, \x0c, \x1c-\x1e, \x85 and U+2028/9. A
            # flipped bit (0x0A to 0x0B) or a U+2028 inside a JSON string then
            # gave this layer a different count from the Mac's, for the same
            # file. Pinned by shared/conformance/ledger-cases.json.
            with self.path.open("rb") as handle:
                handle.seek(offset)
                for number, raw in enumerate(handle, 1):
                    yield number, raw
        except FileNotFoundError:
            return
        except OSError as exc:
            logger.warning("could not read audit log: %s", exc)

    def _records(self) -> Iterator[dict]:
        """Every line that parses as a JSON object."""
        for number, raw in self._lines():
            data = _parse_line(raw, number)
            if data is not None:
                yield data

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

        Every kind is counted in one pass and kept. After an append only the
        new lines are read (docs/09 B9: a full re-read after every line cost
        0.5 s of CPU at 100k lines). A different file, or a shorter one, is
        counted again from the start.

        BYPASS: a line rewritten in place, above what was already counted,
        is not seen until the service restarts. The ledger is append-only and
        root's; such an edit can only lower the true count, and the floor
        keeps the higher one.
        """
        file = _identity(self.path)
        if file is None:
            return 0
        identity, size = file
        with self._cache_lock:
            if self._counted_file == identity and size >= self._counted_to:
                start, counts = self._counted_to, Counter(self._counts)
            else:
                start, counts = 0, Counter()
        added, end, partial = self._count_from(start)
        counts += added
        with self._cache_lock:
            self._counted_file, self._counted_to, self._counts = identity, end, counts
        # A last line still being written counts if it already parses, as it
        # does for a full read, but is not saved: it is read again whole.
        return counts[kind] + (1 if partial == kind else 0)

    def _count_from(self, offset: int) -> tuple[Counter[str], int, str | None]:
        """Kinds in the complete lines from `offset`, where the last complete
        line ends, and the kind of a final line with no newline yet."""
        counts: Counter[str] = Counter()
        end, partial = offset, None
        for number, raw in self._lines(offset):
            data = _parse_line(raw, number)
            kind = data.get("kind") if data is not None else None
            if not raw.endswith(b"\n"):
                partial = kind if isinstance(kind, str) else None
                break
            end += len(raw)
            if isinstance(kind, str):
                counts[kind] += 1
        return counts, end, partial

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


def _identity(path: Path) -> tuple[tuple, int] | None:
    """Which file this is (device, inode: a replacement changes it) and its
    size. None when it cannot be read."""
    try:
        info = os.stat(path)
    except OSError:
        return None
    return (info.st_dev, info.st_ino), info.st_size
