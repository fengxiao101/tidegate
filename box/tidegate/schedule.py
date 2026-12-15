# schedule — "is this client blocked right now?"
#
# All wall-clock arithmetic lives here and nowhere else. Every other module
# asks this one rather than doing its own date maths, because the Mac agent and
# the iOS app will need the same answers and three implementations of midnight
# handling is three chances to be wrong.
#
# WATCH OUT: a window like 22:30-06:30 crosses midnight. Its "evening half"
# belongs to the day it started on and its "morning half" belongs to the next
# calendar day. Getting this wrong is the classic scheduler bug, so it has its
# own tests.

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from .policy import (
    MINUTES_PER_DAY,
    WEEKDAY_NAMES,
    Mode,
    Policy,
    Window,
    resolve_timezone,
)


def local_now(policy: Policy, *, now: datetime | None = None) -> datetime:
    """Current time in the policy's timezone.

    Pass `now` in tests. A naive datetime is taken to already be local, so
    tests can stay readable instead of attaching tzinfo everywhere.
    """
    zone = resolve_timezone(policy.timezone)
    if now is None:
        return datetime.now(zone)
    if now.tzinfo is None:
        return now.replace(tzinfo=zone)
    return now.astimezone(zone)


def minutes_since_midnight(moment: datetime) -> int:
    return moment.hour * 60 + moment.minute


def is_active(window: Window, moment: datetime) -> bool:
    """Whether `window` covers `moment`. Half-open: start included, end not,
    so back-to-back windows never both match the boundary minute."""
    minute = minutes_since_midnight(moment)
    today = moment.weekday()

    if not window.crosses_midnight:
        return today in window.days and window.start_min <= minute < window.end_min

    # Crossing midnight. Either we're in the evening half of a window that
    # started today, or the morning half of one that started yesterday.
    started_today = today in window.days and minute >= window.start_min
    yesterday = (today - 1) % 7
    started_yesterday = yesterday in window.days and minute < window.end_min
    return started_today or started_yesterday


def active_windows(policy: Policy, moment: datetime) -> tuple[Window, ...]:
    return tuple(w for w in policy.windows if is_active(w, moment))


def effective_mode(policy: Policy, client_key: str, moment: datetime) -> Mode:
    """Most restrictive active window wins.

    Mode is an IntEnum ordered least to most restrictive, so this is `max()` —
    no precedence rules to get out of sync, and overlapping windows can never
    accidentally unblock.
    """
    modes = [w.mode for w in active_windows(policy, moment) if w.applies_to(client_key)]
    return max(modes, default=Mode.ALLOW)


def modes_by_client(policy: Policy, moment: datetime) -> dict[str, Mode]:
    return {key: effective_mode(policy, key, moment) for key in policy.clients}


def clients_in_mode(policy: Policy, moment: datetime, mode: Mode) -> frozenset[str]:
    return frozenset(k for k, m in modes_by_client(policy, moment).items() if m == mode)


def blocked_now(policy: Policy, moment: datetime, granted: frozenset[str]) -> frozenset[str]:
    """Clients the schedule blocks at `moment`, less any an unlock has lifted.
    The one definition: the enforcer loads it, `doctor` checks the live rules
    against it, and `tidegate blocking` (both installers' gate) answers from it."""
    return clients_in_mode(policy, moment, Mode.BLOCK_ALL) - granted


def restricted_now(policy: Policy, moment: datetime) -> frozenset[str]:
    """Clients the schedule blocks or soft-blocks at `moment`: everything an
    unlock would lift (the enforcer subtracts a grant from both). The lock
    counts a wait only while its scope meets this set."""
    return frozenset(
        key for key, mode in modes_by_client(policy, moment).items() if mode is not Mode.ALLOW
    )


def unknown_devices_blocked(policy: Policy, moment: datetime, granted: frozenset[str]) -> bool:
    """Should a device the policy does not list be blocked at `moment`?

    Only a block_all window for every client reaches it: one that names its
    clients has not named this one. An unlock lifts it only when it lifts
    every listed client, because the stranger may be one of them under a new
    random MAC.
    """
    for_everyone = any(
        window.client_keys is None and window.mode is Mode.BLOCK_ALL
        for window in active_windows(policy, moment)
    )
    everyone_unlocked = bool(granted) and granted >= frozenset(policy.clients)
    return for_everyone and not everyone_unlocked


# --- countdowns --------------------------------------------------------------
#
# The status page needs "blocked for another 38 minutes". Rather than invert the
# window maths (which is where off-by-a-day bugs live), step forward minute by
# minute and watch for the mode to change. A day is 1440 checks of trivial
# work — cheap enough, and obviously correct.


@dataclass(frozen=True)
class ClientState:
    key: str
    label: str
    mode: Mode
    #: Minutes until `mode` changes, or None if it doesn't within the horizon.
    minutes_until_change: int | None
    #: Names of the windows currently forcing this state. Empty when allowed.
    reasons: tuple[str, ...]

    @property
    def is_blocked(self) -> bool:
        return self.mode is Mode.BLOCK_ALL


#: Two days, so a block that starts tonight and ends tomorrow still resolves.
DEFAULT_HORIZON_MINUTES = 2 * MINUTES_PER_DAY


def advance(moment: datetime, minutes: int) -> datetime:
    """`moment` plus `minutes` of REAL elapsed time.

    Not `moment + timedelta(...)`. On a zone-aware datetime that moves the wall
    clock, so a span crossing a DST change counts an hour nobody lives through:
    "changes in 33h" when the boundary is 32 hours away. A naive datetime has
    no zone to convert through and passes straight.
    """
    if moment.tzinfo is None:
        return moment + timedelta(minutes=minutes)
    shifted = moment.astimezone(timezone.utc) + timedelta(minutes=minutes)
    return shifted.astimezone(moment.tzinfo)


def real_seconds_between(start: datetime, end: datetime) -> float:
    """Elapsed seconds from `start` to `end`.

    Python subtracts two aware datetimes that SHARE a tzinfo by subtracting
    their wall clocks — documented, and the opposite of what you want for a
    countdown. Converting a side to UTC forces absolute time. Naive pairs have
    no offsets to differ by.
    """
    if start.tzinfo is None or end.tzinfo is None:
        return (end - start).total_seconds()
    return (end.astimezone(timezone.utc) - start.astimezone(timezone.utc)).total_seconds()


def minutes_until_mode_change(
    policy: Policy,
    client_key: str,
    moment: datetime,
    *,
    horizon_minutes: int = DEFAULT_HORIZON_MINUTES,
) -> int | None:
    current = effective_mode(policy, client_key, moment)
    for offset in range(1, horizon_minutes + 1):
        if effective_mode(policy, client_key, advance(moment, offset)) != current:
            return offset
    return None


def minutes_remaining(target: datetime, moment: datetime) -> int:
    """Whole minutes from `moment` to `target`, rounded up."""
    return minutes_rounded_up(real_seconds_between(moment, target))


def minutes_rounded_up(seconds: float) -> int:
    """Rounded up so a partial minute never displays as 0 ("unlocks in 0 min"
    when it hasn't). Exactly on the minute stays exact — an unguarded `+ 1`
    reports 10 minutes as 11, which is how this started life as a bug."""
    whole, remainder = divmod(max(0.0, seconds), 60)
    return int(whole) + (1 if remainder else 0)


def format_time(minutes: int) -> str:
    """Minutes since midnight as HH:MM — the inverse of policy's time parser."""
    return f"{minutes // 60:02d}:{minutes % 60:02d}"


def format_days(days: frozenset[int]) -> str:
    """Weekday set as "mon,tue,wed", always in week order."""
    return ",".join(name for index, name in enumerate(WEEKDAY_NAMES) if index in days)


def format_countdown(minutes: int | None) -> str:
    """Human-readable "changes in ..." string. Lives here rather than in the UI
    because the CLI and the status page both need it and must agree."""
    if minutes is None:
        return "no change scheduled"
    hours, mins = divmod(minutes, 60)
    if hours and mins:
        return f"changes in {hours}h {mins}m"
    if hours:
        return f"changes in {hours}h"
    return f"changes in {mins}m"


def client_states(policy: Policy, moment: datetime) -> tuple[ClientState, ...]:
    """Everything the status page and CLI need, in one pass."""
    states: list[ClientState] = []
    for key, client in policy.clients.items():
        mode = effective_mode(policy, key, moment)
        reasons = tuple(
            w.name
            for w in active_windows(policy, moment)
            if w.applies_to(key) and w.mode == mode and mode is not Mode.ALLOW
        )
        states.append(
            ClientState(
                key=key,
                label=client.label,
                mode=mode,
                minutes_until_change=minutes_until_mode_change(policy, key, moment),
                reasons=reasons,
            )
        )
    return tuple(states)
