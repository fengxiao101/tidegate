# doctor — checks whether this box is actually enforcing what it claims.
#
# Every other module answers "what should happen". This one answers "is it
# happening", which is a different question and the one that was going
# unasked. A blocker that quietly stopped blocking looks exactly like a
# blocker that is working, right up until you notice you've been online all
# week.
#
# What it can and cannot establish:
#
#   CAN   the policy parses; the generated ruleset is valid nftables syntax;
#         the rules nft actually has loaded match what we meant to load; the
#         configured devices are visible on this network, and which others
#         are there unblocked; flow offloading is off; the ledger and the
#         lock store agree; the scheduler has run recently; the files we obey
#         can only be changed by root.
#
#   CANNOT prove packets stop. The box is not the client, so reaching the
#         internet from here says nothing about whether the phone can. That
#         proof has to come from the client — ops/verify-from-client.sh.
#
# Every check reports rather than raises, so one failure doesn't hide the rest.

from __future__ import annotations

import re
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from datetime import datetime, timedelta
from enum import Enum
from pathlib import Path

from . import audit, files, heartbeat, lan, proc, ruleset, schedule
from .errors import TidegateError
from .lock import Instant, Lock
from .nft import Nft
from .policy import Mode, Policy, last_good_path


class Outcome(Enum):
    PASS = "pass"
    WARN = "warn"
    FAIL = "fail"
    #: The check doesn't apply here — usually "this isn't Linux".
    SKIP = "skip"


@dataclass(frozen=True)
class Check:
    name: str
    outcome: Outcome
    detail: str
    #: What to do about it, when there's something actionable.
    remedy: str = ""


def _mac_and_ip_values(text: str) -> set[str]:
    """MACs and IP addresses mentioned anywhere in some text.

    Used to compare intent against what nft reports. Textual comparison of
    whole rulesets is hopeless — nft reformats, reorders and expands sets — but
    the set of addresses being matched survives all of that.
    """
    macs = set(re.findall(r"\b(?:[0-9a-f]{2}:){5}[0-9a-f]{2}\b", text.lower()))
    ipv4 = set(re.findall(r"\b\d{1,3}(?:\.\d{1,3}){3}(?:/\d{1,2})?\b", text))
    ipv6 = set(re.findall(r"\b(?:[0-9a-f]{0,4}:){2,7}[0-9a-f]{0,4}(?:/\d{1,3})?\b", text.lower()))
    return macs | ipv4 | ipv6


# --- individual checks ------------------------------------------------------


def check_ruleset_syntax(policy: Policy, nft: Nft) -> Check:
    """The generated ruleset must be valid nftables syntax.

    Without this, a rule-generation bug surfaces as an apply failure, which
    trips fail-closed and blocks everything — a baffling way to discover you
    had a typo in a policy file.
    """
    name = "ruleset syntax"
    text = ruleset.build_panic(policy)  # The widest ruleset we would ever load.
    if not nft.is_available():
        return Check(
            name,
            Outcome.SKIP,
            "nft is not installed, so the syntax can't be checked here",
            "Run doctor on the box itself.",
        )
    try:
        nft.check(text)
    except TidegateError as exc:
        return Check(name, Outcome.FAIL, str(exc), "This is a bug — report it.")
    return Check(name, Outcome.PASS, "nft accepts the generated rules")


def check_rules_loaded(
    policy: Policy, nft: Nft, expected_blocked: frozenset[str]
) -> Check:
    """What nft has loaded must match what we believe we loaded."""
    name = "rules loaded"
    if not nft.is_available():
        return Check(name, Outcome.SKIP, "nft is not installed", "")
    live = nft.current_ruleset()
    if not live.strip():
        if not expected_blocked:
            return Check(
                name, Outcome.PASS, "nothing should be blocked and no table is loaded"
            )
        return Check(
            name,
            Outcome.FAIL,
            f"expected to be blocking {', '.join(sorted(expected_blocked))}, "
            "but our nft table is not loaded at all",
            "Run `apply --commit`, and check the service is enabled.",
        )

    # `run --block-unknown-devices` adds accepts for clients an unlock freed.
    # doctor cannot see run's flags; the rule's comment says it is on.
    unknown_on = ruleset.unknown_devices_interface(live)
    wanted = _mac_and_ip_values(
        ruleset.build(policy, expected_blocked, unknown_devices_on=unknown_on))
    actual = _mac_and_ip_values(live)
    missing = wanted - actual
    if missing:
        return Check(
            name,
            Outcome.FAIL,
            "these should be matched but are absent from the live rules: "
            + ", ".join(sorted(missing)),
            "Run `apply --commit`.",
        )
    extra = actual - wanted
    if extra:
        return Check(
            name,
            Outcome.WARN,
            "live rules match more than the policy calls for: " + ", ".join(sorted(extra)),
            "Usually a stale apply; `apply --commit` rewrites the table.",
        )
    return Check(name, Outcome.PASS, "live rules match the policy")


def check_clients_visible(policy: Policy) -> Check:
    """Every configured device should be findable on this network.

    This is the quiet killer. iOS rotates its Wi-Fi MAC per network, so a
    MAC-only client can stop matching with no error anywhere — the rules load
    fine, they just match nothing, and you are unprotected until you happen to
    notice.
    """
    name = "devices visible"
    if not proc.exists("ip"):
        return Check(
            name,
            Outcome.SKIP,
            "needs the `ip` command (Linux)",
            "Run doctor on the box itself.",
        )
    result = proc.run(["ip", "neigh", "show"], check=False)
    if result.returncode != 0:
        return Check(name, Outcome.WARN, proc.describe(result), "")

    seen = _mac_and_ip_values(result.stdout)
    missing: list[str] = []
    for client in policy.clients.values():
        if not any(selector.value in seen for selector in client.selectors):
            missing.append(client.label)
    if missing:
        return Check(
            name,
            Outcome.WARN,
            "not currently on this network: " + ", ".join(missing),
            "Fine if the device is away. If it is connected, its MAC has "
            "probably changed: put the new one in the policy, and turn off "
            "Private Wi-Fi Address for this network on the device. A static "
            "DHCP lease does not help — it is keyed on the old MAC.",
        )
    return Check(name, Outcome.PASS, "every configured device is reachable")


def _is_random_mac(mac: str) -> bool:
    """The "locally administered" bit (0x02 of the first byte): set by a
    device that made its MAC up, as phones do for Private Wi-Fi Address."""
    return int(mac[:2], 16) & 0x02 != 0


def check_unlisted_devices(
    policy: Policy, *, run_ip: lan.RunIp = lan.run_ip
) -> Check:
    """Devices on the LAN that the policy does not name.

    BYPASS: our chain's policy is accept, so these are never blocked — and a
    named phone that picks a new random MAC becomes one of them — unless
    `run --block-unknown-devices` is on, and then only during windows for
    every client (ruleset.py). doctor cannot see run's flags, so it warns
    either way.
    """
    name = "devices not in the policy are not blocked"
    neighbours = run_ip(["neigh", "show"])
    if neighbours is None:
        return Check(name, Outcome.SKIP, "needs the `ip` command (Linux)")
    # The interface the default route leaves by faces upstream; the modem
    # there is not a client, and warning about it forever would be noise.
    upstream = lan.upstream_devices(run_ip)
    named = {s.value for c in policy.clients.values() for s in c.selectors if s.kind == "mac"}
    strangers = sorted({
        neighbour.mac for neighbour in lan.parse_neighbours(neighbours)
        if neighbour.device not in upstream and neighbour.mac not in named
    })
    if not strangers:
        return Check(name, Outcome.PASS,
                     "every device seen here is in the policy; a new one, or a "
                     "new random MAC, would still pass")
    listed = ", ".join(f"{mac} (random)" if _is_random_mac(mac) else mac for mac in strangers)
    return Check(
        name, Outcome.WARN,
        f"never blocked, because the policy does not name them: {listed}",
        "Add any that should be blocked. One marked (random) may be a listed "
        "device with a new Private Wi-Fi Address; turn that off for this network. "
        "`run --block-unknown-devices` blocks them during windows for every "
        "client (box/README.md).",
    )


def check_flow_offloading(nft: Nft) -> Check:
    """Is OpenWrt's flow offloading on?

    GOTCHA: a "flowtable" is a kernel fast path. Once a connection is
    established the router moves it there, and its packets skip the forward
    hook — our drop included. So a block stops new connections only; ones
    already open (a video call, a stream) keep working until they close.
    """
    name = "flow offloading is off"
    live = _router_ruleset(nft, name)
    if isinstance(live, Check):
        return live
    if "flowtable" not in live:
        return Check(name, Outcome.PASS, "no flowtable loaded")
    return Check(
        name, Outcome.WARN,
        "a flowtable is loaded: connections open when a block starts skip "
        "our rules and keep working until they close",
        "Turn off software and hardware flow offloading: set flow_offloading "
        "and flow_offloading_hw to 0 in /etc/config/firewall (LuCI: Network > "
        "Firewall > Routing/NAT Offloading), then restart the firewall. "
        "Short of that, install `conntrack`: `run` then ends a client's open "
        "connections when its block starts.",
    )


def check_every_client_fully_matched(policy: Policy) -> Check:
    """Can each client's traffic be dropped in both IP families?

    A WARN, not a FAIL: on a network without IPv6 nothing escapes. But
    OpenWrt offers IPv6 by default and devices take it unasked, so on most
    real boxes an IPv4-only client is mostly unblocked.
    """
    name = "every client is matched in both IPv4 and IPv6"
    gaps = [
        f"{client.label} (IPv{family} passes)"
        for client in policy.clients.values()
        if (family := client.unmatched_family()) is not None
    ]
    if not gaps:
        return Check(name, Outcome.PASS, "every client has a mac, or addresses in both families")
    return Check(
        name, Outcome.WARN,
        "matched by one address family only: " + ", ".join(gaps),
        "add each device's mac to the policy — it is matched below IP, so it "
        "covers both families",
    )


def check_ledger_agrees(lock: Lock, log: audit.AuditLog) -> Check:
    """The audit log and the lock store must agree on emergencies spent.

    The log is append-only, so it can show more than the store but never
    fewer. More means the store was reset or damaged. That no longer refills
    the allowance — Lock._floored() takes the higher of the two counts, and
    writes it back on the next transition — so this reports an ATTEMPT rather
    than a broken limit. Still a FAIL: somebody went looking for the file.
    """
    name = "emergency ledger"
    recorded = log.count(audit.EMERGENCY_USED)
    claimed = lock.store.load().emergencies_used
    if recorded > claimed:
        return Check(
            name,
            Outcome.FAIL,
            f"the log records {recorded} emergency unlock(s) but the lock store "
            f"admits to {claimed}. The store has been reset, replaced or damaged.",
            f"The limit still holds: {recorded} is the count in force, and the "
            "next unlock transition writes it back to the store. Nothing to "
            "repair — but this did not happen by itself.",
        )
    if claimed > recorded:
        return Check(
            name,
            Outcome.WARN,
            f"the store reports {claimed} emergency unlock(s), more than the "
            f"log's {recorded} — the log was probably started later",
            "",
        )
    return Check(
        name, Outcome.PASS, f"both agree on {claimed} emergency unlock(s)"
    )


def check_not_force_cleared(log: audit.AuditLog) -> Check:
    """Whether enforcement is currently torn down by a deliberate bypass.

    `clear --force` is the sanctioned escape hatch, so it must not be a silent
    one. The test is which came last, a forced clear or a change in
    enforcement — so this goes back to PASS by itself once the block is
    re-armed, rather than crying wolf forever about a bypass months ago.
    """
    name = "forced clears"
    forced_lifetime = sum(
        1
        for event in log.events()
        if event.kind == audit.ENFORCEMENT_CLEARED and event.detail.get("forced")
    )
    latest = log.last(audit.ENFORCEMENT_CLEARED, audit.ENFORCEMENT_CHANGED)

    if (
        latest is not None
        and latest.kind == audit.ENFORCEMENT_CLEARED
        and latest.detail.get("forced")
    ):
        was = ", ".join(latest.detail.get("was_blocking", [])) or "unknown"
        return Check(
            name,
            Outcome.FAIL,
            f"enforcement was force-cleared at {latest.at:%Y-%m-%d %H:%M} while "
            f"blocking {was}, and has not been re-applied since",
            "Re-arm with `tidegate apply --commit`, or start the scheduler.",
        )

    if forced_lifetime:
        # Still a PASS: enforcement is back. But the count stays visible,
        # because hiding it would defeat the point of keeping a ledger.
        return Check(
            name,
            Outcome.PASS,
            f"enforcement is in force; {forced_lifetime} forced clear(s) on "
            "record from earlier",
        )
    return Check(name, Outcome.PASS, "none on record")


def _router_ruleset(nft: Nft, name: str) -> str | Check:
    """Every table loaded, the router's as well as ours, or the SKIP that
    check `name` reports when it can't be read."""
    if not nft.is_available():
        return Check(name, Outcome.SKIP, "nft not available to read the ruleset")
    live = nft.full_ruleset()
    if live is None:
        return Check(name, Outcome.SKIP, "cannot read the live ruleset (needs root)")
    return live


def check_dns_interception(policy: Policy, nft: Nft) -> Check:
    """Are clients actually forced to use our resolver?

    Soft mode sinkholes domains in dnsmasq, which does nothing at all for a
    client that simply points itself at 8.8.8.8 — no DNS-over-HTTPS needed,
    just a setting. The rules that close that live in the ROUTER's own nat and
    forward chains, not ours: tidegate rewrites `table inet tidegate` on
    every apply and would wipe anything added there
    (ops/firewall-dns-notes.md explains the layout).

    Which leaves a gap nothing else covers: the operator is told to add those
    rules by hand, and until now nothing checked that they had. A WARN, never
    a FAIL -- soft mode is convenience by design, and a box may deliberately
    not intercept DNS. Skipped entirely when the policy has no soft mode, so
    it cannot nag about something irrelevant.
    """
    name = "plaintext DNS is forced through us"
    uses_soft = any(window.mode is Mode.SOFT for window in policy.windows)
    if not uses_soft and not policy.blocked_domains:
        return Check(name, Outcome.SKIP, "this policy never uses soft mode")
    live = _router_ruleset(nft, name)
    if isinstance(live, Check):
        return live

    # Deliberately loose matching: a router may write `redirect to :53`,
    # `dnat to`, or a port-anchored variant, and insisting on one spelling
    # would report a working setup as broken.
    redirects = "53" in live and ("redirect" in live or "dnat" in live)
    refuses_dot = "853" in live

    missing = []
    if not redirects:
        missing.append("no redirect of port 53 to this box")
    if not refuses_dot:
        missing.append("port 853 (DNS-over-TLS) is not refused")
    if not missing:
        return Check(name, Outcome.PASS, "port 53 redirected, 853 refused")

    return Check(
        name,
        Outcome.WARN,
        "; ".join(missing) + " -- soft mode only filters clients that choose "
        "to use our resolver",
        "Add the rules in box/ops/firewall-dns-notes.md to the "
        "ROUTER's config, not ours: ours is rewritten on every apply. "
        "DNS-over-HTTPS still defeats soft mode either way.",
    )


def check_no_tampering(log: audit.AuditLog) -> Check:
    """Whether our rules have been removed from the kernel behind our back.

    Deliberately NOT a FAIL: by the time anyone reads this the rules are back,
    so enforcement is working and a red line would be wrong. But it must not
    be invisible either -- one `nft delete table inet tidegate` buys internet
    until the next tick, and before this existed it left no trace at all. A
    count here is what turns that from undetectable into merely cheap.
    """
    name = "rules removed behind our back"
    restored = log.count(audit.ENFORCEMENT_RESTORED)
    if not restored:
        return Check(name, Outcome.PASS, "never")

    latest = log.last(audit.ENFORCEMENT_RESTORED)
    when = f"{latest.at:%Y-%m-%d %H:%M}" if latest is not None else "unknown"
    return Check(
        name,
        Outcome.WARN,
        f"{restored} time(s), most recently {when} -- each one was restored "
        "within a tick",
        "If you did not do this, someone with root on this box did, or it "
        "crashed. Lower --tick to narrow the gap; the window is one tick wide.",
    )


def check_scheduler_recent(
    heartbeat_path: Path, now: datetime, *, max_age_minutes: int = 5
) -> Check:
    """The scheduler should have run recently.

    Rules persist when it dies, so the network stays blocked — but nothing
    moves to the next window, and reboot reconciliation stops happening. That
    is a blocker frozen in time, not one that is working.

    Reads the scheduler's own heartbeat (heartbeat.py). It used to read the
    lock state's last_seen_at, which `unlock`, `apply --commit` and `clear`
    also stamp — so one command at the shell made a dead scheduler pass.
    """
    name = "scheduler running"
    last_seen = heartbeat.last(heartbeat_path)
    if last_seen is None:
        return Check(
            name,
            Outcome.WARN,
            "no record of the scheduler ever running",
            "Start it with `run`, and install the service so it survives a reboot.",
        )
    age = now - last_seen
    if age > timedelta(minutes=max_age_minutes):
        return Check(
            name,
            Outcome.FAIL,
            f"last ran {int(age.total_seconds() // 60)} minute(s) ago",
            "Schedules are not advancing. Check the service is running.",
        )
    return Check(name, Outcome.PASS, f"last ran {int(age.total_seconds())}s ago")


def check_commitment_configured(policy: Policy) -> Check:
    """A zero delay means there is no commitment layer, only a switch."""
    name = "commitment layer"
    settings = policy.lock
    if settings.unlock_delay_minutes == 0:
        return Check(
            name,
            Outcome.WARN,
            "unlock_delay_minutes is 0, so unlocking is instant",
            "Set a delay, or this is a toggle rather than a commitment.",
        )
    return Check(
        name,
        Outcome.PASS,
        f"{settings.unlock_delay_minutes}m wait, "
        f"{settings.emergency_allowance} lifetime emergencies",
    )


# --- the whole run ----------------------------------------------------------


#: Filesystems that do not survive a reboot.
_VOLATILE_FILESYSTEMS = frozenset({"tmpfs", "ramfs"})


def _mount_type(resolved: str, mounts_text: str) -> str | None:
    """The filesystem type holding an already-resolved path: the longest mount
    point that contains it. None if /proc/mounts says nothing about it."""
    best_point, best_type = "", None
    for line in mounts_text.splitlines():
        fields = line.split()
        if len(fields) < 3:
            continue
        point, fstype = fields[1], fields[2]
        inside = resolved == point or resolved.startswith(point.rstrip("/") + "/")
        if inside and len(point) >= len(best_point):
            best_point, best_type = point, fstype
    return best_type


def check_ledger_survives_reboot(
    ledger: Path,
    *,
    mounts: Path = Path("/proc/mounts"),
    resolve: Callable[[Path], str] = lambda path: str(path.resolve()),
) -> Check:
    """Whether the ledger is on storage that outlives a reboot.

    The ledger floors the lifetime emergency count. In RAM, every reboot
    refills the allowance — and on OpenWrt /var is RAM, which is where it used
    to live. Measured on OpenWrt 25.12: two emergencies left before a reboot,
    three after. A FAIL, because it quietly defeats the commitment layer.
    """
    name = "the emergency ledger survives a reboot"
    try:
        mounts_text = mounts.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return Check(name, Outcome.SKIP, "no /proc/mounts to ask (not Linux)")
    # The file may not exist yet; its directory decides where it will land.
    where = ledger if ledger.exists() else ledger.parent
    # Resolving symlinks is the whole point: /var/lib/... becomes /tmp/lib/...
    # on OpenWrt, and only the resolved path meets the tmpfs mount.
    fstype = _mount_type(resolve(where), mounts_text)
    if fstype in _VOLATILE_FILESYSTEMS:
        return Check(
            name, Outcome.FAIL,
            f"{ledger} is on {fstype}, which is RAM: every reboot wipes it and "
            "refills the emergency allowance",
            "use the default (/etc/tidegate/audit.jsonl) — remove any "
            "--audit-log that points under /var or /tmp",
        )
    return Check(name, Outcome.PASS, f"{ledger} is on {fstype or 'persistent storage'}")


#: Written by ops/tidegate-ntp.hotplug when OpenWrt's NTP client syncs.
CLOCK_SYNCED_MARKER = Path("/var/run/tidegate.clock-synced")


def check_clock_synchronised(
    *,
    openwrt: bool | None = None,
    marker: Path = CLOCK_SYNCED_MARKER,
    timedatectl: Callable[[], str | None] | None = None,
) -> Check:
    """Has the wall clock been set from the network since this boot?

    BYPASS: the schedule follows the wall clock, and routers and Pis have no
    battery-backed clock. After a power-cycle the time comes from the newest
    file on flash (OpenWrt's sysfixtime) until NTP answers — so someone who
    blocks NTP on the upstream modem and power-cycles the box can make it
    believe it is earlier than it is, and skip a window. Waits and unlocks are
    unaffected: they use the monotonic clock. A WARN rather than refusing to
    enforce until synced (D15 in docs/05-roadmap.md explains the trade-off):
    a misconfigured NTP would otherwise block a household indefinitely.
    """
    name = "the clock has been synchronised since boot"
    remedy = (
        "the schedule follows this clock, and there is no battery to keep it. "
        "Check NTP is enabled (OpenWrt: System > System > Time synchronisation) "
        "and that nothing blocks it upstream"
    )
    if openwrt is None:
        openwrt = Path("/etc/openwrt_release").exists()
    if openwrt:
        if marker.exists():
            return Check(name, Outcome.PASS, f"NTP reported in at {marker.read_text().strip()}")
        return Check(name, Outcome.WARN, "no NTP sync recorded since boot", remedy)

    answer = (timedatectl or _timedatectl_synchronised)()
    if answer is None:
        return Check(name, Outcome.SKIP, "neither OpenWrt nor timedatectl here")
    if answer == "yes":
        return Check(name, Outcome.PASS, "timedatectl says NTPSynchronized=yes")
    return Check(name, Outcome.WARN, f"timedatectl says NTPSynchronized={answer}", remedy)


def _timedatectl_synchronised() -> str | None:
    try:
        result = proc.run(
            ["timedatectl", "show", "-p", "NTPSynchronized", "--value"], check=False
        )
    except TidegateError:
        return None
    return result.stdout.strip() if result.returncode == 0 else None


def check_file_trust(paths: Sequence[Path]) -> Check:
    """Can anyone but root edit what this daemon obeys?

    The point of running the blocker on a box the owner has no root on is that
    they cannot change its mind. A policy file or lock store writable by their
    account undoes that completely: editing the deadline in
    /var/lib/tidegate/lock.json ends any wait instantly, with nothing in the
    ledger to show it. Cheapest bypass there is, and invisible.
    """
    name = "only root can change what we obey"
    problems = [problem for path in paths for problem in files.trust_problems(path)]
    if problems:
        extra = "" if len(problems) == 1 else f" (and {len(problems) - 1} more)"
        return Check(
            name,
            Outcome.FAIL,
            problems[0] + extra,
            "chown root:root and chmod go-w every path above, then re-run.",
        )
    return Check(
        name,
        Outcome.PASS,
        f"{len(paths)} path(s) checked, with their parent directories",
    )


def _paths_we_obey(policy_path: Path | None, *state: Path) -> list[Path]:
    """Every file the daemon takes orders from in this run. Includes the
    last-good policy once it exists: the daemon obeys it when the policy is
    damaged, so whoever can write it chooses the rules."""
    paths = [path for path in (policy_path, *state) if path is not None]
    if policy_path is not None and last_good_path(policy_path).exists():
        paths.append(last_good_path(policy_path))
    return paths


def run_all(
    policy: Policy,
    *,
    nft: Nft,
    heartbeat_path: Path,
    lock: Lock,
    log: audit.AuditLog,
    policy_path: Path | None = None,
    now: datetime | None = None,
) -> list[Check]:
    instant = Instant.now(schedule.local_now(policy, now=now))
    granted = lock.granted_clients(instant, policy.client_keys())
    expected = schedule.blocked_now(policy, instant.wall, granted)
    return [
        check_commitment_configured(policy),
        check_ruleset_syntax(policy, nft),
        check_rules_loaded(policy, nft, expected),
        check_clients_visible(policy),
        check_unlisted_devices(policy),
        check_every_client_fully_matched(policy),
        check_ledger_agrees(lock, log),
        check_not_force_cleared(log),
        check_no_tampering(log),
        check_ledger_survives_reboot(log.path),
        check_dns_interception(policy, nft),
        check_flow_offloading(nft),
        check_clock_synchronised(),
        check_scheduler_recent(heartbeat_path, instant.wall),
        check_file_trust(
            # The paths this run is actually using, not the defaults: the file
            # we read is the one that has to be beyond the owner's reach.
            _paths_we_obey(policy_path, lock.store.path, log.path)
        ),
    ]


def worst(checks: list[Check]) -> Outcome:
    """The most severe outcome present, for an exit code."""
    for outcome in (Outcome.FAIL, Outcome.WARN):
        if any(check.outcome is outcome for check in checks):
            return outcome
    return Outcome.PASS
