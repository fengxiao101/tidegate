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

from .errors import EnforcementError
from .policy import Policy, Selector, is_safe_key

#: nft table name. Ours alone — we create and delete it wholesale and never
#: touch rules the router's own firmware installed.
TABLE = "tidegate"
FAMILY = "inet"  # inet covers IPv4 and IPv6 in one table.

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


# BYPASS: a client known only by an IPv4 address gets an `ip saddr` rule and
# nothing for IPv6, so whatever it sends over IPv6 is not dropped. Devices use
# IPv6 automatically when it is offered. A `mac` closes it (it is matched
# below IP); Client.unmatched_family() is what `validate` and `doctor` warn on.
def _drop_rules(selectors: list[Selector]) -> list[str]:
    pairs: list[tuple[str, str]] = []
    for selector in selectors:
        expression = _SOURCE_EXPRESSIONS[(selector.kind, selector.family)]
        pairs.append((expression, selector.value))
    return _rules_from_groups(_group_by_expression(pairs), "drop")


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


def build(policy: Policy, blocked_client_keys: frozenset[str]) -> str:
    """The complete ruleset to hand to `nft -f -`.

    Always a full replacement rather than an incremental edit: the file is the
    desired state, so we can't drift from what we think is loaded.
    """
    lines = [
        "#!/usr/sbin/nft -f",
        "# Generated by tidegate. Do not edit — rewritten on every apply.",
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
        # policy accept: anything we don't explicitly drop keeps working. A
        # default-drop chain would also cut every device we've never heard of,
        # which is a different product.
        "        type filter hook forward priority filter; policy accept;",
    ]

    if policy.exempt_destinations:
        # BYPASS: reachable on every port, so any device there that reaches
        # the internet can relay it back. validate warns about every range.
        lines += ["", "        # Reachable even while blocked (printer, NAS)."]
        lines += [f"        {rule}" for rule in _accept_rules(policy.exempt_destinations)]

    if blocked_client_keys:
        selectors = _selectors_for(policy, blocked_client_keys)
        # The parser already refuses unsafe keys; this is the backstop, so a
        # gap there can never become an nft rule. Refusing here fails closed.
        unsafe = [key for key in blocked_client_keys if not is_safe_key(key)]
        if unsafe:
            raise EnforcementError(f"refusing to write unsafe client keys into nft: {unsafe!r}")
        lines += ["", f"        # Blocked: {', '.join(sorted(blocked_client_keys))}"]
        lines += [f"        {rule}" for rule in _drop_rules(selectors)]
    else:
        lines += ["", "        # No client is blocked right now."]

    lines += ["    }", "}", ""]
    return "\n".join(lines)


def build_panic(policy: Policy) -> str:
    """Block every client this policy knows about.

    The fallback when a normal apply fails: we'd rather over-block loudly than
    under-block quietly (CLAUDE.md section 4). enforcer.py decides when to use
    it; recovery is `nft delete table inet tidegate`.
    """
    return build(policy, frozenset(policy.client_keys()))
