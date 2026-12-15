# CLI entry point: `tidegate <command>` once installed, or
# `python3 -m tidegate <command>` from this directory.
#
# Commands:
#   validate  parse the policy and report what it means
#   status    what's in force right now
#   apply     apply once
#   run       the scheduler loop, for the service manager (--dry-run: log only)
#   serve     status page only, no enforcement
#   rules     print the nftables ruleset without loading it
#   unlock    request / confirm / cancel / emergency (the commitment layer)
#   doctor    is this box actually enforcing what it claims?
#   log       recent audit events
#   clear     remove all enforcement (manual recovery)
#
# apply, unlock and clear change nothing without --commit: they run the real
# checks against a dry-run store and say what they would do. Same as the Mac.

from __future__ import annotations

import argparse
import functools
from datetime import datetime, timedelta, timezone
from dataclasses import dataclass
import logging
import signal
import sys
import threading
from collections.abc import Callable
from pathlib import Path

from . import (__version__, audit, dns, doctor, files, heartbeat, lan, lock as lock_module,
               ruleset, schedule, strictness, ui)
from .conntrack import Conntrack
from .enforcer import Enforcer
from .policy import MODE_NAMES, Mode, Policy, last_good_path, load
from .errors import TidegateError, PolicyError
from .nft import Nft
from .lock import (
    Instant,
    Lock,
    LockStore,
    Phase,
    deadline_of,
    is_emergency_grant,
    phase_of,
)

DEFAULT_POLICY_PATH = Path("/etc/tidegate/policy.json")

#: How often `run` re-evaluates. Windows have minute resolution, so 30s means
#: a block starts within half a minute of its scheduled time.
DEFAULT_TICK_SECONDS = 30

#: --host value meaning "the LAN address if it can be told, else every
#: interface, said out loud" (_resolve_host).
AUTO_HOST = "auto"


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="tidegate", description="Layer 0 of the internet blocker."
    )
    parser.add_argument("--version", action="version", version=f"tidegate {__version__}")
    parser.add_argument(
        "--policy",
        type=Path,
        default=DEFAULT_POLICY_PATH,
        help=f"policy file (default: {DEFAULT_POLICY_PATH})",
    )
    parser.add_argument(
        "--lock-store",
        type=Path,
        default=lock_module.DEFAULT_STORE_PATH,
        help=f"lock state file (default: {lock_module.DEFAULT_STORE_PATH})",
    )
    parser.add_argument(
        "--audit-log",
        type=Path,
        default=audit.DEFAULT_PATH,
        help=f"append-only event log (default: {audit.DEFAULT_PATH})",
    )
    parser.add_argument(
        "--dns-blocklist",
        type=Path,
        default=dns.DEFAULT_PATH,
        help=f"where soft mode's dnsmasq blocklist goes (default: {dns.DEFAULT_PATH})",
    )
    parser.add_argument(
        "--heartbeat",
        type=Path,
        default=heartbeat.DEFAULT_PATH,
        help=f"written each tick by `run`, read by doctor (default: {heartbeat.DEFAULT_PATH})",
    )
    parser.add_argument(
        "--verbose", action="store_true", help="log at debug level"
    )
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("validate", help="parse the policy and summarise it")
    sub.add_parser("status", help="show what is in force right now")

    apply_cmd = sub.add_parser("apply", help="apply the current policy once")
    apply_cmd.add_argument(
        "--commit",
        action="store_true",
        help="actually load the rules (without this, prints them and exits)",
    )
    _add_unknown_device_flags(apply_cmd)

    run_cmd = sub.add_parser("run", help="scheduler loop")
    run_cmd.add_argument(
        "--tick",
        type=int,
        default=DEFAULT_TICK_SECONDS,
        help=f"seconds between checks (default: {DEFAULT_TICK_SECONDS})",
    )
    run_cmd.add_argument(
        "--serve", action="store_true", help="also run the status page"
    )
    _add_page_flags(run_cmd)
    _add_unknown_device_flags(run_cmd)
    run_cmd.add_argument(
        "--dry-run", action="store_true", help="evaluate and log, change nothing"
    )

    serve_cmd = sub.add_parser("serve", help="status page only, no enforcement")
    _add_page_flags(serve_cmd)
    _add_lan_interface_flag(serve_cmd)

    unlock_cmd = sub.add_parser("unlock", help="the commitment layer")
    unlock_cmd.add_argument(
        "action",
        choices=("status", "request", "confirm", "cancel", "emergency"),
        help="what to do",
    )
    unlock_cmd.add_argument(
        "--clients",
        nargs="+",
        metavar="KEY",
        help="limit the unlock to these clients (default: all)",
    )
    # Nothing that spends or lifts anything happens without --commit, as the
    # README promises and as the Mac requires. Without it the step runs
    # against a dry-run store, so a refusal ("no emergencies left") still
    # shows, and nothing is saved or recorded. A newcomer trying
    # `unlock emergency` to see what it does used to spend one for life.
    _add_commit_flag(unlock_cmd)

    rules_cmd = sub.add_parser(
        "rules", help="print the nftables ruleset without loading it"
    )
    rules_cmd.add_argument(
        "--mode",
        choices=tuple(MODE_NAMES),
        help="ignore the schedule and show this mode for every client",
    )
    _add_unknown_device_flags(rules_cmd)

    sub.add_parser("doctor", help="check that enforcement is really in effect")
    sub.add_parser(
        "blocking", help="yes/no: is a block in force (for the install gates)")
    compare_cmd = sub.add_parser(
        "compare", help="is NEW at least as strict as --policy, everywhere?")
    compare_cmd.add_argument("new", type=Path, help="the policy that would replace it")

    log_cmd = sub.add_parser("log", help="recent audit events")
    log_cmd.add_argument("-n", "--count", type=int, default=20, help="how many")

    forced_cmd = sub.add_parser(
        "record-forced", help="record a forced install or uninstall (for ops/)")
    forced_cmd.add_argument("action", choices=("install", "uninstall"))
    _add_commit_flag(forced_cmd)

    clear_cmd = sub.add_parser("clear", help="remove all enforcement")
    clear_cmd.add_argument(
        "--force",
        action="store_true",
        help="clear even while a block is in force (recorded in the ledger)",
    )
    _add_commit_flag(clear_cmd)
    return parser


def _add_page_flags(command: argparse.ArgumentParser) -> None:
    command.add_argument(
        "--host", default=AUTO_HOST,
        help="address for the status page. The default, auto, uses the LAN "
             "address when there is exactly one candidate, else every "
             "interface (logged); give the LAN address to be sure the "
             "upstream network can't reach it",
    )
    command.add_argument("--port", type=int, default=ui.DEFAULT_PORT)


def _add_lan_interface_flag(command: argparse.ArgumentParser) -> None:
    command.add_argument(
        "--lan-interface", metavar="NAME",
        help="the LAN-side interface (OpenWrt: br-lan). Needed by "
             "--block-unknown-devices; with --host auto, its address is used",
    )


def _add_unknown_device_flags(command: argparse.ArgumentParser) -> None:
    _add_lan_interface_flag(command)
    command.add_argument(
        "--block-unknown-devices", action="store_true",
        help="during a block_all window for every client, also drop devices "
             "the policy does not list (needs --lan-interface; see README)",
    )


def _unknown_devices_on(args: argparse.Namespace) -> str | None:
    """The LAN interface to drop unknown devices on, or None.

    A bad combination is logged and the option left off rather than
    refused: refusing would stop `run`, and with it every block.
    """
    if not args.block_unknown_devices:
        return None
    interface = args.lan_interface
    if interface is None:
        logging.error("--block-unknown-devices needs --lan-interface; "
                      "devices the policy does not list are NOT blocked")
        return None
    if not ruleset.is_safe_interface(interface):
        logging.error("--lan-interface %r is not an interface name; devices the "
                      "policy does not list are NOT blocked", interface)
        return None
    return interface


def _resolve_host(host: str, *, lan_interface: str | None) -> str:
    """The address the status page binds. Every interface is the fallback,
    never silent: there the page is reachable from upstream too."""
    if host != AUTO_HOST:
        return host
    found = lan.address(lan_interface)
    if found is None:
        logging.warning(
            "could not tell which address is the LAN, so the status page listens "
            "on every interface, upstream included. Pass --host <LAN address> to "
            "narrow it")
        return ui.DEFAULT_HOST
    logging.info("status page address: %s (the LAN address)", found)
    return found


def _add_commit_flag(command: argparse.ArgumentParser) -> None:
    command.add_argument(
        "--commit", action="store_true",
        help="actually do it; without this, only report what would happen",
    )


def _say_dry_run(what: str) -> None:
    print(f"dry run: {what}. Nothing was changed — add --commit to do it.")


@dataclass(frozen=True)
class Paths:
    """Where this run keeps its state, built once from the command line rather
    than threaded through every command as separate arguments."""

    lock_store: Path
    audit_log: Path
    #: Soft mode's dnsmasq blocklist. OpenWrt's init script points this at its
    #: dnsmasq instance's conf-dir, the only directory that jail can see.
    dns_blocklist: Path
    #: Proof the scheduler loop is alive. Written only by `run`.
    heartbeat: Path


def _make_lock(policy: Policy, paths: Paths, *, dry_run: bool = False) -> Lock:
    return Lock(
        policy.lock,
        LockStore(paths.lock_store, dry_run=dry_run),
        audit.AuditLog(paths.audit_log, dry_run=dry_run),
        # Waits count only during a block (lock.py's header).
        restricted_at=functools.partial(schedule.restricted_now, policy),
    )


def _make_enforcer(
    policy: Policy, paths: Paths, *, dry_run: bool, unknown_devices_on: str | None = None
) -> Enforcer:
    return Enforcer(
        policy,
        nft=Nft(dry_run=dry_run),
        dns_writer=dns.BlocklistWriter(paths.dns_blocklist, dry_run=dry_run),
        lock=_make_lock(policy, paths, dry_run=dry_run),
        log=audit.AuditLog(paths.audit_log, dry_run=dry_run),
        conntrack=Conntrack(dry_run=dry_run),
        unknown_devices_on=unknown_devices_on,
    )


# --- commands ----------------------------------------------------------------


def cmd_validate(policy: Policy) -> int:
    print(f"policy OK — timezone {policy.timezone}")
    print(f"{len(policy.clients)} client(s):")
    for client in policy.clients.values():
        selectors = ", ".join(f"{s.kind}={s.value}" for s in client.selectors)
        print(f"  {client.key:<12} {client.label}  [{selectors}]")
    print(f"{len(policy.windows)} window(s):")
    for window in policy.windows:
        scope = "all" if window.client_keys is None else ",".join(sorted(window.client_keys))
        crosses = " (crosses midnight)" if window.crosses_midnight else ""
        span = (
            f"{schedule.format_time(window.start_min)}"
            f"-{schedule.format_time(window.end_min)}"
        )
        print(
            f"  {window.name:<16} {window.mode.name.lower():<10} "
            f"{schedule.format_days(window.days)} {span}{crosses} -> {scope}"
        )
    if policy.blocked_domains:
        print(f"{len(policy.blocked_domains)} blocked domain(s) (soft mode only)")
    settings = policy.lock
    print(
        f"lock: {settings.unlock_delay_minutes}m wait, "
        f"{settings.confirm_window_minutes}m to confirm, "
        f"{settings.unlock_duration_minutes}m unlocked, "
        f"{settings.emergency_allowance} emergencies"
    )
    for warning in policy.warnings:
        print(f"warning: {warning}", file=sys.stderr)
    return 0


def cmd_status(policy: Policy, lock: Lock) -> int:
    moment = schedule.local_now(policy)
    print(f"{moment.isoformat(timespec='seconds')}  ({policy.timezone})")
    granted = lock.granted_clients(Instant.now(moment), policy.client_keys())
    for state in schedule.client_states(policy, moment):
        countdown = schedule.format_countdown(state.minutes_until_change)
        reasons = f"  [{', '.join(state.reasons)}]" if state.reasons else ""
        if state.key in granted:
            # The schedule's next change is irrelevant while an unlock is in
            # force; the lock line below reports when blocks actually return.
            print(f"  {state.label:<18} {'unlocked':<10} (by unlock){reasons}")
        else:
            print(f"  {state.label:<18} {state.mode.name.lower():<10} {countdown}{reasons}")
    _print_lock(lock, moment)
    return 0


#: What the phase's deadline means, for the one line we print about it.
_DEADLINE_LABELS = {
    Phase.WAITING: "confirmable at",
    Phase.CONFIRMABLE: "confirm before",
    Phase.GRANTED: "blocks return at",
}


def _print_lock(lock: Lock, moment) -> None:
    instant = Instant.now(moment)
    state = lock.state(instant)
    phase = phase_of(state, instant)
    remaining = lock.emergencies_remaining(state)
    print(f"lock: {phase.value}  ({remaining} emergency unlock(s) left)")
    deadline = deadline_of(state, instant)
    if deadline is not None:
        note = " (emergency)" if is_emergency_grant(state, instant) else ""
        print(f"  {_DEADLINE_LABELS[phase]} {deadline:%H:%M}{note}")


def cmd_unlock(
    policy: Policy, lock: Lock, action: str, clients: list[str] | None, *, commit: bool
) -> int:
    moment = schedule.local_now(policy)
    if action == "status":
        _print_lock(lock, moment)
        return 0

    # Only the two actions that *start* an unlock take a scope. Confirm uses
    # the scope stored with the pending request, so accepting --clients there
    # would silently ignore it.
    scope = None
    if clients:
        if action not in ("request", "emergency"):
            why = " (the scope comes from the request)" if action == "confirm" else ""
            print(f"error: --clients does not apply to `unlock {action}`{why}", file=sys.stderr)
            return 2
        unknown = [c for c in clients if c not in policy.clients]
        if unknown:
            print(f"error: unknown client(s): {', '.join(unknown)}", file=sys.stderr)
            return 2
        scope = frozenset(clients)

    # Written out rather than dispatched by name: these four have genuinely
    # different signatures, and collapsing them into one call shape hid a
    # TypeError until the CLI was run by hand.
    instant = Instant.now(moment)
    if action == "request":
        lock.request(instant, scope=scope)
    elif action == "confirm":
        lock.confirm(instant)
    elif action == "cancel":
        lock.cancel(instant)
    elif action == "emergency":
        lock.emergency(instant, scope=scope)
    else:
        raise AssertionError(f"unhandled unlock action {action!r}")

    if not commit:
        # The step ran against a dry-run store: it was allowed, and nothing
        # was saved, spent or recorded.
        _say_dry_run(f"`unlock {action}` would go ahead")
        return 0

    _print_lock(lock, moment)
    if action in ("request", "confirm", "emergency"):
        print("Run `apply --commit` or let the scheduler pick this up.")
    return 0


def cmd_rules(
    policy: Policy, paths: Paths, mode_name: str | None, *, unknown_devices_on: str | None
) -> int:
    """Print what would be loaded, without loading it.

    Parity with `tidegatectl rules` on the Mac. A destructive change you
    cannot read before applying is not reviewable, and until this existed the
    only way to see a blocked period's ruleset was to wait for one.
    """
    # dry_run throughout: this command must not be able to touch nft, the DNS
    # blocklist, the lock or the ledger, whatever else goes wrong.
    enforcer = _make_enforcer(policy, paths, dry_run=True,
                              unknown_devices_on=unknown_devices_on)
    moment = schedule.local_now(policy)

    if mode_name is None:
        blocked, soft, text = enforcer.desired(moment)
    else:
        # A hypothetical: every client in the named mode, schedule ignored.
        # No --at and no time travel, because `rules` is read-only anyway and
        # a second way to ask "what about then?" would be a second thing to
        # keep in step with the schedule.
        mode = MODE_NAMES[mode_name]
        everyone = frozenset(policy.clients)
        blocked = everyone if mode is Mode.BLOCK_ALL else frozenset()
        soft = everyone if mode is Mode.SOFT else frozenset()
        strangers_on = unknown_devices_on if mode is Mode.BLOCK_ALL else None
        text = ruleset.build(policy, blocked, unknown_devices_on=strangers_on)

    print(text)
    print(f"# blocked: {', '.join(sorted(blocked)) or 'nobody'}", file=sys.stderr)
    if soft:
        # The same honesty the Mac's `rules` prints: nftables matches
        # addresses, so a domain list is not in this file at all.
        print(
            f"# soft: {', '.join(sorted(soft))} — NOT in these rules. Soft mode is"
            " the DNS sinkhole only, and DNS-over-HTTPS defeats it. Never"
            " present it as enforcement.",
            file=sys.stderr,
        )
    print("# nothing was loaded — this command only prints", file=sys.stderr)
    return 0


def cmd_apply(
    policy: Policy, paths: Paths, *, commit: bool, unknown_devices_on: str | None = None
) -> int:
    enforcer = _make_enforcer(policy, paths, dry_run=not commit,
                              unknown_devices_on=unknown_devices_on)
    result = enforcer.apply()
    if not commit:
        print(result.ruleset_text)
        print(f"# would be: {result.summary()}", file=sys.stderr)
        print("# dry run — pass --commit to load these rules", file=sys.stderr)
        return 0
    print(result.summary())
    # Fail-closed is a real failure even though the block is in force. Non-zero
    # so a service manager and a human both notice.
    return 0 if result.ok else 1


def cmd_compare(policy: Policy, new_path: Path) -> int:
    """Exit 0 if the policy at `new_path` blocks at least as much as `policy`
    everywhere, else 1 with each way it is looser (strictness.py). The
    install gate lets a tightening through during a block on this."""
    found = strictness.loosenings(policy, load(new_path))
    if not found:
        print("at least as strict, everywhere")
        return 0
    print("looser:")
    for line in found:
        print(f"  {line}")
    return 1


def cmd_record_forced(audit_log: Path, action: str, *, commit: bool) -> int:
    """A change forced through during a block, into the ledger: one writer
    for install.sh and uninstall.sh, with the fields the Mac's
    `tidegatectl record-forced` writes."""
    if not commit:
        _say_dry_run(f"a forced {action} would be recorded in {audit_log}")
        return 0
    audit.AuditLog(audit_log).record(
        audit.ENFORCEMENT_CLEARED, datetime.now(timezone.utc), forced=True, by=action)
    print(f"recorded in {audit_log}")
    return 0


def cmd_blocking(policy: Policy, lock: Lock) -> int:
    """yes (exit 0) or no (exit 1): is a block in force, for install.sh's and
    uninstall.sh's gates. The live table alone was not enough: `nft delete
    table` empties it, and the uninstaller then went ahead unrecorded. The
    schedule and the lock say what *should* be in force, and deleting the
    table changes neither. Either one blocking means yes. Same on the Mac
    (PfRuleset.blockInForce)."""
    moment = schedule.local_now(policy)
    instant = Instant.now(moment)
    granted = lock.granted_clients(instant, policy.client_keys())
    decided = schedule.blocked_now(policy, moment, granted)
    try:
        live = Nft().current_ruleset()
    except TidegateError:  # no nft here (a laptop): the schedule decides
        live = ""
    blocking = bool(decided) or " drop" in live
    print("yes" if blocking else "no")
    return 0 if blocking else 1


def _refuse_a_foreign_policy(args: argparse.Namespace, paths: Paths) -> None:
    """Changing the installed state takes the installed policy, nothing else.

    `unlock request --commit --policy weak.json` used to take the delay, the
    unlock's length and the emergency allowance from weak.json: an instant,
    year-long unlock that the ledger recorded as an ordinary one. A test
    setup with its own lock store (--lock-store) is unaffected. Same rule on
    the Mac (CommandFlags.foreignPolicyRefusal).
    """
    # `serve` too: it builds a real lock over the given store, and its
    # buttons used weak.json's settings (third adversarial review). Not
    # `record-forced`: it only appends to the ledger, and refusing it would
    # lose the record of the very change it documents.
    changes_state = getattr(args, "commit", False) or args.command == "serve" or (
        args.command == "run" and not args.dry_run)
    if args.command == "record-forced":
        return
    if not changes_state or not files.same_file(paths.lock_store, lock_module.DEFAULT_STORE_PATH):
        return
    if not files.same_file(args.policy, DEFAULT_POLICY_PATH):
        raise TidegateError(
            f"with --commit, only the installed policy ({DEFAULT_POLICY_PATH}) counts, "
            f"not {args.policy}. To change it: ops/install.sh --policy {args.policy}"
        )
    # The ledger too: `--audit-log /dev/null` spent an emergency with no
    # record, and deleting lock.json then refilled the allowance.
    if not files.same_file(paths.audit_log, audit.DEFAULT_PATH):
        raise TidegateError(
            f"with --commit, changes to the installed lock are recorded in the installed "
            f"ledger ({audit.DEFAULT_PATH}), not {paths.audit_log}")
    # And the file must still be the one the scheduler loaded (its last-good
    # copy). Editing it under a running scheduler changes nothing enforced,
    # but a committed unlock re-read it: delay 0, a year-long unlock. Not
    # `run`, which defines what is in force.
    last_good = last_good_path(DEFAULT_POLICY_PATH)
    if args.command != "run" and last_good.exists() and DEFAULT_POLICY_PATH.exists() \
            and DEFAULT_POLICY_PATH.read_bytes() != last_good.read_bytes():
        raise TidegateError(
            f"{DEFAULT_POLICY_PATH} differs from the policy the scheduler is enforcing "
            f"({last_good}): it was edited, or is damaged. Install it with "
            "ops/install.sh (which checks it), or put the file back.")


def _note_a_loosening(previous_path: Path, policy: Policy, audit_log: Path) -> None:
    """If the policy now loaded is looser anywhere than the one the scheduler
    ran before (its last-good copy), log it and put it in the ledger. A
    change through the installer during a block is already gated; this is
    for an edit and a restart by hand. Never stops enforcement."""
    try:
        previous = load(previous_path) if previous_path.exists() else None
        looser = strictness.loosenings(previous, policy) if previous else []
        if looser:
            logging.warning("POLICY LOOSENED since the last run: %s", "; ".join(looser))
            ledger = audit.AuditLog(audit_log)
            ledger.record(audit.POLICY_LOOSENED, datetime.now(timezone.utc), loosenings=looser)
    except Exception as exc:  # a record, not a reason to stop enforcing
        logging.warning("could not compare with the previous policy: %s", exc)


def _load_as_enforced(policy_path: Path) -> tuple[Policy, bool]:
    """The policy the scheduler enforces: this one if it loads, otherwise the
    last one that did. Also says whether it fell back. Read-only;
    _load_for_run adds the last-good bookkeeping.

    Not just PolicyError: any exception here means "unusable", and one that
    escaped (a TypeError from a malformed window) once skipped the fallback.
    """
    try:
        return load(policy_path), False
    except Exception as exc:
        last_good = last_good_path(policy_path)
        if not last_good.exists():
            raise
        logging.error(
            "POLICY UNUSABLE (%s) — enforcing the last good copy, %s, until it is fixed",
            exc, last_good,
        )
        return load(last_good), True


def _explain_fallback(policy_path: Path) -> None:
    """What the daemon does about the damaged policy — checked, not assumed:
    the last-good copy can be refused too (by a newer, stricter version)."""
    last_good = last_good_path(policy_path)
    if not last_good.exists():
        return
    try:
        load(last_good)
    except PolicyError as exc:
        print(
            f"WARNING: the last good copy, {last_good}, is refused too ({exc}). "
            "A running scheduler keeps the rules it last loaded, but after a "
            "restart or reboot NOTHING is enforced. Fix the policy now.",
            file=sys.stderr,
        )
        return
    print(
        f"note: the scheduler keeps enforcing the last policy that loaded "
        f"cleanly, {last_good}, until this one is fixed.",
        file=sys.stderr,
    )


def _load_for_run(policy_path: Path, audit_log: Path) -> Policy:
    """The policy the daemon enforces: this one if it loads, otherwise the
    last one that did.

    nftables does not survive a reboot, so a daemon that refuses to start on a
    damaged policy enforces NOTHING after the next power blip — the box's
    worst failure, and measured: one flipped bit did it. Falling back is safe
    in the direction that matters: damaging the file cannot loosen anything,
    because what runs instead is the older, already-trusted policy. The copy is
    written only when the policy changes, so flash wear is nil.
    """
    policy, fell_back = _load_as_enforced(policy_path)
    if fell_back:
        return policy
    last_good = last_good_path(policy_path)
    current = policy_path.read_bytes()
    _note_a_loosening(last_good, policy, audit_log)
    if not last_good.exists() or last_good.read_bytes() != current:
        try:
            files.write_atomic(last_good, current.decode("utf-8"), mode=0o644)
        except OSError as exc:
            logging.warning("could not keep a last-good copy at %s: %s", last_good, exc)
    return policy


def cmd_run(
    policy_path: Path,
    paths: Paths,
    *,
    tick: int,
    serve: bool,
    host: str,
    port: int,
    dry_run: bool,
    unknown_devices_on: str | None = None,
    lan_interface: str | None = None,
) -> int:
    # Loaded once, on purpose. If the enforcer re-read the file every tick,
    # editing policy.json would be a one-step unlock that skipped the wait
    # entirely. Combined with leaving the rules loaded on exit (below), the
    # only supported way out is `unlock` or `clear`, both of which are gated.
    #
    # TODO(phase-2): a signal (SIGHUP) to reload deliberately, so tightening a
    # policy doesn't need a restart while loosening one still can't be sneaked
    # in. Until then: restart the service.
    policy = _load_for_run(policy_path, paths.audit_log)
    _log_unknown_devices(unknown_devices_on)
    enforcer = _make_enforcer(policy, paths, dry_run=dry_run,
                              unknown_devices_on=unknown_devices_on)

    stop = threading.Event()
    # Handle SIGTERM/SIGINT so a service restart exits cleanly. We deliberately
    # leave the rules loaded on exit: dropping enforcement because the daemon
    # stopped would be exactly the silent unblock we've promised not to ship.
    # Recovery is `clear`, run by a human.
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())

    if serve:
        # The enforcer's policy, not the file: an edit isn't in force until
        # a restart, so the page must not show it as if it were.
        _start_status_page(lambda: enforcer.policy, enforcer.lock,
                           _resolve_host(host, lan_interface=lan_interface), port)

    logging.info("scheduler started (tick %ds, dry_run=%s)", tick, dry_run)
    while not stop.is_set():
        try:
            result = enforcer.apply()
            if result.changed:
                logging.info("applied: %s", result.summary())
            if not result.ok:
                logging.error("%s", result.summary())
        except TidegateError as exc:
            # Keep looping: a transient failure shouldn't end enforcement, and
            # the next tick retries. Already logged at error level.
            logging.error("tick failed: %s", exc)
        except Exception:
            # Anything else too. A daemon that dies stops applying the
            # schedule, and procd gives up respawning after a few quick
            # crashes — so one recurring bug would freeze the rules wherever
            # they were. Logged with the traceback, retried next tick.
            logging.exception("tick failed unexpectedly")
        # After every tick, whatever it did: this says the loop is alive, and
        # doctor has its own checks for whether the ticks are succeeding.
        if not dry_run:
            heartbeat.beat(paths.heartbeat, datetime.now(timezone.utc))
        stop.wait(tick)

    logging.info("scheduler stopped (rules left in place)")
    return 0


def _log_unknown_devices(interface: str | None) -> None:
    """Say at every start whether strangers are blocked. The option lives in
    the service file, not the policy, so turning it off is not a policy
    change the ledger would catch; this line is its record.

    BYPASS: root can turn the option off with no ledger entry. Root can also
    delete the table, so this is no new hole (docs/02 threat model).
    """
    if interface is None:
        logging.info("devices the policy does not list: never blocked "
                     "(--block-unknown-devices is off)")
        return
    logging.info("devices the policy does not list: blocked on %s during "
                 "block_all windows for every client", interface)
    problem = lan.interface_problem(interface)
    if problem is not None:
        logging.error("--lan-interface: %s. Unknown devices are probably NOT "
                      "being blocked", problem)


def _start_status_page(
    policy_provider: Callable[[], Policy], lock: Lock | None, host: str, port: int
) -> bool:
    """Start the status page in a thread. False, logged, if it cannot.

    The page is convenience; enforcement is the product. It used to be
    started with no guard, so its failure took the daemon down before the
    first apply — measured on OpenWrt, where it crashed on a missing codec.

    A LAN address that won't bind (not up yet at boot) falls back to every
    interface: for an owner without root the page is the only way to ask
    for an unlock, and losing it would strand them in a block.
    """
    hosts = [host] if host == ui.DEFAULT_HOST else [host, ui.DEFAULT_HOST]
    for candidate in hosts:
        try:
            # The page shares the enforcer's Lock object, so a button press and
            # the next scheduler tick can't disagree about what's granted.
            server = ui.make_server(policy_provider, lock=lock, host=candidate, port=port)
            break
        except Exception:
            logging.warning("status page could not start on %s:%d", candidate, port,
                            exc_info=True)
    else:
        logging.error("status page could not start on port %d — enforcing without it",
                      port)
        return False
    threading.Thread(target=server.serve_forever, daemon=True).start()
    logging.info("status page on %s:%d", candidate, port)
    return True


def cmd_serve(
    policy_path: Path, paths: Paths, *, host: str, port: int, lan_interface: str | None = None
) -> int:
    policy = load(policy_path)
    host = _resolve_host(host, lan_interface=lan_interface)
    server = ui.make_server(
        lambda: load(policy_path),
        lock=_make_lock(policy, paths),
        host=host,
        port=port,
    )
    print(f"status page on http://{host}:{port}  (ctrl-c to stop)")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


#: How recent a heartbeat means the scheduler is still running. Four default
#: ticks (DEFAULT_TICK_SECONDS): long enough to cover a slow one, short
#: enough that a service stopped a few minutes ago is not mistaken for live.
_SCHEDULER_ALIVE = timedelta(minutes=2)


def cmd_clear(policy: Policy, paths: Paths, *, force: bool, commit: bool) -> int:
    # Read before clearing. The scheduler's own heartbeat, not the lock's
    # last_seen_at, which clear itself would have just refreshed.
    last_beat = heartbeat.last(paths.heartbeat)
    # Without --commit the gate still runs (a refusal still shows) against a
    # dry-run enforcer, which removes and records nothing.
    enforcer = _make_enforcer(policy, paths, dry_run=not commit)
    enforcer.clear(force=force)
    if not commit:
        forced = " (forced, and recorded)" if force else ""
        _say_dry_run(f"`clear` would remove all enforcement{forced}")
        return 0
    if force:
        print("enforcement removed (forced — recorded in the audit ledger)")
    else:
        print("enforcement removed")
    # Not refused, because "ran 20 seconds ago" is also true of a service
    # someone has just stopped. But said plainly: a running scheduler puts the
    # rules back on its next tick and records that as tampering, so a clear
    # that looks done would quietly not be.
    if last_beat is not None:
        age = datetime.now(timezone.utc) - last_beat
        if age < _SCHEDULER_ALIVE:
            print(
                f"note: the scheduler ran {int(age.total_seconds())}s ago. If it is still "
                "running it will put the rules back within one tick. Stop it first:\n"
                "  /etc/init.d/tidegate stop && /etc/init.d/tidegate disable   # OpenWrt\n"
                "  systemctl disable --now tidegate                               # systemd",
                file=sys.stderr,
            )
    return 0


#: Marker per outcome. Plain ASCII so it reads the same over ssh anywhere.
_OUTCOME_MARKS = {
    doctor.Outcome.PASS: "ok  ",
    doctor.Outcome.WARN: "warn",
    doctor.Outcome.FAIL: "FAIL",
    doctor.Outcome.SKIP: "skip",
}


def cmd_doctor(policy: Policy, paths: Paths, policy_path: Path) -> int:
    log = audit.AuditLog(paths.audit_log)
    checks = doctor.run_all(
        policy,
        nft=Nft(),
        heartbeat_path=paths.heartbeat,
        lock=_make_lock(policy, paths),
        log=log,
        policy_path=policy_path,
    )
    for check in checks:
        print(f"[{_OUTCOME_MARKS[check.outcome]}] {check.name}: {check.detail}")
        if check.remedy and check.outcome in (doctor.Outcome.WARN, doctor.Outcome.FAIL):
            print(f"         -> {check.remedy}")

    print()
    print(
        "doctor cannot prove packets stop — the box is not the client.\n"
        "For that, run ops/verify-from-client.sh on a blocked device."
    )
    # Non-zero on FAIL so a cron or a service can notice. A WARN is
    # informational and must not page anyone.
    return 1 if doctor.worst(checks) is doctor.Outcome.FAIL else 0


def cmd_log(log_path: Path, count: int) -> int:
    events = audit.AuditLog(log_path).events()
    if not events:
        print(f"no events recorded in {log_path}")
        return 0
    for event in events[-count:]:
        detail = " ".join(f"{k}={v}" for k, v in sorted(event.detail.items()) if v is not None)
        print(f"{event.at:%Y-%m-%d %H:%M:%S}  {event.kind:<20} {detail}")
    print(f"\n{len(events)} event(s) total in {log_path}")
    return 0


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s %(levelname)-7s %(message)s",
    )

    try:
        # `run` and `serve` take a path rather than a loaded policy: `serve`
        # re-reads it per request, while `run` keeps the policy it started
        # with and shows that one (see cmd_run). The rest load once, here.
        paths = Paths(args.lock_store, args.audit_log, args.dns_blocklist, args.heartbeat)
        _refuse_a_foreign_policy(args, paths)
        if args.command == "log":
            return cmd_log(paths.audit_log, args.count)
        if args.command == "run":
            return cmd_run(
                args.policy,
                paths,
                tick=args.tick,
                serve=args.serve,
                host=args.host,
                port=args.port,
                dry_run=args.dry_run,
                unknown_devices_on=_unknown_devices_on(args),
                lan_interface=args.lan_interface,
            )
        if args.command == "serve":
            return cmd_serve(args.policy, paths, host=args.host, port=args.port,
                             lan_interface=args.lan_interface)
        # Before the policy is loaded: an uninstall can be forced past a
        # damaged or missing one, and must still be recorded.
        if args.command == "record-forced":
            return cmd_record_forced(paths.audit_log, args.action, commit=args.commit)

        if args.command == "blocking":
            # As the scheduler sees it: a damaged policy means the last-good
            # copy is what is enforced, not "no block" (third review).
            in_force, _ = _load_as_enforced(args.policy)
            return cmd_blocking(in_force, _make_lock(in_force, paths, dry_run=True))
        policy = load(args.policy)
        if args.command == "validate":
            return cmd_validate(policy)
        if args.command == "status":
            return cmd_status(policy, _make_lock(policy, paths))
        if args.command == "rules":
            return cmd_rules(policy, paths, args.mode,
                             unknown_devices_on=_unknown_devices_on(args))
        if args.command == "apply":
            return cmd_apply(policy, paths, commit=args.commit,
                             unknown_devices_on=_unknown_devices_on(args))
        if args.command == "unlock":
            return cmd_unlock(
                policy,
                _make_lock(policy, paths, dry_run=not args.commit),
                args.action,
                args.clients,
                commit=args.commit,
            )
        if args.command == "compare":
            return cmd_compare(policy, args.new)
        if args.command == "doctor":
            return cmd_doctor(policy, paths, args.policy)
        if args.command == "clear":
            return cmd_clear(policy, paths, force=args.force, commit=args.commit)
    except TidegateError as exc:
        print(f"error: {exc}", file=sys.stderr)
        # The daemon does not stop on a damaged policy; it falls back. Every
        # command that fails on the same file should say so, or the owner sees
        # only "damaged" and assumes enforcement has stopped (or has not).
        if isinstance(exc, PolicyError):
            _explain_fallback(args.policy)
        return 2
    except KeyboardInterrupt:
        return 130

    raise AssertionError(f"unhandled command {args.command!r}")


if __name__ == "__main__":
    sys.exit(main())
