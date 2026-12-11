"""Whether a new policy blocks at least as much as an old one, everywhere.

The install gates refuse a policy change during a block, because a change can
end the block early (docs/05 D22). That also refused *tightening* one. This
names every way the new policy is looser, so a change that only tightens can
go through. Same checks, same wording, as the Mac's Strictness.swift, pinned
by shared/conformance/strictness-cases.json.

Conservative by design: a change this cannot prove harmless counts as a
loosening, because the cost of a false "looser" is one --force (recorded),
and the cost of a false "stricter" is an unrecorded unlock.
"""

from __future__ import annotations

import ipaddress
from datetime import datetime, timedelta

from .policy import MINUTES_PER_DAY, WEEKDAY_NAMES, LockSettings, Policy
from .schedule import effective_mode, format_time

#: Any Monday. Windows are matched on wall-clock weekday and minute only, so
#: the date never matters — which is also why DST cannot affect the result.
_REFERENCE_MONDAY = datetime(2024, 1, 1)
_MINUTES_PER_WEEK = 7 * MINUTES_PER_DAY


def loosenings(old: Policy, new: Policy) -> list[str]:
    """Every way `new` blocks less than `old`. Empty: at least as strict."""
    found: list[str] = []
    if new.timezone != old.timezone:
        # Even two zones that agree today can differ by an hour in summer.
        found.append(f"timezone changes from {old.timezone} to {new.timezone}: every window moves")
    found += _client_loosenings(old, new)
    if new.timezone == old.timezone:
        found += _schedule_loosenings(old, new)
    found += _exemption_loosenings(old, new)
    found += [f"blocked domain {domain} is dropped"
              for domain in sorted(set(old.blocked_domains) - set(new.blocked_domains))]
    found += _lock_loosenings(old.lock, new.lock)
    return found


def _selectors(policy: Policy, key: str) -> set[tuple[str, str]]:
    return {(s.kind, s.value) for s in policy.clients[key].selectors}


def _client_loosenings(old: Policy, new: Policy) -> list[str]:
    found = []
    for key in sorted(old.clients):
        if key not in new.clients:
            found.append(f"client {key} is removed")
        elif _selectors(new, key) != _selectors(old, key):
            # A different MAC or IP may be a different device: the old one
            # would no longer be blocked.
            found.append(f"client {key} is matched differently")
    return found


def _schedule_loosenings(old: Policy, new: Policy) -> list[str]:
    """The first minute of the week each client is blocked less than before."""
    found = []
    for key in sorted(set(old.clients) & set(new.clients)):
        for minute in range(_MINUTES_PER_WEEK):
            moment = _REFERENCE_MONDAY + timedelta(minutes=minute)
            was, now = effective_mode(old, key, moment), effective_mode(new, key, moment)
            if now < was:
                when = f"{WEEKDAY_NAMES[moment.weekday()]} {format_time(minute % MINUTES_PER_DAY)}"
                found.append(f"{key}: {now.name.lower()} at {when}, where it was {was.name.lower()}")
                break
    return found


def _exemption_loosenings(old: Policy, new: Policy) -> list[str]:
    before = [ipaddress.ip_network(n.value) for n in old.exempt_destinations]
    found = []
    for network in new.exempt_destinations:
        candidate = ipaddress.ip_network(network.value)
        covered = any(candidate.version == o.version and candidate.subnet_of(o) for o in before)
        if not covered:
            found.append(f"exempts {network.value}, which the old policy did not")
    return found


#: Each lock setting, and which direction makes an unlock cheaper. A test
#: checks this names every LockSettings field: a new setting missing here
#: would be a loosening the install gate never sees.
LOCK_CHEAPER_WHEN = (
    ("unlock_delay_minutes", "falls", lambda o, n: n < o),
    ("confirm_window_minutes", "rises", lambda o, n: n > o),
    ("unlock_duration_minutes", "rises", lambda o, n: n > o),
    ("emergency_allowance", "rises", lambda o, n: n > o),
)


def _lock_loosenings(old: LockSettings, new: LockSettings) -> list[str]:
    found = []
    for name, verb, cheaper in LOCK_CHEAPER_WHEN:
        was, now = getattr(old, name), getattr(new, name)
        if cheaper(was, now):
            found.append(f"{name} {verb} from {was} to {now}")
    return found
