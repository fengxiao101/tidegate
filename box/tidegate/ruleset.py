# ruleset — turns a set of blocked clients into nftables rule text.
#
# Pure string generation, no side effects, so it's fully testable on a laptop
# with no `nft` installed. nft.py is the only module that actually runs things.
#
# Background, because this is unlikely to be familiar:
#   - nftables is Linux's packet filter (the successor to iptables).
#   - A "table" holds chains; a "chain" is an ordered list of rules.
#   - A "hook" says where in the kernel's path the chain runs. We use `forward`,
#     which sees packets routed *through* this box (device -> internet). That's
#     exactly our authority and nothing else.
#
# GOTCHA: because we only hook `forward`, traffic addressed to the box itself
# goes through `input` and is never blocked. That's deliberate — it's what keeps
# the status page reachable while everything else is cut off. It also means two
# clients on the same subnet can still talk to each other (that traffic is
# bridged, not forwarded), which we accept.
#
# BYPASS: the same is true of the box's own resolver. During block_all,
# dnsmasq still answers a blocked client and forwards its queries, so a
# prepared user can tunnel over DNS (iodine, with a server of their own).
# Dropping DNS from blocked clients would also stop them finding the status
# page by name, where they ask for an unlock. Accepted; docs/02.

from __future__ import annotations

import re
from collections.abc import Iterable

from . import files
from .errors import EnforcementError
from .policy import Policy, Selector, is_safe_key

#: nft table name. Ours alone — we create and delete it wholesale and never
#: touch rules the router's own firmware installed.
TABLE = "tidegate"
FAMILY = "inet"  # inet covers IPv4 and IPv6 in one table.
#: The way back from any state this package leaves the firewall in.
RECOVERY_COMMAND = f"nft delete table {FAMILY} {TABLE}"

#: (selector kind, address family) -> the nft source-match expression.
#: The family matters: `ip saddr` only matches IPv4, and handing it an IPv6
#: address is a syntax error, not a silent no-match. An `inet` table carries
#: both families, so both expressions have to exist.
_SOURCE_EXPRESSIONS = {
    ("mac", None): "ether saddr",
    ("ip", 4): "ip saddr",
    ("ip", 6): "ip6 saddr",
}

#: Same split for destinations.
_DESTINATION_EXPRESSIONS = {4: "ip daddr", 6: "ip6 daddr"}


#: Marks the unknown-device drop, so doctor can tell from the live table that
#: `run --block-unknown-devices` put it there.
UNKNOWN_DEVICES_COMMENT = "tidegate: devices the policy does not list"

#: A Linux interface name: at most 15 characters (IFNAMSIZ is 16 with the
#: terminating NUL). Narrower than the kernel allows, because the name is
#: written into nft text inside quotes.
_INTERFACE_NAME = re.compile(r"\A[A-Za-z0-9_.-]{1,15}\Z")


def is_safe_interface(name: str) -> bool:
    return bool(_INTERFACE_NAME.match(name))


def _rules_from_groups(groups: dict[str, list[str]], verdict: str) -> list[str]:
    """One rule per match expression, with its values as an nft set.

    A set beats a rule per client: fewer rules, and the generated output stays
    readable. Expressions with no values are skipped, because an empty nft set
    `{ }` is a syntax error.
    """
    return [
        f"{expression} {{ {', '.join(values)} }} {verdict}"
        for expression, values in groups.items()
        if values
    ]


def _group_by_expression(
    pairs: list[tuple[str, str]],
) -> dict[str, list[str]]:
    """Collect values under their match expression, deduplicated.

    Insertion order is preserved so the generated text is stable for the same
    input — the enforcer compares it with the last text it applied to decide
    whether a change is worth an audit line, so unstable ordering would
    record a change on every tick.
    """
    groups: dict[str, list[str]] = {}
    for expression, value in pairs:
        values = groups.setdefault(expression, [])
        if value not in values:
            values.append(value)
    return groups


def _source_rules(selectors: list[Selector], verdict: str) -> list[str]:
    pairs = [
        (_SOURCE_EXPRESSIONS[(selector.kind, selector.family)], selector.value)
        for selector in selectors
    ]
    return _rules_from_groups(_group_by_expression(pairs), verdict)


# BYPASS: a client known only by an IPv4 address gets an `ip saddr` rule and
# nothing for IPv6, so whatever it sends over IPv6 is not dropped. Devices use
# IPv6 automatically when it is offered. A `mac` closes it (it is matched
# below IP); Client.unmatched_family() is what `validate` and `doctor` warn on.
def _drop_rules(selectors: list[Selector]) -> list[str]:
    return _source_rules(selectors, "drop")


# The opt-in default-drop (`run --block-unknown-devices`). A "conntrack"
# entry is the kernel's record of one connection; its "original" direction
# is the side that opened it. The drop is narrow on purpose, because a
# mistake here takes the whole household offline:
#   - iifname LAN: only packets that came in from the LAN. The upstream
#     router's packets, and replies from the internet, arrive on WAN.
#   - oifname != LAN: only traffic leaving the LAN. Printer and file
#     sharing between LAN devices is not ours to stop.
#   - ct direction original: only connections a LAN device opened. Replies
#     always pass, so naming the WAN by mistake cannot stop the internet
#     answering anyone; it would block new inbound connections, no more.
#   - traffic to the box itself (DHCP, DNS, this page) is `input`, never
#     seen here.
# Listed clients that are not blocked (an unlock freed them) are accepted
# just before it; blocked ones were already dropped above.
#
# BYPASS: replies are never dropped, so a device the policy does not list
# that has an inbound port forward (or opens one by UPnP) can be reached
# through an outside relay. Needs preparation and a server elsewhere.
# BYPASS: only the one interface is covered. A guest network or VPN on
# another interface is not.
# GOTCHA: a listed client freed by an unlock but known only by IPv4 has its
# IPv6 traffic dropped here as unknown. Over-blocking, so accepted.
def _unknown_device_rules(policy: Policy, blocked: frozenset[str], lan: str) -> list[str]:
    if not is_safe_interface(lan):
        raise EnforcementError(f"refusing to write an unsafe interface name into nft: {lan!r}")
    freed = _selectors_for(policy, frozenset(policy.clients) - blocked)
    drop = (f'iifname "{lan}" oifname != "{lan}" ct direction original drop '
            f'comment "{UNKNOWN_DEVICES_COMMENT}"')
    return [*_source_rules(freed, "accept"), drop]


def unknown_devices_interface(live: str) -> str | None:
    """The LAN interface of the unknown-device drop in a live ruleset, if
    it is there. How doctor learns what `run` was started with."""
    pattern = rf'iifname "([^"]+)"[^\n]*comment "{re.escape(UNKNOWN_DEVICES_COMMENT)}"'
    found = re.search(pattern, live)
    if found is None or not is_safe_interface(found.group(1)):
        return None
    return found.group(1)


def _accept_rules(destinations: tuple) -> list[str]:
    pairs = [
        (_DESTINATION_EXPRESSIONS[network.family], network.value)
        for network in destinations
    ]
    return _rules_from_groups(_group_by_expression(pairs), "accept")


def _selectors_for(policy: Policy, client_keys: frozenset[str]) -> list[Selector]:
    selectors: list[Selector] = []
    for key in sorted(client_keys):
        client = policy.clients.get(key)
        if client is None:
            # Shouldn't happen: policy parsing validates window client keys.
            # If it does, blocking nothing would be the silent failure we've
            # promised never to ship.
            raise EnforcementError(f"policy has no client named {key!r}")
        selectors.extend(client.selectors)
    unknown = {(s.kind, s.family) for s in selectors} - set(_SOURCE_EXPRESSIONS)
    if unknown:
        listed = ", ".join(f"{kind}/{family}" for kind, family in sorted(unknown, key=str))
        raise EnforcementError(f"no nft expression for selector(s): {listed}")
    return selectors


def _document(chain_policy: str, body: list[str]) -> str:
    """Our whole table, with `chain_policy` as the verdict for any packet the
    body's rules don't decide.

    Always a full replacement rather than an incremental edit: the file is the
    desired state, so we can't drift from what we think is loaded.
    """
    lines = [
        "#!/usr/sbin/nft -f",
        files.GENERATED_HEADER,
        "",
        # `add table` is idempotent, so this creates the table if it's absent
        # and does nothing if it isn't. That makes the following `delete`
        # safe on a fresh boot, where there is nothing to delete yet. nft
        # reads the file as one transaction, so there's no window where the
        # box sits unprotected mid-apply.
        f"add table {FAMILY} {TABLE}",
        f"delete table {FAMILY} {TABLE}",
        "",
        f"table {FAMILY} {TABLE} {{",
        "    chain forward {",
        f"        type filter hook forward priority filter; policy {chain_policy};",
        *body,
        "    }",
        "}",
        "",
    ]
    return "\n".join(lines)


def _section(comment: str, rules: Iterable[str] = ()) -> list[str]:
    """A blank line, a comment, then its rules, indented to sit in the chain."""
    return ["", f"        # {comment}", *(f"        {rule}" for rule in rules)]


#: The fallback when even the panic ruleset can't be built: every routed
#: packet dropped, named clients or not. Built from no input, so nothing in a
#: policy can break it. Traffic to the box (`input`) is untouched.
DROP_EVERYTHING = _document("drop", _section("Fallback: the policy could not be turned into rules."))


def build(
    policy: Policy,
    blocked_client_keys: frozenset[str],
    *,
    unknown_devices_on: str | None = None,
) -> str:
    """The complete ruleset to hand to `nft -f -`.

    `unknown_devices_on`: the LAN interface, when devices the policy does not
    list are to be dropped too. The caller decides when (schedule.py).
    """
    # policy accept: anything we don't explicitly drop keeps working.
    #
    # BYPASS: so a device the policy doesn't name is never blocked, and that
    # includes a named phone that picked a new random MAC, unless
    # `unknown_devices_on` is given. doctor warns ("devices not in the policy
    # are not blocked").
    # TODO(phase-1): that option has never run on a real router. Prove it
    # there, then consider making it the default.
    lines: list[str] = []

    if policy.exempt_destinations:
        # BYPASS: reachable on every port, so any device there that reaches
        # the internet can relay it back. validate warns about every range.
        lines += _section("Reachable even while blocked (printer, NAS).",
                          _accept_rules(policy.exempt_destinations))

    if blocked_client_keys:
        selectors = _selectors_for(policy, blocked_client_keys)
        # The parser already refuses unsafe keys; this is the backstop, so a
        # gap there can never become an nft rule. Refusing here fails closed.
        unsafe = [key for key in blocked_client_keys if not is_safe_key(key)]
        if unsafe:
            raise EnforcementError(f"refusing to write unsafe client keys into nft: {unsafe!r}")
        lines += _section(f"Blocked: {', '.join(sorted(blocked_client_keys))}",
                          _drop_rules(selectors))
    else:
        lines += _section("No client is blocked right now.")

    if unknown_devices_on is not None:
        lines += _section("Devices the policy does not list (--block-unknown-devices).",
                          _unknown_device_rules(policy, blocked_client_keys, unknown_devices_on))

    return _document("accept", lines)


def build_panic(policy: Policy, *, unknown_devices_on: str | None = None) -> str:
    """Block every client this policy knows about, and with
    `unknown_devices_on`, every device it doesn't.

    The fallback when a normal apply fails: we'd rather over-block loudly than
    under-block quietly (CLAUDE.md section 4). enforcer.py decides when to use
    it; recovery is `nft delete table inet tidegate`.
    """
    return build(policy, frozenset(policy.client_keys()),
                 unknown_devices_on=unknown_devices_on)
