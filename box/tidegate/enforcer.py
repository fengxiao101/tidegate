# enforcer — decides what should be blocked and makes it so.
#
# This is where fail-closed lives. If we can't apply the rules we want, we try
# to block everything instead and report loudly. Never the other way round: a
# blocker that quietly stops blocking is worse than no blocker, because it's
# trusted (CLAUDE.md section 4).

from __future__ import annotations

import logging
from dataclasses import dataclass
from datetime import datetime

from . import audit, dns, ruleset, schedule
from .conntrack import Conntrack
from .lock import Instant, Lock
from .errors import EnforcementError
from .nft import Nft
from .policy import Mode, Policy

logger = logging.getLogger(__name__)


@dataclass(frozen=True)
class Result:
    """What one apply did. Returned rather than printed so the CLI and the
    scheduler can each present it their own way."""

    moment: datetime
    blocked: frozenset[str]
    soft: frozenset[str]
    ruleset_text: str
    changed: bool
    #: Set when the desired rules failed and we fell back to blocking
    #: everything. The CLI turns this into a visible, non-zero exit.
    panicked_with: str | None = None
    #: Clients whose block is currently lifted by an unlock grant. Reported
    #: rather than silently folded into `blocked`, so "nothing blocked"
    #: can't mean two different things.
    granted: frozenset[str] = frozenset()
    #: Devices the policy does not list are dropped too (opt-in).
    unknown_blocked: bool = False

    @property
    def ok(self) -> bool:
        return self.panicked_with is None

    def summary(self) -> str:
        if self.panicked_with is not None:
            return f"FAILED CLOSED — all clients blocked: {self.panicked_with}"
        if self.granted:
            # Say so explicitly: an unlock in force is the one state where
            # "nothing blocked" would be actively misleading.
            return f"unlocked: {', '.join(sorted(self.granted))}"
        if not self.blocked and not self.soft:
            return "nothing blocked"
        parts = []
        if self.blocked:
            parts.append(f"blocked: {', '.join(sorted(self.blocked))}")
        if self.unknown_blocked:
            parts.append("blocked: devices not in the policy")
        if self.soft:
            parts.append(f"soft: {', '.join(sorted(self.soft))}")
        return "; ".join(parts)


class Enforcer:
    def __init__(
        self,
        policy: Policy,
        *,
        nft: Nft | None = None,
        dns_writer: dns.BlocklistWriter | None = None,
        lock: Lock | None = None,
        log: audit.AuditLog | None = None,
        conntrack: Conntrack | None = None,
        unknown_devices_on: str | None = None,
    ) -> None:
        self.policy = policy
        self.nft = nft if nft is not None else Nft()
        self.dns_writer = dns_writer
        #: Optional so enforcement works with no commitment layer configured.
        #: A missing lock means nothing is ever granted, which is the safe way
        #: round: absence of the lock can't unblock anything.
        self.lock = lock
        #: The ledger answers "was the block ever actually in force?", which
        #: current state cannot. Optional, and a missing one never changes
        #: what gets enforced — it only loses the record.
        self.log = log
        #: Last text we successfully applied. NOT used to skip applies —
        #: every tick loads the ruleset again, which is what makes a flushed
        #: table heal itself. It decides two other things: whether this change
        #: is worth an audit line, and whether an empty kernel means tampering
        #: or just "we have not applied anything yet".
        self._applied_text: str | None = None
        #: Ends a client's open connections when its block starts (B2 in
        #: docs/09). Optional: tests and previews run without it.
        self.conntrack = conntrack
        #: The LAN interface for `--block-unknown-devices`, or None when off.
        self.unknown_devices_on = unknown_devices_on
        #: Clients the last loaded ruleset blocked. Against this, "newly
        #: blocked" means a block that started this tick. Empty at startup, so
        #: a restart mid-window ends connections again, which is harmless.
        self._blocked_before: frozenset[str] = frozenset()

    def desired(
        self, moment: datetime, *, granted: frozenset[str] = frozenset()
    ) -> tuple[frozenset[str], frozenset[str], str]:
        """What should be in force at `moment`.

        Pure — grants are passed in rather than loaded here, so this stays safe
        to call for previews.
        """
        blocked = schedule.blocked_now(self.policy, moment, granted)
        soft = schedule.clients_in_mode(self.policy, moment, Mode.SOFT) - granted
        text = ruleset.build(self.policy, blocked,
                             unknown_devices_on=self._unknown_devices_now(moment, granted))
        return blocked, soft, text

    def _unknown_devices_now(self, moment: datetime, granted: frozenset[str]) -> str | None:
        """The LAN interface if strangers are to be dropped at `moment`."""
        if self.unknown_devices_on is None:
            return None
        if not schedule.unknown_devices_blocked(self.policy, moment, granted):
            return None
        return self.unknown_devices_on

    def _enforcement_was_removed(self) -> bool:
        """Did our table vanish between the last apply and this one?

        Only askable once we have applied something. At startup, after a
        reboot and after `clear`, an absent table is the expected state — and
        _applied_text is None in exactly those three cases, which is why this
        leans on it rather than on a separate flag that could disagree.

        Costs one `nft list` per tick. Cheap next to being unable to tell
        enforcement apart from the appearance of it.
        """
        if self._applied_text is None:
            return False
        return not self.nft.table_is_loaded()

    def apply(self, *, now: datetime | None = None) -> Result:
        moment = schedule.local_now(self.policy, now=now)
        granted = self._tick_lock(moment)
        try:
            blocked, soft, text = self.desired(moment, granted=granted)
        # Any failure to build the rules still ends in a block. It used to
        # escape this method, and the daemon logged it every tick with
        # nothing loaded at all.
        except Exception as exc:
            return self._fail_closed(moment, frozenset(), frozenset(),
                                     reason=f"could not build the rules: {exc}")
        changed = text != self._applied_text

        try:
            # Ask the kernel before we overwrite it, or we destroy the
            # evidence: applying is a full replacement, so after this the
            # table looks the same whether or not someone had removed it.
            removed = self._enforcement_was_removed()
            # Syntax-check before loading. A generation bug would otherwise
            # surface as an apply failure, trip fail-closed and block
            # everything — a baffling way to find out a policy had a typo.
            # Checking first means we can say what actually went wrong.
            self.nft.check(text)
            self.nft.apply(text)
        # Not just EnforcementError: a UnicodeEncodeError from nft.check once
        # went past this, so neither the rules nor the fallback were loaded.
        except Exception as exc:
            return self._fail_closed(moment, blocked, soft, reason=str(exc))

        self._applied_text = text
        self._end_connections_of_newly_blocked(blocked)
        if removed:
            # Loud, because this is the one event the owner cannot infer from
            # anything else: the rules are back, so nothing looks wrong now.
            logger.warning(
                "our table was not in the kernel although we had loaded it. "
                "Restored by this apply. Something on this box removed it: "
                "`nft delete table inet tidegate`, a crash, or a reboot "
                "that did not re-apply before we looked"
            )
            self._record(audit.ENFORCEMENT_RESTORED, moment, blocked=sorted(blocked))
        if changed:
            self._record(
                audit.ENFORCEMENT_CHANGED,
                moment,
                blocked=sorted(blocked),
                soft=sorted(soft),
                granted=sorted(granted),
            )
        # DNS is convenience, not enforcement, so a failure here is logged and
        # does not trigger fail-closed — over-blocking on a sinkhole glitch
        # would be a worse trade than the soft list being stale.
        if self.dns_writer is not None:
            try:
                self.dns_writer.write(self.policy, active=bool(soft))
            # ValueError covers UnicodeDecodeError from a damaged file, which
            # once escaped apply() after the rules had already loaded.
            except (OSError, ValueError, EnforcementError) as exc:
                # Includes "wrote the file but couldn't reload dnsmasq": soft
                # mode is not in effect, so say so loudly.
                logger.warning("DNS blocklist not in effect: %s", exc)

        return Result(
            moment=moment,
            blocked=blocked,
            soft=soft,
            ruleset_text=text,
            changed=changed,
            granted=granted,
            unknown_blocked=self._unknown_devices_now(moment, granted) is not None,
        )

    def _tick_lock(self, moment: datetime) -> frozenset[str]:
        """Advance the lock's clock and report what it grants.

        A failure here grants nothing and lets enforcement continue. That's the
        safe direction: a broken lock file must never unblock the network, and
        it must never stop us blocking either.
        """
        if self.lock is None:
            return frozenset()
        try:
            # Both clocks read once, together, so the tick and the grant
            # lookup can't straddle a clock change.
            instant = Instant.now(moment)
            self.lock.tick(instant)
            return self.lock.granted_clients(instant, self.policy.client_keys())
        except Exception as exc:
            # Anything, not just OSError: a value json accepts but the code
            # cannot use (an adversarial review used 1e999, which raised
            # OverflowError) skipped nft.apply on every tick while the daemon
            # looked alive. The docstring always promised this; the clause
            # did not deliver it.
            logger.error("lock state not updated (%s) — granting nothing", exc)
            return frozenset()

    def _fail_closed(
        self,
        moment: datetime,
        blocked: frozenset[str],
        soft: frozenset[str],
        *,
        reason: str,
    ) -> Result:
        logger.error("could not apply rules (%s) — blocking every client", reason)
        panic_text = self._panic_text()
        # Recorded on the way in, not on every tick of the same failure: a
        # line every 30 seconds is flash wear on a router and buries the
        # events that matter. And before the attempt: if loading the panic
        # ruleset also fails we raise, and an unrecorded fail-closed is the
        # one event the ledger most needs to show.
        if self._applied_text != panic_text:
            self._record(audit.FAILED_CLOSED, moment, reason=reason)
        try:
            # Deliberately not syntax-checked first: if we are already in the
            # failure path, loading the strictest ruleset we have matters more
            # than validating it, and apply reports its own errors anyway.
            self.nft.apply(panic_text)
            self._applied_text = panic_text
            self._end_connections_of_newly_blocked(frozenset(self.policy.client_keys()))
        except EnforcementError as exc:
            # Both attempts failed, so we don't know what's loaded. Say so
            # rather than return a Result that implies anything is enforced.
            raise EnforcementError(
                f"could not apply rules ({reason}) and the fallback also failed "
                f"({exc}). Network state is unknown. "
                "Recover with: sudo nft delete table inet tidegate"
            ) from exc
        return Result(
            moment=moment,
            blocked=frozenset(self.policy.client_keys()),
            soft=soft,
            ruleset_text=panic_text,
            changed=True,
            panicked_with=reason,
            unknown_blocked=self.unknown_devices_on is not None,
        )

    def _panic_text(self) -> str:
        """Block every named client, or, if the policy can't even produce
        that, every routed packet. The same bug that broke the normal rules
        can break build_panic, which shares their code."""
        try:
            # Strangers too, if the owner opted in: the failure that brought
            # us here may be the one that would have told us a window is on.
            return ruleset.build_panic(self.policy, unknown_devices_on=self.unknown_devices_on)
        except Exception as exc:
            logger.error("could not build the panic rules either (%s) — "
                         "dropping all forwarded traffic", exc)
            return ruleset.DROP_EVERYTHING

    def _end_connections_of_newly_blocked(self, blocked: frozenset[str]) -> None:
        """Once per block start, never per tick: ending connections every 30
        seconds would gain nothing. Called only after the drop is loaded, or
        a connection could reopen before the rule lands."""
        newly_blocked = blocked - self._blocked_before
        self._blocked_before = blocked
        if self.conntrack is None or not newly_blocked:
            return
        try:
            self.conntrack.end_connections(self.policy, newly_blocked)
        # Anything: this is best effort, and the drop is already loaded.
        except Exception as exc:
            logger.warning("open connections not ended at block start: %s", exc)

    def clear(self, *, now: datetime | None = None, force: bool = False) -> None:
        """Remove all enforcement. Manual recovery, not a scheduled action.

        Gated: clearing while a block is in force *is* an unlock, and an
        ungated one would make the whole commitment layer decoration. The gate
        lives here and not in the CLI so any future caller inherits it.

        BYPASS: anyone with root on this box can run
        `nft delete table inet tidegate` and skip all of this. That is
        unavoidable, and it is why the intended setup is that the owner does
        not hold root here (see the threat model in docs/02). What the gate
        buys is that the easy path has the same friction as `unlock`, and that
        taking the hard path leaves a line in the ledger — including the
        hardest path, since a table deleted by hand is noticed and recorded on
        the next tick (ENFORCEMENT_RESTORED). The gap is one tick wide.
        """
        moment = schedule.local_now(self.policy, now=now)
        granted = self._tick_lock(moment)
        blocked, _soft, _text = self.desired(moment, granted=granted)

        if blocked and not force:
            raise EnforcementError(
                "clearing now would unblock "
                f"{', '.join(sorted(blocked))} while a block is in force. "
                "Use `unlock request` to go through the wait, or "
                "`clear --force` to override — which is recorded."
            )

        self.nft.delete_table()
        self._applied_text = None
        # Nothing is blocked now, so the next block is a start again.
        self._blocked_before = frozenset()
        self._record(
            audit.ENFORCEMENT_CLEARED,
            moment,
            forced=bool(force and blocked),
            was_blocking=sorted(blocked),
        )
        if force and blocked:
            outcome = "would be, in a dry run — nothing recorded" if self.nft.dry_run \
                else "recorded"
            logger.error(
                "enforcement force-cleared while blocking %s — %s",
                ", ".join(sorted(blocked)), outcome,
            )

    def _record(self, kind: str, moment: datetime, **detail) -> None:
        if self.log is not None:
            self.log.record(kind, moment, **detail)
