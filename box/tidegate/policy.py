# policy — the single source of truth for what is blocked and when.
#
# One JSON file, parsed into frozen dataclasses. Everything downstream derives
# from these objects; nothing else re-reads the file. That matters because the
# three layers of this project will otherwise each grow their own idea of
# "blocked right now", and drift means the block silently stops.
#
# WATCH OUT: this module validates aggressively and refuses anything
# ambiguous. A policy that loads is a policy we can enforce exactly.

from __future__ import annotations

import ipaddress
import json
import re
import zoneinfo
from dataclasses import dataclass, field, fields, replace
from datetime import timezone as fixed_timezone, tzinfo
from enum import IntEnum
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

from .errors import PolicyError


class Mode(IntEnum):
    """How hard we block. IntEnum because precedence is just `max()` — see
    schedule.effective_mode. Declared least to most restrictive; don't reorder.
    """

    ALLOW = 0
    #: Traffic flows normally; only the DNS sinkhole blocks listed domains.
    #: BYPASS: defeated by DNS-over-HTTPS to a hardcoded resolver. Soft mode is
    #: convenience, never enforcement. Don't present it as a block.
    SOFT = 1
    #: nftables DROP on the forward chain. The only real enforcement here.
    BLOCK_ALL = 2

    @property
    def wire_name(self) -> str:
        """Its name in a policy file, on the command line and in reports."""
        return self.name.lower()


MODE_NAMES = {mode.wire_name: mode for mode in Mode}

#: date.weekday() numbering: Monday is 0. Matching it avoids a conversion layer.
#: Display order too — the parse table below is derived from this tuple, so
#: there is exactly one list of day names in the project.
WEEKDAY_NAMES = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")
_WEEKDAYS = {name: index for index, name in enumerate(WEEKDAY_NAMES)}
_DAY_ALIASES = {
    "everyday": (0, 1, 2, 3, 4, 5, 6),
    "weekdays": (0, 1, 2, 3, 4),
    "weekends": (5, 6),
}

#: Matches a client by one network attribute. Kinds map to nft expressions in
#: ruleset.py — add a kind there too, or rule generation will reject it.
SELECTOR_KINDS = ("mac", "ip")

#: A MAC as the policy stores it: lower case, colon-separated. Unanchored, so
#: lan.py and doctor.py can find one inside `ip` and nft output.
MAC_PATTERN = r"(?:[0-9a-f]{2}:){5}[0-9a-f]{2}"
# \A...\Z, not ^...$: `$` also matches before a trailing newline.
_MAC_RE = re.compile(rf"\A{MAC_PATTERN}\Z")

#: The characters a client key may use. A key names a device on the command
#: line, in launchd's arguments and in the generated rules' comments, so only
#: characters inert in all of them. A newline here once ended an nft comment
#: and made the rest of the key a rule: a bare `accept` ahead of the drops.
_KEY_CHARACTERS = frozenset("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
MAX_KEY_LENGTH = 32


def is_safe_key(key: str) -> bool:
    """Letters, digits, `_ . -`, starting with a letter or digit. Same rule
    on the Mac (PolicyParsing.isSafeKey); the box's rule generator refuses
    anything else rather than write it into nft."""
    return (0 < len(key) <= MAX_KEY_LENGTH and key[0].isascii() and key[0].isalnum()
            and set(key) <= _KEY_CHARACTERS)


def is_domain_name(text: str) -> bool:
    """Hostname characters only — IDNs in punycode (xn--...). Domains become
    dnsmasq `address=/…/` lines, where a newline once added any directive,
    dhcp-script= included. Same rule on the Mac (PolicyParsing.isDomainName)."""
    labels = text[:-1].split(".") if text.endswith(".") else text.split(".")
    allowed = _KEY_CHARACTERS - {"."}
    return len(text) <= 253 and all(
        0 < len(label) <= 63 and set(label) <= allowed
        and not label.startswith("-") and not label.endswith("-")
        for label in labels)


def _refuse_unsafe_text(value: str, where: str) -> None:
    """No control characters in any string: they reach logs, the terminal and
    generated config, and the Mac refuses them too."""
    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in value):
        raise PolicyError(f"{where}: contains a control character (a newline, a tab, ...)")
# \A and \Z, not ^ and $ (which also match before a trailing newline), and
# [0-9], not \d (which matches every script's digits). The Mac parses times
# with the same rules; shared/conformance/policy-errors.json pins both.
_TIME_RE = re.compile(r"\A([01][0-9]|2[0-3]):([0-5][0-9])\Z")

MINUTES_PER_DAY = 24 * 60

_MISSING = object()


@dataclass(frozen=True)
class Selector:
    kind: str
    value: str
    #: 4 or 6 for an "ip" selector, None for "mac". nftables needs different
    #: match expressions per family, so the family has to survive parsing.
    family: int | None = None


@dataclass(frozen=True)
class Network:
    """A validated address or CIDR, with the family nft needs to match it."""

    value: str
    family: int


@dataclass(frozen=True)
class Client:
    key: str
    label: str
    #: At least one. A client with both a MAC and a static-lease IP is matched
    #: by either, which is how we survive iOS MAC randomisation (see README).
    selectors: tuple[Selector, ...]

    def unmatched_family(self) -> int | None:
        """The IP family (4 or 6) this client's traffic would escape in, or
        None if every family is covered.

        A MAC is matched below IP, so it covers both. A client known only by
        an IPv4 address is blocked only on IPv4 — and phones and laptops use
        IPv6 by themselves whenever the network offers it, which OpenWrt does
        by default, so most of their traffic would pass during a block.
        """
        if any(selector.kind == "mac" for selector in self.selectors):
            return None
        families = {selector.family for selector in self.selectors}
        missing = {4, 6} - families
        return min(missing) if missing else None


@dataclass(frozen=True)
class Window:
    """One scheduled block period."""

    name: str
    mode: Mode
    #: date.weekday() values the window *starts* on.
    days: frozenset[int]
    start_min: int
    #: Minutes since midnight. If end <= start the window crosses midnight and
    #: ends on the following day — schedule.is_active handles that.
    end_min: int
    #: None means every client. Empty is rejected at parse time.
    client_keys: frozenset[str] | None

    @property
    def crosses_midnight(self) -> bool:
        return self.end_min <= self.start_min

    def applies_to(self, client_key: str) -> bool:
        return self.client_keys is None or client_key in self.client_keys


@dataclass(frozen=True)
class LockSettings:
    """How much it costs to lift a block. The whole commitment layer is these
    four numbers — see lock.py for what each one buys."""

    #: Minutes between asking for an unlock and being allowed to take it.
    #: 0 disables the commitment entirely; `validate` warns about it.
    unlock_delay_minutes: int = 15
    #: How long the confirm window stays open once the wait is served. Miss it
    #: and the request dies, so starting over costs the full delay again.
    confirm_window_minutes: int = 5
    #: How long a granted unlock lasts. Bounded on purpose: an unbounded
    #: unlock is just "off".
    unlock_duration_minutes: int = 30
    #: Lifetime emergency unlocks that skip the delay. Finite so the escape
    #: hatch can't quietly become the normal path.
    emergency_allowance: int = 5


@dataclass(frozen=True)
class Policy:
    #: IANA name, e.g. "America/Los_Angeles". Schedules are wall-clock, so the
    #: box's own clock setting must not silently shift your 9am block.
    timezone: str
    clients: Mapping[str, Client]
    windows: tuple[Window, ...]
    #: Domains for the DNS sinkhole. Only meaningful in SOFT mode.
    blocked_domains: tuple[str, ...]
    #: Commitment settings. Defaults apply when the policy omits "lock".
    lock: LockSettings
    #: Validated networks reachable even while blocked — a printer, a NAS.
    #: These are *other hosts*; the box's own services are never blocked,
    #: because we only hook `forward`. See ruleset.py.
    exempt_destinations: tuple[Network, ...]
    #: Legal but probably not what was meant; `validate` prints them. Made by
    #: the parser, which alone knows what was defaulted, and pinned to the
    #: Mac's by shared/conformance/policy-warnings.json.
    warnings: tuple[str, ...] = field(default=(), compare=False)

    def client_keys(self) -> tuple[str, ...]:
        return tuple(self.clients)

    def selector_values(self, kind: str, keys: Iterable[str] | None = None) -> list[str]:
        """Every `kind` value ("mac" or "ip") of these clients (all by
        default), in the order the keys are given."""
        chosen = self.clients if keys is None else keys
        return [s.value for key in chosen for s in self.clients[key].selectors if s.kind == kind]


# --- parsing -----------------------------------------------------------------
#
# One typed field reader, used everywhere. Hand-rolling checks per field is how
# validation code turns into 200 lines of near-identical `if` branches.


#: The tz database's geographic areas: every real Area/Location zone is under
#: one. Case matters — "america/new_york" resolves on a Mac's case-insensitive
#: disk and nowhere else.
TIMEZONE_AREAS = ("Africa", "America", "Antarctica", "Arctic", "Asia",
                  "Atlantic", "Australia", "Europe", "Indian", "Pacific")


def resolve_timezone(name: str) -> tzinfo:
    """The policy's timezone as a tzinfo, or a PolicyError that names the fix.

    One place, called by `parse` and by `schedule.local_now`. Parsing resolves
    it so a typo is caught by `tidegate validate` at install time, not at
    03:00 when the window should have fired and nothing happened.
    """
    # UTC needs no database, so a box with no zoneinfo files still works if
    # the policy uses it. Every other zone needs tzdata installed.
    if name == "UTC":
        return fixed_timezone.utc
    # Area/Location names only. "EST" resolves, but to a fixed UTC-5 with no
    # summer time, so every window would start an hour late from March to
    # November; so do SystemV/EST5 and Etc/GMT+8 (whose sign is backwards).
    # An allowlist of the tz database's areas, because a denylist of fixed
    # zones kept missing one. The Mac applies the same rule
    # (shared/conformance/policy-errors.json).
    if name.split("/")[0] not in TIMEZONE_AREAS or "/" not in name:
        raise PolicyError(
            f"timezone: {name!r} is not an Area/Location name. Use one such as "
            '"America/New_York" or "Europe/London" — abbreviations like EST are '
            'fixed offsets that ignore summer time — or "UTC"'
        )
    try:
        return zoneinfo.ZoneInfo(name)
    except (zoneinfo.ZoneInfoNotFoundError, ValueError) as exc:
        raise PolicyError(f"timezone: {_timezone_problem(name)}") from exc


def _timezone_problem(name: str) -> str:
    """Why `name` didn't resolve. A missing tzdata package and a typo produce
    the same exception but need completely different fixes, so say which."""
    try:
        installed = zoneinfo.available_timezones()
    except Exception:  # pragma: no cover - depends on the host
        installed = set()
    if not installed:
        return (
            f"cannot resolve {name!r}: this system has no timezone database. "
            # OpenWrt replaced opkg with apk in 25.12; verified in its own
            # rootfs image. Both named, because routers lag releases.
            "Install one (OpenWrt 25.12+: apk add zoneinfo-core zoneinfo-<region>; "
            "older OpenWrt: opkg install ...), "
            'or set "timezone": "UTC", which needs none.'
        )
    return f"unknown zone {name!r}"


def _join(path: str, key: str) -> str:
    """Where a key sits, as error messages name it: "lock.confirm_window_minutes"."""
    return f"{path}.{key}" if path else key


def _reject_unknown_keys(data: Mapping[str, Any], known: Sequence[str], *, path: str) -> None:
    """A key this file does not know is a mistake, not an extra.

    They used to be ignored, so a typo such as `unlock_delay_minute` silently
    meant the default — a different commitment from the one written down,
    with validate reporting OK. Keys starting with "_" are comments (JSON has
    none of its own), and are skipped.
    """
    for key in data:
        if key.startswith("_") or key in known:
            continue
        raise PolicyError(f"{_join(path, key)}: unknown key. Known here: {', '.join(known)}")


def _field(
    data: Mapping[str, Any],
    key: str,
    *,
    path: str,
    kind: type | tuple[type, ...],
    default: Any = _MISSING,
) -> Any:
    where = _join(path, key)
    if key not in data:
        if default is _MISSING:
            raise PolicyError(f"{where}: required field is missing")
        return default
    value = data[key]
    # bool is a subclass of int in Python, so an unguarded int check accepts
    # `true` as a number. Reject it explicitly.
    if kind is int and isinstance(value, bool):
        raise PolicyError(f"{where}: expected a number, got a boolean")
    if not isinstance(value, kind):
        names = kind if isinstance(kind, tuple) else (kind,)
        expected = " or ".join(t.__name__ for t in names)
        raise PolicyError(f"{where}: expected {expected}, got {type(value).__name__}")
    if isinstance(value, str):
        _refuse_unsafe_text(value, where)
    return value


#: The widest range allowed anywhere a network is accepted. A /8 is a whole
#: private network such as 10.0.0.0/8; anything wider is a typo or an exemption
#: so large that the block means little. Same limits on the Mac.
_WIDEST_PREFIX = {4: 8, 6: 16}


def _parse_network(text: str, *, path: str) -> Network:
    """Validate an address or CIDR and note its family.

    Validated here rather than discovered at apply time: an unvalidated typo
    reaches nft as a syntax error, the apply fails, fail-closed trips, and a
    one-character mistake in a config file takes the whole network down.
    """
    # A zone index ("fe80::1%eth0") names an interface on one machine. Python
    # accepts it, nft does not: it reached the ruleset, the apply failed, and
    # the box failed closed for everyone. pf has no use for it either.
    if "%" in text:
        raise PolicyError(f"{path}: {text!r} has a zone index (%...); write the address without it")
    try:
        network = ipaddress.ip_network(text, strict=False)
    except ValueError as exc:
        raise PolicyError(f"{path}: not a valid IP address or CIDR ({text!r}): {exc}") from exc
    address = text.split("/")[0]
    # Width first, so the advice can never be "write the whole internet".
    widest = _WIDEST_PREFIX[network.version]
    if network.prefixlen < widest:
        raise PolicyError(
            f"{path}: {text!r} covers too much to be an exception to a block "
            f"(the widest allowed is /{widest}). For one address, write {address!r}"
        )
    # Then strict: "192.168.8.5/24" is refused rather than read as the whole
    # /24. It used to be read leniently, which also read "192.168.8.1/0" as
    # 0.0.0.0/0 — everything — and exempted the entire internet from the
    # block while validate said OK.
    if "/" in text and str(network.network_address) != str(ipaddress.ip_address(address)):
        raise PolicyError(
            f"{path}: {text!r} has host bits set. Write {str(network)!r} for the "
            f"whole network, or {address!r} for one address"
        )
    # Keep the canonical form: nft is fussy about abbreviated IPv6.
    rendered = str(network) if network.num_addresses > 1 else str(network.network_address)
    return Network(value=rendered, family=network.version)


#: "Until midnight". Windows are half-open — the end minute is excluded, so
#: back-to-back windows never both claim it — which made 23:59 the latest
#: expressible end and left the last minute of every day uncovered. Only ever
#: an end: as a start it would mean "the next day", which is just 00:00.
END_OF_DAY = "24:00"


def _parse_time(text: str, *, path: str, end: bool = False) -> int:
    if text == END_OF_DAY:
        if not end:
            raise PolicyError(f"{path}: 24:00 is an end time only (it means 'until midnight')")
        return MINUTES_PER_DAY
    match = _TIME_RE.match(text)
    if match is None:
        raise PolicyError(f"{path}: expected 24-hour HH:MM, got {text!r}")
    return int(match.group(1)) * 60 + int(match.group(2))


def _parse_days(raw: Sequence[Any], *, path: str) -> frozenset[int]:
    days: set[int] = set()
    for index, entry in enumerate(raw):
        where = f"{path}[{index}]"
        if not isinstance(entry, str):
            raise PolicyError(f"{where}: expected a day name, got {type(entry).__name__}")
        name = entry.strip().lower()
        if name in _DAY_ALIASES:
            days.update(_DAY_ALIASES[name])
        elif name in _WEEKDAYS:
            days.add(_WEEKDAYS[name])
        else:
            allowed = ", ".join([*_WEEKDAYS, *_DAY_ALIASES])
            raise PolicyError(f"{where}: unknown day {entry!r}. Use one of: {allowed}")
    if not days:
        raise PolicyError(f"{path}: needs at least one day")
    return frozenset(days)


def _parse_selectors(data: Mapping[str, Any], *, path: str) -> tuple[Selector, ...]:
    selectors: list[Selector] = []
    for kind in SELECTOR_KINDS:
        value = _field(data, kind, path=path, kind=str, default=None)
        if value is None:
            continue
        text = value.strip().lower()
        if kind == "mac":
            if not _MAC_RE.match(text):
                raise PolicyError(f"{path}.mac: expected aa:bb:cc:dd:ee:ff, got {value!r}")
            selectors.append(Selector(kind="mac", value=text))
            continue
        network = _parse_network(text, path=f"{path}.{kind}")
        if "/" in text:
            # A client is one device. A range here is usually a mistake, and
            # silently blocking a whole subnet is a bad surprise.
            raise PolicyError(
                f"{path}.ip: expected a single address, got the range {text!r}. "
                "Use exempt_destinations for ranges."
            )
        selectors.append(
            Selector(kind="ip", value=network.value, family=network.family)
        )
    if not selectors:
        joined = " or ".join(SELECTOR_KINDS)
        raise PolicyError(f"{path}: needs a {joined} so we can match this client")
    return tuple(selectors)


def _parse_clients(raw: Mapping[str, Any], *, path: str) -> dict[str, Client]:
    clients: dict[str, Client] = {}
    for key, value in raw.items():
        if not is_safe_key(key):
            raise PolicyError(
                f"{path}: the key {key!r} is not allowed — use letters, digits, '_', "
                f"'.' and '-', starting with a letter or digit, up to {MAX_KEY_LENGTH} long")
        where = f"{path}.{key}"
        if not isinstance(value, dict):
            raise PolicyError(f"{where}: expected an object")
        _reject_unknown_keys(value, ("label", *SELECTOR_KINDS), path=where)
        clients[key] = Client(
            key=key,
            label=_field(value, "label", path=where, kind=str, default=key),
            selectors=_parse_selectors(value, path=where),
        )
    if not clients:
        raise PolicyError(f"{path}: define at least one client")
    return clients


def _parse_window(
    data: Mapping[str, Any], *, path: str, known_clients: Iterable[str]
) -> Window:
    _reject_unknown_keys(
        data, ("name", "mode", "days", "start", "end", "clients"), path=path)
    name = _field(data, "name", path=path, kind=str)
    mode_name = _field(data, "mode", path=path, kind=str)
    if mode_name not in MODE_NAMES:
        allowed = ", ".join(MODE_NAMES)
        raise PolicyError(f"{path}.mode: unknown mode {mode_name!r}. Use one of: {allowed}")

    start_min = _parse_time(_field(data, "start", path=path, kind=str), path=f"{path}.start")
    end_min = _parse_time(_field(data, "end", path=path, kind=str), path=f"{path}.end", end=True)
    # A window where start == end could mean "zero minutes" or "all day". Rather
    # than pick one and surprise someone, refuse it.
    if start_min == end_min:
        raise PolicyError(
            f"{path}: start and end are both {data['start']!r}, which is ambiguous. "
            "Use 00:00-24:00 for a whole day."
        )

    raw_clients = _field(data, "clients", path=path, kind=list, default=None)
    if raw_clients is None:
        client_keys = None
    elif raw_clients == ["*"]:
        client_keys = None
    else:
        for index, entry in enumerate(raw_clients):
            if not isinstance(entry, str):
                raise PolicyError(f"{path}.clients[{index}]: expected a string")
        known = set(known_clients)
        unknown = [c for c in raw_clients if c not in known]
        if unknown:
            raise PolicyError(
                f"{path}.clients: unknown client(s) {', '.join(map(repr, unknown))}. "
                f"Known: {', '.join(sorted(known))}"
            )
        if not raw_clients:
            raise PolicyError(f"{path}.clients: empty. Omit the field to mean all clients.")
        client_keys = frozenset(raw_clients)

    return Window(
        name=name,
        mode=MODE_NAMES[mode_name],
        days=_parse_days(_field(data, "days", path=path, kind=list), path=f"{path}.days"),
        start_min=start_min,
        end_min=end_min,
        client_keys=client_keys,
    )


def _parse_networks(raw: Sequence[Any], *, path: str) -> tuple[Network, ...]:
    networks: list[Network] = []
    for index, entry in enumerate(raw):
        where = f"{path}[{index}]"
        if not isinstance(entry, str) or not entry.strip():
            raise PolicyError(f"{where}: expected a non-empty string")
        networks.append(_parse_network(entry.strip(), path=where))
    return tuple(networks)


def _parse_domains(raw: Sequence[Any], *, path: str) -> tuple[str, ...]:
    out: list[str] = []
    for index, entry in enumerate(raw):
        if not isinstance(entry, str) or not is_domain_name(entry):
            raise PolicyError(
                f"{path}[{index}]: not a domain name — letters, digits, '-' and dots "
                "only (an international name in its xn-- form)")
        out.append(entry.lower())
    return tuple(out)


def _parse_lock(data: Mapping[str, Any], *, path: str) -> LockSettings:
    defaults = LockSettings()
    values: dict[str, int] = {}
    # One loop over the dataclass's own fields, so adding a setting doesn't
    # mean adding a near-identical validation branch here.
    names = [setting.name for setting in fields(LockSettings)]
    _reject_unknown_keys(data, names, path=path)
    for name in names:
        value = _field(data, name, path=path, kind=int, default=getattr(defaults, name))
        if value < 0:
            raise PolicyError(f"{path}.{name}: must not be negative, got {value}")
        values[name] = value
    # A zero-length confirm window would make a served wait unusable: the
    # request would expire the instant it became confirmable. A zero-length
    # unlock would be spent before it began.
    for name in ("confirm_window_minutes", "unlock_duration_minutes"):
        if values[name] < 1:
            raise PolicyError(f"{path}.{name}: must be at least 1")
    return LockSettings(**values)


def _refuse_lone_surrogates(node: Any) -> None:
    """Python's json accepts "\\ud800" (half of a UTF-16 pair) and the Mac's
    parser does not. Such a key once validated here, then crashed the rule
    generator on every tick — with nothing loaded."""
    texts = [node] if isinstance(node, str) else []
    if isinstance(node, Mapping):
        texts += list(node)
        for child in node.values():
            _refuse_lone_surrogates(child)
    elif isinstance(node, list):
        for child in node:
            _refuse_lone_surrogates(child)
    for text in texts:
        try:
            text.encode("utf-8")
        except UnicodeEncodeError as exc:
            raise PolicyError("the policy contains text that is not valid Unicode "
                              "(a lone \\ud800-style escape)") from exc


def parse(data: Mapping[str, Any]) -> Policy:
    """Validate an already-decoded policy document."""
    _refuse_lone_surrogates(data)
    _reject_unknown_keys(data, (
        "version", "timezone", "clients", "windows",
        "blocked_domains", "exempt_destinations", "lock",
    ), path="")
    version = _field(data, "version", path="", kind=int)
    if version != 1:
        raise PolicyError(f"version: only version 1 is supported, got {version}")

    clients = _parse_clients(_field(data, "clients", path="", kind=dict), path="clients")

    raw_windows = _field(data, "windows", path="", kind=list)
    windows: list[Window] = []
    for index, entry in enumerate(raw_windows):
        where = f"windows[{index}]"
        if not isinstance(entry, dict):
            raise PolicyError(f"{where}: expected an object")
        windows.append(_parse_window(entry, path=where, known_clients=clients))

    # Resolved here, not just read: an unresolvable zone makes every window
    # unevaluatable, so it must fail `validate` rather than the 03:00 tick.
    timezone_name = _field(data, "timezone", path="", kind=str, default="UTC")
    resolve_timezone(timezone_name)

    policy = Policy(
        timezone=timezone_name,
        lock=_parse_lock(_field(data, "lock", path="", kind=dict, default={}), path="lock"),
        clients=clients,
        windows=tuple(windows),
        blocked_domains=_parse_domains(
            _field(data, "blocked_domains", path="", kind=list, default=[]),
            path="blocked_domains",
        ),
        exempt_destinations=_parse_networks(
            _field(data, "exempt_destinations", path="", kind=list, default=[]),
            path="exempt_destinations",
        ),
    )
    found = _warnings(policy, timezone_given="timezone" in data)
    return replace(policy, warnings=found)


def _warnings(policy: Policy, *, timezone_given: bool) -> tuple[str, ...]:
    """What validates but probably isn't meant. Same checks and wording as the
    Mac's PolicyParsing.warnings."""
    found: list[str] = []
    if not timezone_given:
        found.append('no timezone given, so every window runs in UTC. '
                     'Add one, such as "timezone": "America/New_York"')
    for key in sorted(policy.clients):
        family = policy.clients[key].unmatched_family()
        if family is not None:
            found.append(f"{key} has no mac, so on the box its IPv{family} traffic "
                         "is not blocked. Add its mac address")
    if not policy.blocked_domains:
        for window in policy.windows:
            if window.mode is Mode.SOFT:
                found.append(f"window {window.name!r} is soft, but blocked_domains "
                             "is empty, so it blocks nothing")
    for index, network in enumerate(policy.exempt_destinations):
        if "/" in network.value:
            found.append(f"exempt_destinations[{index}] is a range, {network.value}: any "
                         "device in it can relay the internet to you during a block (a "
                         "proxy app on a phone). Exempt single devices where you can")
    if policy.lock.unlock_delay_minutes == 0:
        found.append("unlock_delay_minutes is 0: unlocks are instant, so this "
                     "policy has no commitment layer")
    return tuple(found)


def last_good_path(policy_path: Path) -> Path:
    """Where the daemon keeps a copy of the last policy it loaded cleanly, and
    falls back to if this one is damaged (__main__._load_for_run). Beside the
    policy, so on the same persistent, root-owned storage."""
    return policy_path.with_name(policy_path.stem + ".last-good.json")


def load(path: str | Path) -> Policy:
    """Read and validate a policy file."""
    file_path = Path(path)
    try:
        text = file_path.read_text(encoding="utf-8")
    except OSError as exc:
        raise PolicyError(f"cannot read policy file {file_path}: {exc}") from exc
    except UnicodeDecodeError as exc:
        # One flipped bit on an SD card. Used to escape as a traceback, which
        # stopped the daemon before its first apply.
        raise PolicyError(
            f"{file_path} is not valid UTF-8 (byte {exc.start}): the file is damaged"
        ) from exc
    try:
        data = json.loads(text)
    # ValueError covers JSONDecodeError and a number too long to convert;
    # RecursionError, nesting deeper than Python's stack.
    except (ValueError, RecursionError) as exc:
        raise PolicyError(f"{file_path} is not valid JSON: {exc}") from exc
    if not isinstance(data, dict):
        raise PolicyError(f"{file_path}: top level must be a JSON object")
    return parse(data)
