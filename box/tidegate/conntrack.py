# conntrack — ends a client's open connections when its block starts.
#
# GOTCHA: with OpenWrt flow offloading on, an established connection moves to
# a "flowtable" (a kernel fast path) and its packets skip our forward chain,
# so a stream opened before a window kept playing through it. The kernel's
# record of each connection is its "conntrack" entry; deleting that entry
# evicts the connection from the flowtable, so its next packet takes the
# normal path and meets our drop.
#
# Best effort, never enforcement: the drop rule is the block. A missing tool
# or a failed delete is a warning, and doctor keeps warning about offloading.
# Uses the `conntrack` command (OpenWrt: `opkg install conntrack`; Debian:
# `apt install conntrack`), shelled out via proc.py like nft.
#
# BYPASS: only addresses we know are ended — the policy's, and those the
# neighbour table shows for a listed MAC. A device the policy does not list
# keeps its offloaded connections when a block starts.

from __future__ import annotations

import ipaddress
import logging

from . import lan, proc
from .errors import EnforcementError
from .policy import Policy

logger = logging.getLogger(__name__)

#: What conntrack prints when no entry matched (it then exits 1). The device
#: simply had nothing open, which is not worth a warning.
_NOTHING_DELETED = "0 flow entries have been deleted"


class Conntrack:
    def __init__(
        self,
        *,
        binary: str = "conntrack",
        dry_run: bool = False,
        run_ip: lan.RunIp = lan.run_ip,
    ) -> None:
        self.binary = binary
        self.dry_run = dry_run
        self.run_ip = run_ip

    def addresses_of(self, policy: Policy, client_keys: frozenset[str]) -> list[str]:
        """Every address these clients are known by right now, in order."""
        clients = [policy.clients[key] for key in sorted(client_keys)]
        written = [s.value for c in clients for s in c.selectors if s.kind == "ip"]
        macs = {s.value for c in clients for s in c.selectors if s.kind == "mac"}
        seen = [n.address for n in lan.parse_neighbours(self.run_ip(["neigh", "show"]) or "")
                if n.mac in macs]
        return list(dict.fromkeys(written + seen))

    def end_connections(self, policy: Policy, client_keys: frozenset[str]) -> None:
        # Before the neighbour lookup: a dry run runs no command at all.
        if self.dry_run:
            logger.info("would end open connections of %s", ", ".join(sorted(client_keys)))
            return
        addresses = self.addresses_of(policy, client_keys)
        if not addresses:
            return
        if not proc.exists(self.binary):
            logger.warning(
                "%r is not installed, so connections open before this block are "
                "left running; with flow offloading on they skip the block until "
                "they close", self.binary)
            return
        for address in addresses:
            self._delete(address)

    def _delete(self, address: str) -> None:
        # -f, because conntrack assumes IPv4 unless told (conntrack(8)).
        try:
            family = f"ipv{ipaddress.ip_address(address).version}"
        except ValueError:
            logger.warning("not ending connections of %r: not an IP address", address)
            return
        try:
            result = proc.run([self.binary, "-D", "-f", family, "-s", address], check=False)
        except EnforcementError as exc:
            logger.warning("could not end open connections of %s: %s", address, exc)
            return
        output = result.stderr + result.stdout
        if result.returncode != 0 and _NOTHING_DELETED not in output:
            logger.warning("could not end open connections of %s: %s",
                           address, proc.describe(result))
