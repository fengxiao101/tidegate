# dns — generates a dnsmasq blocklist for SOFT mode.
#
# BYPASS: DNS filtering is defeated by any client using DNS-over-HTTPS to a
# hardcoded resolver, which modern browsers do by default. Treat this module as
# convenience only. The nftables DROP in ruleset.py is the enforcement. Never
# let the UI describe soft mode as a block.
#
# To make this worth anything at all, the box must also refuse outbound DNS it
# doesn't serve — see ops/firewall-dns-notes.md.
#
# WATCH OUT: writing the file changes nothing on its own, and a SIGNAL will
# not help — dnsmasq's man page says SIGHUP does not re-read the config, and
# this file is config (docs/01 §6). It has to be RESTARTED. That was
# wrong here for as long as this file existed: the ladder ended in
# `killall -HUP dnsmasq`, reported success, and left soft mode doing nothing.
# ops/soft-mode-check.sh now asks a real resolver instead of trusting us.

from __future__ import annotations

from pathlib import Path

from . import files, proc
from .errors import EnforcementError
from .policy import Policy, is_domain_name

#: dnsmasq reads every *.conf here when it starts. On OpenWrt its jail cannot
#: see this directory, so ops/tidegate.init passes the path dnsmasq does see.
DEFAULT_PATH = Path("/etc/dnsmasq.d/tidegate-blocklist.conf")

_HEADER = (
    f"{files.GENERATED_HEADER}\n"
    "# Convenience only: trivially bypassed by DNS-over-HTTPS.\n"
)


def render(policy: Policy, *, active: bool) -> str:
    """The file's contents.

    Pure, so it's testable. When `active` is false we emit an empty list rather
    than deleting the file, so dnsmasq's config set never changes shape and a
    reload can't fail because a file vanished.
    """
    if not active or not policy.blocked_domains:
        return _HEADER + "# No domains blocked right now.\n"
    # `address=/domain/` with no IP returns NXDOMAIN — "no such domain" — for
    # the domain AND its subdomains, so one line covers www. too. It does NOT
    # answer 0.0.0.0, whatever the obvious reading suggests; `address=/d/#`
    # is the 0.0.0.0 form. NXDOMAIN is the better answer here: a client gets a
    # resolution failure rather than a connection to nothing, which fails
    # faster and reads as "blocked" rather than "broken".
    # The parser already refuses these; this is the backstop, so a gap there
    # can never become a dnsmasq directive (dhcp-script= runs programs).
    unsafe = [domain for domain in policy.blocked_domains if not is_domain_name(domain)]
    if unsafe:
        raise EnforcementError(f"refusing to write unsafe domains into dnsmasq: {unsafe!r}")
    lines = [f"address=/{domain}/" for domain in policy.blocked_domains]
    return _HEADER + "\n".join(lines) + "\n"


#: Tried in order until one works. OpenWrt ships the init script; a Pi running
#: Debian uses systemd.
#:
#: RESTART, not reload, and no SIGHUP at all. dnsmasq's man page is explicit:
#: "SIGHUP does NOT re-read the configuration file" (docs/01 §6). This
#: file IS configuration, so a signal cannot apply it — and `systemctl reload
#: dnsmasq` is a HUP on at least some distributions, which makes a reload no
#: better. Measured against dnsmasq 2.93: two SIGHUPs changed nothing, a
#: restart took effect immediately.
#:
#: A restart means a sub-second DNS gap for the whole network. That is the
#: right trade: these run at window boundaries, a few times a day, and the
#: alternative was reporting success while soft mode did nothing.
RELOAD_COMMANDS = (
    ["/etc/init.d/dnsmasq", "restart"],
    ["systemctl", "restart", "dnsmasq"],
)


class BlocklistWriter:
    """Writes the blocklist and tells dnsmasq to re-read it.

    The write is skipped when the contents are unchanged, so the scheduler
    doesn't reload the resolver on every tick — unless the last reload failed.
    """

    def __init__(
        self,
        path: Path | str = DEFAULT_PATH,
        *,
        dry_run: bool = False,
        reload_commands: tuple[list[str], ...] = RELOAD_COMMANDS,
    ) -> None:
        self.path = Path(path)
        self.dry_run = dry_run
        self.reload_commands = reload_commands
        #: Set when the file was written but dnsmasq has not read it. Kept in
        #: memory because the file alone can't say: after a failed reload it
        #: already matches, and comparing with it skipped the retry forever.
        self._reload_owed = False

    def write(self, policy: Policy, *, active: bool) -> bool:
        """Returns whether dnsmasq was given new contents. Retries a failed
        reload on every call until one succeeds."""
        text = render(policy, active=active)
        unchanged = self._on_disk() == text
        if unchanged and not self._reload_owed:
            return False
        if self.dry_run:
            return True
        if not unchanged:
            # 0644, not the default 0600: dnsmasq reads this file as its own
            # user, and there is nothing secret in a domain list. The
            # directory it lives in is root's, which is what keeps it honest.
            files.write_atomic(self.path, text, mode=0o644)
            self._reload_owed = True
        self.reload()
        self._reload_owed = False
        return True

    def _on_disk(self) -> str | None:
        """The file's contents, or None if absent. Undecodable bytes become
        U+FFFD, so a damaged file reads as different and is rewritten."""
        if not self.path.exists():
            return None
        return self.path.read_text(encoding="utf-8", errors="replace")

    def reload(self) -> None:
        """Ask dnsmasq to re-read its config.

        Raises if every method fails: a blocklist dnsmasq hasn't read is not a
        blocklist, and reporting success would be a lie. The enforcer catches
        this and logs it without tripping fail-closed, because soft mode is
        convenience and over-blocking on a resolver hiccup is the worse trade.
        """
        attempts: list[str] = []
        for command in self.reload_commands:
            if not proc.exists(command[0]):
                attempts.append(f"{command[0]}: not installed")
                continue
            result = proc.run(command, check=False)
            if result.returncode == 0:
                return
            attempts.append(f"{' '.join(command)}: {proc.describe(result)}")
        raise EnforcementError(
            "wrote the blocklist but could not reload dnsmasq, so it is not in "
            "effect. Tried: " + "; ".join(attempts)
        )
