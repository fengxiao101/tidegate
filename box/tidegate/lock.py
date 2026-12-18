# lock — the commitment layer. This is the actual product.
#
# Blocking traffic is easy (ruleset.py is ~150 lines). What makes a blocker
# work is that lifting it costs something. The research bears this out: Brick
# and Unpluq block nothing themselves, they just put the key out of reach.
#
# The mechanic, and why each part exists:
#
#   request -> WAITING -> CONFIRMABLE -> confirm -> GRANTED -> (expires) -> IDLE
#
#   WAITING       An enforced delay. The impulse has to outlast it.
#   CONFIRMABLE   A short window where you *may* unlock, but must ask again.
#                 Deliberately not auto-granting: if the unlock just arrived on
#                 its own you'd get unblocked while distracted, having
#                 committed to nothing. Acting again means the want has to
#                 survive the wait.
#   GRANTED       Bounded. An unbounded unlock is just "off".
#   expiry        Miss the confirm window and the request dies. Starting over
#                 costs the full delay again — that's the price.
#
# The wait only counts while there is a block to lift. A request is refused
# when nothing in its scope is blocked, and a pending one is dropped once that
# becomes true. Otherwise the wait could be served in advance: request at
# 21:44, confirm at 22:03, and a 22:00 block is lifted for half an hour having
# cost no waiting while anything was blocked. Dropping rather than pausing
# keeps the rule to one sentence: a pending request exists only during a
# block, so all of its wait was spent in one. (Lock.restricted_at.)
#
# Emergencies skip the delay but are counted and finite, so the escape hatch
# can't quietly become the normal path.
#
# == Why time here is monotonic, not wall-clock ==
#
# A wait measured against the wall clock is defeated by setting the clock
# forward, and root on the box can do that. So every deadline is measured in
# *monotonic* seconds — time.monotonic() counts from boot, is shared across
# processes on the same boot, and cannot be moved by changing the date. Wall
# timestamps are kept for display only.
#
# This also makes the wait hold when nothing is watching: an earlier design
# measured observed time via scheduler heartbeats, which meant a box with no
# scheduler running could never mature a request at all.
#
# A reboot resets the monotonic clock, so a reboot while waiting restarts the
# wait, and a reboot while unlocked ends the unlock. Both fail in the safe
# direction, and rebooting to escape a wait therefore costs you the wait.
#
# GOTCHA: on Linux time.monotonic() does not advance while the machine is
# suspended. For an always-on box that's what we want. On a laptop, a long
# sleep would pause a pending wait rather than serve it.

from __future__ import annotations

import contextlib
import fcntl
import functools
import json
import logging
import os
import subprocess
import time
from collections.abc import Callable
from dataclasses import dataclass, replace
from datetime import datetime, timedelta
from enum import Enum
from pathlib import Path

from . import audit, files, schedule
from .errors import TidegateError
from .policy import LockSettings

logger = logging.getLogger(__name__)

DEFAULT_STORE_PATH = Path("/var/lib/tidegate/lock.json")


class LockError(TidegateError):
    """An unlock action that doesn't apply in the current phase."""


class Phase(Enum):
    IDLE = "idle"
    WAITING = "waiting"
    CONFIRMABLE = "confirmable"
    GRANTED = "granted"


@dataclass(frozen=True)
class Instant:
    """A paired reading of both clocks.

    Taken together so that one call site can't read the wall clock and the
    monotonic clock at slightly different moments. `wall` is for display and
    for the schedule; `monotonic` is what every deadline is measured against.
    """

    wall: datetime
    monotonic: float
    #: Which boot this reading belongs to. The monotonic clock restarts at
    #: every boot, so a monotonic value means nothing without this.
    boot: str

    @staticmethod
    def now(wall: datetime) -> Instant:
        """Pair a wall reading (from schedule.local_now) with the real
        monotonic clock and the current boot."""
        if wall.tzinfo is None:
            raise LockError(
                "wall time must be timezone-aware; use schedule.local_now(policy)"
            )
        return Instant(wall=wall, monotonic=time.monotonic(), boot=current_boot_id())

    @staticmethod
    def at(wall: datetime, monotonic: float, boot: str = "boot-1") -> Instant:
        """Construct an arbitrary reading. For tests, which need to drive the
        monotonic clock rather than wait for it."""
        if wall.tzinfo is None:
            raise LockError("wall time must be timezone-aware")
        return Instant(wall=wall, monotonic=monotonic, boot=boot)


#: Linux mints a fresh UUID here at every boot. Present on OpenWrt too.
_BOOT_ID_PATH = Path("/proc/sys/kernel/random/boot_id")


@functools.cache
def current_boot_id() -> str:
    """An identifier that changes at every boot and at nothing else.

    Cached: a process cannot outlive the boot it started in. "" when no
    source exists, which degrades to the uptime-went-backwards rule alone
    rather than to "every reading is a new boot".
    """
    try:
        return _BOOT_ID_PATH.read_text(encoding="ascii").strip()
    except OSError:
        pass
    # macOS, where this code runs only in development.
    try:
        result = subprocess.run(
            ["sysctl", "-n", "kern.bootsessionuuid"],
            capture_output=True, text=True, timeout=2, check=False,
        )
        return result.stdout.strip() if result.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        return ""


@dataclass(frozen=True)
class PendingRequest:
    #: Wall time the request was made. Display only.
    requested_at: datetime
    #: Monotonic reading when the request was made. The authoritative baseline.
    monotonic_at_request: float
    #: The boot that reading belongs to. None only in a state file written
    #: before boots were recorded, which is treated as a reboot.
    boot_at_request: str | None
    #: Monotonic seconds that must elapse before the request may be confirmed.
    required_seconds: float
    #: Monotonic seconds after maturity during which confirming is allowed.
    confirm_window_seconds: float
    #: None means every client.
    scope: frozenset[str] | None

    def elapsed(self, instant: Instant) -> float:
        return instant.monotonic - self.monotonic_at_request

    @property
    def lapses_after(self) -> float:
        """Elapsed seconds at which it can no longer be confirmed: the wait,
        then the confirm window."""
        return self.required_seconds + self.confirm_window_seconds


@dataclass(frozen=True)
class Grant:
    #: Wall time the unlock was granted. Display only.
    granted_at: datetime
    monotonic_at_grant: float
    boot_at_grant: str | None
    duration_seconds: float
    scope: frozenset[str] | None
    #: True if an emergency allowance paid for this, for honest reporting.
    emergency: bool

    def elapsed(self, instant: Instant) -> float:
        return instant.monotonic - self.monotonic_at_grant


@dataclass(frozen=True)
class LockState:
    pending: PendingRequest | None = None
    grant: Grant | None = None
    #: Lifetime count, never reset by this code. If it reset on a schedule the
    #: allowance would stop being a real limit.
    emergencies_used: int = 0
    #: Wall time of the last operation, for diagnostics only. Never decides
    #: anything, so a change to it alone is not worth a write (see
    #: LockStore.transaction): it is current as of the last real transition.
    last_seen_at: datetime | None = None


# --- reboot detection -------------------------------------------------------


def _rebooted_since(
    baseline_monotonic: float, baseline_boot: str | None, instant: Instant
) -> bool:
    """Whether a reboot separates the baseline from this reading.

    Either signal is enough. The boot identifier changing is the one that
    matters: "uptime went backwards" alone misses every reboot where the new
    boot's uptime at the first check is already past the old reading. That
    used to carry an unlock grant across a reboot, so one emergency could be
    stretched indefinitely by power-cycling the box. Uptime going backwards
    stays as the second signal, for a platform with no boot identifier.

    A baseline with no boot recorded comes from an older state file; treating
    it as a reboot restarts a wait or ends a grant, the safe direction.
    """
    if baseline_boot is None or baseline_boot != instant.boot:
        return True
    return instant.monotonic < baseline_monotonic


def reconcile(state: LockState, instant: Instant) -> LockState:
    """Drop or restart records the clocks say are no longer valid.

    Called before every read and every transition, so stored state and reality
    never disagree. Three things happen here:
      - a matured-and-expired request is cleared
      - an expired grant is cleared
      - a reboot while waiting restarts the wait, and a reboot while unlocked
        ends the unlock
    """
    pending = state.pending
    grant = state.grant

    if pending is not None:
        if _rebooted_since(pending.monotonic_at_request, pending.boot_at_request, instant):
            logger.warning("reboot detected while waiting — the wait restarts")
            pending = replace(
                pending,
                requested_at=instant.wall,
                monotonic_at_request=instant.monotonic,
                boot_at_request=instant.boot,
            )
        elif pending.elapsed(instant) >= pending.lapses_after:
            pending = None

    if grant is not None:
        if _rebooted_since(grant.monotonic_at_grant, grant.boot_at_grant, instant):
            logger.warning("reboot detected while unlocked — the unlock ends")
            grant = None
        elif grant.elapsed(instant) >= grant.duration_seconds:
            grant = None

    if pending is state.pending and grant is state.grant:
        return state
    return replace(state, pending=pending, grant=grant)


# --- phase ------------------------------------------------------------------
#
# Derived from the stored readings rather than stored alongside them. A stored
# phase could disagree with its own timestamps, and then there'd be two answers
# to "what is happening right now".
#
# Every read below reconciles first and reads only the reconciled record:
# reconcile is the ONE place that decides what the clocks did, because a read
# that guarded for itself would be a second copy, and when copies drift the
# one saying "still unlocked" wins. It is idempotent, so calling it twice is safe.


def phase_of(state: LockState, instant: Instant) -> Phase:
    state = reconcile(state, instant)
    # After reconciling, mere presence is the answer: a dead grant or a lapsed
    # request is already gone.
    if state.grant is not None:
        return Phase.GRANTED
    if state.pending is not None:
        if state.pending.elapsed(instant) < state.pending.required_seconds:
            return Phase.WAITING
        return Phase.CONFIRMABLE
    return Phase.IDLE


def remaining_seconds(state: LockState, instant: Instant) -> float | None:
    """Monotonic seconds until the current phase ends, if it ends."""
    state = reconcile(state, instant)
    phase = phase_of(state, instant)
    if phase is Phase.WAITING and state.pending is not None:
        return state.pending.required_seconds - state.pending.elapsed(instant)
    if phase is Phase.CONFIRMABLE and state.pending is not None:
        return state.pending.lapses_after - state.pending.elapsed(instant)
    if phase is Phase.GRANTED and state.grant is not None:
        return state.grant.duration_seconds - state.grant.elapsed(instant)
    return None


def deadline_of(state: LockState, instant: Instant) -> datetime | None:
    """Wall time the current phase ends, for display.

    Computed from the remaining monotonic seconds rather than read from a
    stored wall timestamp, so it stays right even if the clock was changed.
    """
    remaining = remaining_seconds(state, instant)
    if remaining is None:
        return None
    return instant.wall + timedelta(seconds=max(0.0, remaining))


def is_emergency_grant(state: LockState, instant: Instant) -> bool:
    state = reconcile(state, instant)
    return state.grant is not None and state.grant.emergency


# --- transitions ------------------------------------------------------------
#
# Pure: each takes a state and returns the next one. Persistence is Lock's job.


def begin_request(
    state: LockState,
    settings: LockSettings,
    instant: Instant,
    *,
    scope: frozenset[str] | None = None,
    restricted: frozenset[str] | None = None,
) -> LockState:
    """`restricted`: the clients the schedule blocks now (see the header).
    None where there is no schedule: then any time counts."""
    state = reconcile(state, instant)
    current = phase_of(state, instant)
    if current is not Phase.IDLE:
        raise LockError(f"cannot request an unlock while {current.value}")
    if restricted is not None and not covers_a_block(scope, restricted):
        raise LockError(NOTHING_BLOCKED)
    return replace(
        state,
        last_seen_at=instant.wall,
        pending=PendingRequest(
            requested_at=instant.wall,
            monotonic_at_request=instant.monotonic,
            boot_at_request=instant.boot,
            required_seconds=settings.unlock_delay_minutes * 60,
            confirm_window_seconds=settings.confirm_window_minutes * 60,
            scope=scope,
        ),
    )


def confirm_request(
    state: LockState, settings: LockSettings, instant: Instant
) -> LockState:
    state = reconcile(state, instant)
    current = phase_of(state, instant)
    if current is not Phase.CONFIRMABLE:
        if current is Phase.WAITING:
            left = remaining_seconds(state, instant) or 0
            minutes = schedule.minutes_rounded_up(left)
            raise LockError(f"still waiting — {minutes} minute(s) to go")
        raise LockError(f"nothing to confirm while {current.value}")
    assert state.pending is not None
    return replace(
        state,
        last_seen_at=instant.wall,
        pending=None,
        grant=_grant_from(instant, settings, scope=state.pending.scope, emergency=False),
    )


def cancel_request(state: LockState, instant: Instant) -> LockState:
    state = reconcile(state, instant)
    if state.pending is None:
        raise LockError("no pending unlock request")
    return replace(state, pending=None, last_seen_at=instant.wall)


def spend_emergency(
    state: LockState,
    settings: LockSettings,
    instant: Instant,
    *,
    scope: frozenset[str] | None = None,
) -> LockState:
    state = reconcile(state, instant)
    if emergencies_left(settings, state) == 0:
        raise LockError(
            f"no emergency unlocks left (used all {settings.emergency_allowance})"
        )
    return replace(
        state,
        last_seen_at=instant.wall,
        # Clearing any pending request matters: otherwise it would still be
        # sitting there when the emergency grant expired, ready to confirm.
        pending=None,
        grant=_grant_from(instant, settings, scope=scope, emergency=True),
        emergencies_used=state.emergencies_used + 1,
    )


def _grant_from(
    instant: Instant, settings: LockSettings, *, scope: frozenset[str] | None, emergency: bool
) -> Grant:
    """An unlock starting at `instant`, for the policy's unlock duration."""
    return Grant(
        granted_at=instant.wall,
        monotonic_at_grant=instant.monotonic,
        boot_at_grant=instant.boot,
        duration_seconds=settings.unlock_duration_minutes * 60,
        scope=scope,
        emergency=emergency,
    )


#: Word for word the Mac's (Lock.nothingBlocked): the shared lock fixture
#: matches on it.
NOTHING_BLOCKED = (
    "nothing this unlock would lift is blocked right now, so "
    "there is no wait to serve — ask once a block has started"
)


def covers_a_block(scope: frozenset[str] | None, restricted: frozenset[str]) -> bool:
    """Whether an unlock of `scope` would lift anything, given the clients
    the schedule `restricted` (blocked or soft-blocked) right now.

    BYPASS: anything in the scope is enough. A request for every client
    made during a short block on one device survives into a long block on
    another that starts before the first ends. Asking more (all of the scope
    blocked) would refuse the ordinary case of one device being free.
    """
    if scope is None:
        return bool(restricted)
    return bool(scope & restricted)


def drop_request_outside_block(
    state: LockState, restricted: frozenset[str]
) -> LockState:
    """`state` without its pending request if that would lift nothing now.
    Not recorded in the ledger, like a request that lapses: neither spends
    or grants anything."""
    pending = state.pending
    if pending is None or covers_a_block(pending.scope, restricted):
        return state
    logger.info("nothing the pending unlock would lift is blocked now — dropped")
    return replace(state, pending=None)


def emergencies_left(settings: LockSettings, state: LockState) -> int:
    return max(0, settings.emergency_allowance - state.emergencies_used)


def granted_clients(
    state: LockState, instant: Instant, all_clients: tuple[str, ...]
) -> frozenset[str]:
    """Clients whose block is currently lifted."""
    state = reconcile(state, instant)
    if state.grant is None:
        return frozenset()
    if state.grant.scope is None:
        return frozenset(all_clients)
    # Intersect: a scope naming a client the policy no longer has must not
    # appear in the result, or callers get a key they can't look up.
    return state.grant.scope & frozenset(all_clients)


# --- persistence ------------------------------------------------------------


def _encode(state: LockState) -> dict:
    def moment(value: datetime | None) -> str | None:
        return value.isoformat() if value is not None else None

    data: dict = {
        "version": 3,
        "emergencies_used": state.emergencies_used,
        "last_seen_at": moment(state.last_seen_at),
    }
    if state.pending is not None:
        data["pending"] = {
            "requested_at": moment(state.pending.requested_at),
            "monotonic_at_request": state.pending.monotonic_at_request,
            "boot_at_request": state.pending.boot_at_request,
            "required_seconds": state.pending.required_seconds,
            "confirm_window_seconds": state.pending.confirm_window_seconds,
            "scope": sorted(state.pending.scope) if state.pending.scope else None,
        }
    if state.grant is not None:
        data["grant"] = {
            "granted_at": moment(state.grant.granted_at),
            "monotonic_at_grant": state.grant.monotonic_at_grant,
            "boot_at_grant": state.grant.boot_at_grant,
            "duration_seconds": state.grant.duration_seconds,
            "scope": sorted(state.grant.scope) if state.grant.scope else None,
            "emergency": state.grant.emergency,
        }
    return data


def _decode(data: dict) -> LockState:
    def moment(value) -> datetime | None:
        return datetime.fromisoformat(value) if value else None

    def scope(value) -> frozenset[str] | None:
        return frozenset(value) if value else None

    # Version 1 stored wall-clock deadlines, which the monotonic design
    # replaced. There is no safe conversion — a v1 deadline says nothing about
    # monotonic time — so such a record is discarded rather than guessed at.
    version = int(data.get("version", 1))
    if version < 2:
        logger.warning("lock state is an older format — discarding the pending request")
        return LockState(emergencies_used=int(data.get("emergencies_used", 0)))

    pending = None
    if isinstance(data.get("pending"), dict):
        raw = data["pending"]
        pending = PendingRequest(
            requested_at=moment(raw["requested_at"]),
            monotonic_at_request=float(raw["monotonic_at_request"]),
            # Absent in version 2. None reads as "rebooted since", the safe way.
            boot_at_request=raw.get("boot_at_request"),
            required_seconds=float(raw["required_seconds"]),
            confirm_window_seconds=float(raw["confirm_window_seconds"]),
            scope=scope(raw.get("scope")),
        )
    grant = None
    if isinstance(data.get("grant"), dict):
        raw = data["grant"]
        grant = Grant(
            granted_at=moment(raw["granted_at"]),
            monotonic_at_grant=float(raw["monotonic_at_grant"]),
            boot_at_grant=raw.get("boot_at_grant"),
            duration_seconds=float(raw["duration_seconds"]),
            scope=scope(raw.get("scope")),
            emergency=bool(raw.get("emergency", False)),
        )
    return LockState(
        pending=pending,
        grant=grant,
        emergencies_used=int(data.get("emergencies_used", 0)),
        last_seen_at=moment(data.get("last_seen_at")),
    )


def _without_last_seen(state: LockState) -> LockState:
    return replace(state, last_seen_at=None)


class LockStore:
    """JSON file holding lock state.

    A corrupt or unreadable file yields a fresh IDLE state rather than an
    exception: the enforcer must keep enforcing even if the lock record is
    damaged. Losing a pending request only costs the user their wait — it never
    unblocks anything, because a missing grant means nothing is granted.

    Deleting this file does NOT reset the lifetime emergency count: audit.py
    keeps an append-only record and Lock._floored takes the higher of the two.
    BYPASS: deleting both does. See Lock._floored.
    """

    def __init__(self, path: Path | str = DEFAULT_STORE_PATH, *, dry_run: bool = False):
        self.path = Path(path)
        self.dry_run = dry_run

    def load(self) -> LockState:
        try:
            data = json.loads(self.path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            return LockState()
        # UnicodeDecodeError too: one flipped bit on an SD card made this
        # raise straight through the daemon before its first apply, and
        # nftables does not survive a reboot — so after a power blip nothing
        # was enforced at all. Idle is safe here: the ledger floors the
        # emergency count, and a lost grant only means a block.
        except (OSError, json.JSONDecodeError, UnicodeDecodeError) as exc:
            logger.error("lock state unreadable (%s) — starting from idle", exc)
            return LockState()
        if not isinstance(data, dict):
            logger.error("lock state is not an object — starting from idle")
            return LockState()
        try:
            return _decode(data)
        except (KeyError, TypeError, ValueError) as exc:
            logger.error("lock state malformed (%s) — starting from idle", exc)
            return LockState()

    def save(self, state: LockState) -> None:
        if self.dry_run:
            return
        files.write_atomic(self.path, json.dumps(_encode(state), indent=2))

    @contextlib.contextmanager
    def transaction(self):
        """Read, change and write with nobody else in between.

        Two processes write this file: the scheduler reconciles it every tick,
        and the CLI transitions it. Without this, a load-change-save from one
        can interleave with the other's and the later writer wins with a stale
        copy -- which costs a confirmed unlock the user was told they had, or
        (the dangerous direction) refunds a spent lifetime emergency.

        Yields the state as re-read INSIDE the lock, so a caller can never act
        on a copy from before it. Use it as:

            with store.transaction() as (state, put):
                put(begin_request(state, ...))

        GOTCHA: the lock is on a sentinel file beside the state, never on the
        state file itself -- save() replaces that file, so a lock on its inode
        would guard a file nobody will read again. flock is released when the
        descriptor closes, process death included, so a crash cannot leave it
        held.
        """
        if self.dry_run:
            # A dry run writes nothing, so it must not create the sentinel.
            yield self.load(), lambda _state: None
            return

        sentinel = self.path.with_name(self.path.name + ".lock")
        sentinel.parent.mkdir(parents=True, exist_ok=True)
        handle = os.open(sentinel, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            fcntl.flock(handle, fcntl.LOCK_EX)
            current = self.load()
            written: list[LockState] = []
            yield current, written.append
            # Only when something actually moved: the scheduler runs this every
            # tick, and an unconditional save would rewrite a root-owned file
            # every few seconds for nothing. last_seen_at is left out of the
            # comparison because tick stamps it every time; counting it
            # rewrote the file every tick anyway. Reboot detection reads the
            # boot ids inside pending and grant, which are compared.
            if written and _without_last_seen(written[-1]) != _without_last_seen(current):
                self.save(written[-1])
        finally:
            os.close(handle)


#: Shown after a grant's deadline when an emergency, not a served wait, paid for
#: it. One spelling for the CLI and the status page.
EMERGENCY_NOTE = " (emergency)"


@dataclass(frozen=True)
class LockView:
    """What the lock is doing at one instant, as the CLI and the status page
    both show it: read once, so the two cannot describe different states."""

    phase: Phase
    #: When the phase ends (wall clock); None when idle.
    deadline: datetime | None
    emergencies_remaining: int
    emergency_grant: bool


class Lock:
    """Settings plus storage. The API callers actually use.

    Every method that takes an instant reconciles the stored state against
    both clocks first, so no path — CLI, status page or scheduler — can act on
    a stale record or skip the reboot check.
    """

    def __init__(
        self,
        settings: LockSettings,
        store: LockStore,
        log: audit.AuditLog | None = None,
        *,
        restricted_at: Callable[[datetime], frozenset[str]] | None = None,
    ) -> None:
        self.settings = settings
        self.store = store
        #: Optional so the lock works without a ledger. Without one, resetting
        #: the emergency count by deleting the store becomes undetectable.
        self.log = log
        #: Clients the schedule blocks or soft-blocks at a wall time
        #: (schedule.restricted_now), so a wait counts only during a block
        #: (see the header). None only where there is no schedule, as in the
        #: lock's own tests: then every wait counts, the old behaviour.
        self.restricted_at = restricted_at

    def _floored(self, state: LockState) -> LockState:
        """`state` with the lifetime emergency count raised to what the ledger
        has seen.

        Deleting or corrupting the store would otherwise refill the allowance,
        because a fresh record says "none used" -- and load() deliberately
        degrades to a fresh record rather than crashing the enforcer. The
        ledger is append-only and is the other half of that record, so the
        higher of the two is the honest number.

        Only ever RAISES the count: a ledger that was itself deleted cannot buy
        an emergency back, and a ledger line for a transition that then failed
        to save cannot cost you one you still have -- only one you already
        spent.

        BYPASS: deleting both files still refills it. That is two deliberate
        deletions of root-owned files, and the daemon log keeps a third record
        of every emergency. Prevention stops there; the rest is accountability.
        """
        if self.log is None:
            return state
        recorded = self.log.count(audit.EMERGENCY_USED)
        if recorded <= state.emergencies_used:
            return state
        logger.warning(
            "lock state claims %d emergencies used but the ledger records %d "
            "— using the ledger",
            state.emergencies_used,
            recorded,
        )
        return replace(state, emergencies_used=recorded)

    def _restricted(self, instant: Instant) -> frozenset[str] | None:
        if self.restricted_at is None:
            return None
        return self.restricted_at(instant.wall)

    def _current(self, state: LockState, instant: Instant) -> LockState:
        """`state` floored by the ledger and without a request that no longer
        covers a block. The one place both happen, so no read or transition
        can see a count that was reset or a wait that is not being served."""
        state = self._floored(state)
        restricted = self._restricted(instant)
        if restricted is None:
            return state
        return drop_request_outside_block(state, restricted)

    @contextlib.contextmanager
    def _transaction(self, instant: Instant):
        """The store's transaction, handing you the state as _current sees
        it."""
        with self.store.transaction() as (state, put):
            yield self._current(state, instant), put

    def _commit(self, instant: Instant, step: Callable[[LockState], LockState]) -> LockState:
        """One transition: `step` applied to the current state, then saved."""
        with self._transaction(instant) as (state, put):
            after = step(state)
            put(after)
        return after

    def state(self, instant: Instant | None = None) -> LockState:
        """Current state, reconciled when an instant is supplied."""
        if instant is None:
            return self._floored(self.store.load())
        return reconcile(self._current(self.store.load(), instant), instant)

    def tick(self, instant: Instant) -> LockState:
        """Reconcile and persist. Called once per scheduler tick."""
        return self._commit(
            instant, lambda state: replace(reconcile(state, instant), last_seen_at=instant.wall))

    def request(
        self, instant: Instant, *, scope: frozenset[str] | None = None
    ) -> LockState:
        after = self._commit(instant, lambda state: begin_request(
            state, self.settings, instant, scope=scope,
            restricted=self._restricted(instant),
        ))
        self._record(audit.UNLOCK_REQUESTED, instant, scope=scope)
        return after

    def confirm(self, instant: Instant) -> LockState:
        after = self._commit(instant, lambda state: confirm_request(state, self.settings, instant))
        self._record(
            audit.UNLOCK_CONFIRMED,
            instant,
            # The scope comes from the request, not from this call.
            scope=after.grant.scope if after.grant else None,
        )
        return after

    def cancel(self, instant: Instant) -> LockState:
        after = self._commit(instant, lambda state: cancel_request(state, instant))
        self._record(audit.UNLOCK_CANCELLED, instant)
        return after

    def emergency(
        self, instant: Instant, *, scope: frozenset[str] | None = None
    ) -> LockState:
        after = self._commit(
            instant, lambda state: spend_emergency(state, self.settings, instant, scope=scope))
        # Logged here, not in the pure transition, which cannot know whether
        # this is a dry run — where it used to say "used" all the same.
        left = emergencies_left(self.settings, after)
        what = "dry run: an emergency unlock would be used" if self.store.dry_run \
            else "emergency unlock used"
        logger.warning("%s — %d of %d remaining after this", what, left,
                       self.settings.emergency_allowance)
        # Recorded after the state is saved, so the ledger can only ever show
        # the same number of emergencies as were actually spent, or more if the
        # store was later reset — never fewer. doctor relies on that direction.
        self._record(
            audit.EMERGENCY_USED,
            instant,
            scope=scope,
            used_total=after.emergencies_used,
        )
        return after

    def _record(self, kind: str, instant: Instant, **detail) -> None:
        if self.log is not None:
            scope = detail.get("scope")
            if scope is not None:
                detail["scope"] = sorted(scope)
            self.log.record(kind, instant.wall, **detail)

    def granted_clients(
        self, instant: Instant, all_clients: tuple[str, ...]
    ) -> frozenset[str]:
        return granted_clients(self.state(instant), instant, all_clients)

    def view(self, instant: Instant) -> LockView:
        state = self.state(instant)
        return LockView(
            phase=phase_of(state, instant),
            deadline=deadline_of(state, instant),
            emergencies_remaining=self.emergencies_remaining(state),
            emergency_grant=is_emergency_grant(state, instant),
        )

    def emergencies_remaining(self, state: LockState) -> int:
        # Takes a state from state(), never store.load(): only state() applies
        # the ledger's floor, so a deleted lock.json cannot refill the count.
        return emergencies_left(self.settings, state)


