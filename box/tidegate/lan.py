# lan — what this box can see of its own network, read from the `ip` command.
#
# Three callers need it: doctor (who is on the LAN), conntrack.py (a listed
# MAC's current addresses) and the CLI (which address the status page should
# listen on). One parser for `ip` output, not three that drift.
#
# Terms, for a reader new to Linux networking:
#   - The "neighbour table" is the kernel's map from IP address to MAC for
#     devices on a directly attached link (ARP for IPv4, NDP for IPv6).
#   - The "default route" is where traffic for the internet leaves. Its
#     interface faces upstream (the modem); everything else is LAN-side.
#
# GOTCHA: every answer here is a snapshot. At boot the uplink may not be up
# yet, so there is no default route and "which interface is upstream" has
# no answer. Callers get None for that rather than a guess.

from __future__ import annotations

import re
from collections.abc import Callable
from dataclasses import dataclass

from . import proc
from .errors import TidegateError

RunIp = Callable[[list[str]], "str | None"]


def run_ip(args: list[str]) -> str | None:
    """stdout of `ip <args>`, or None if there is no `ip` or it failed."""
    if not proc.exists("ip"):
        return None
    try:
        result = proc.run(["ip", *args], check=False)
    except TidegateError:
        return None
    return result.stdout if result.returncode == 0 else None


@dataclass(frozen=True)
class Neighbour:
    address: str
    device: str
    #: Lower case, as the policy's MACs are.
    mac: str


#: e.g. "192.168.8.20 dev br-lan lladdr aa:bb:cc:dd:ee:ff REACHABLE". An entry
#: with no lladdr (FAILED, INCOMPLETE) has no device behind it, so is skipped.
_NEIGHBOUR = re.compile(
    r"^(\S+) dev (\S+) lladdr ((?:[0-9a-f]{2}:){5}[0-9a-f]{2})\b", re.MULTILINE
)

#: `ip -4 -o addr show` line, e.g.
#: "3: wlan0    inet 192.168.4.1/24 brd ... scope global wlan0".
#: "scope global" leaves out loopback and link-local addresses.
_ADDRESS = re.compile(
    r"^\d+:\s+(\S+)\s+inet\s+(\d{1,3}(?:\.\d{1,3}){3})/\d+.*\bscope global\b", re.MULTILINE
)

#: `ip -o link show` line, e.g. "5: eth0.10@eth0: <...>". The part after @
#: is the parent device, not part of the name.
_LINK = re.compile(r"^\d+:\s+([^:@\s]+)(?:@\S+)?:", re.MULTILINE)


def parse_neighbours(text: str) -> list[Neighbour]:
    return [Neighbour(*match) for match in _NEIGHBOUR.findall(text.lower())]


def upstream_devices(run_ip: RunIp = run_ip) -> set[str]:
    """Interfaces a default route leaves by. Empty when there is none yet."""
    return set(re.findall(r"\bdev (\S+)", run_ip(["route", "show", "default"]) or ""))


def address(interface: str | None = None, *, run_ip: RunIp = run_ip) -> str | None:
    """The LAN's IPv4 address on this box, or None when it cannot be told.

    With `interface`, that interface's address. Without, the address of the
    one interface that is not upstream; two candidates (the LAN and
    docker0, say) is no answer, because a wrong guess hides the status page
    from every phone on the LAN.
    """
    found = _ADDRESS.findall(run_ip(["-4", "-o", "addr", "show"]) or "")
    if interface is not None:
        mine = [ip for device, ip in found if device == interface]
        return mine[0] if mine else None
    upstream = upstream_devices(run_ip)
    if not upstream:
        return None
    candidates = {ip for device, ip in found if device not in upstream}
    return candidates.pop() if len(candidates) == 1 else None


def interface_problem(interface: str, *, run_ip: RunIp = run_ip) -> str | None:
    """Why `interface` can't be the LAN for --block-unknown-devices, or None.

    Only advice: the rule is built so that naming the wrong interface can't
    cut anyone off (ruleset.py), but it then blocks no unknown device either,
    and that should not pass quietly.
    """
    links = run_ip(["-o", "link", "show"])
    if links is None:
        return f"could not list interfaces to check {interface!r} (no `ip` command?)"
    if interface not in _LINK.findall(links):
        return f"there is no interface named {interface!r} on this box"
    if interface in upstream_devices(run_ip):
        return (f"{interface!r} carries the default route, so it faces upstream, "
                "not the LAN")
    return None
