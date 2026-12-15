# Ruleset generation tests.
#
# These assert on generated text, which is normally brittle — but the text IS
# the interface to nft, so a change in it is a real change in behaviour and
# deserves to break a test. We check structure and the safety properties, not
# whitespace.

import unittest

from tidegate import ruleset
from tidegate.errors import EnforcementError
from dataclasses import replace

from tidegate.policy import Selector, parse

POLICY = parse(
    {
        "version": 1,
        "timezone": "UTC",
        "clients": {
            "phone": {"label": "iPhone", "mac": "aa:bb:cc:dd:ee:ff", "ip": "10.0.0.5"},
            "laptop": {"label": "MacBook", "mac": "11:22:33:44:55:66"},
        },
        "windows": [],
        "exempt_destinations": ["192.168.8.0/24"],
    }
)


class UnknownSelectorKinds(unittest.TestCase):
    def test_a_kind_with_no_nft_match_is_refused_not_skipped(self):
        # Unreachable from a parsed policy today, but policy.py promises that
        # rule generation refuses a kind it cannot match. This path used to
        # raise ValueError while formatting its own message.
        phone = POLICY.clients["phone"]
        odd = replace(phone, selectors=tuple(phone.selectors) + (Selector("bluetooth", "x"),))
        policy = replace(POLICY, clients={**POLICY.clients, "phone": odd})
        with self.assertRaisesRegex(EnforcementError, "no nft expression.*bluetooth/None"):
            ruleset.build(policy, frozenset({"phone"}))


class Structure(unittest.TestCase):
    def test_declares_then_deletes_so_first_run_succeeds(self):
        # Without the bare `table` line, `delete table` fails when the table
        # isn't loaded yet — i.e. on every fresh boot.
        text = ruleset.build(POLICY, frozenset())
        declare = text.index("table inet tidegate\n")
        delete = text.index("delete table inet tidegate")
        self.assertLess(declare, delete)

    def test_hooks_forward_not_input(self):
        # Hooking input would cut the status page off along with everything
        # else, and the page is how you see what's happening.
        text = ruleset.build(POLICY, frozenset())
        self.assertIn("type filter hook forward priority filter;", text)
        self.assertNotIn("hook input", text)

    def test_default_policy_is_accept(self):
        # Default-drop would also cut every device we've never been told about.
        self.assertIn("policy accept;", ruleset.build(POLICY, frozenset()))


class BlockedClients(unittest.TestCase):
    def test_no_clients_blocked_emits_no_drop(self):
        text = ruleset.build(POLICY, frozenset())
        self.assertNotIn("drop", text)
        self.assertIn("No client is blocked", text)

    def test_blocking_uses_every_selector_a_client_has(self):
        # The phone has both a MAC and a static IP; both must be matched, or
        # iOS MAC randomisation walks straight through the block.
        text = ruleset.build(POLICY, frozenset({"phone"}))
        self.assertIn("ether saddr { aa:bb:cc:dd:ee:ff } drop", text)
        self.assertIn("ip saddr { 10.0.0.5 } drop", text)

    def test_selectors_of_one_kind_are_grouped_into_a_set(self):
        text = ruleset.build(POLICY, frozenset({"phone", "laptop"}))
        self.assertIn("ether saddr { 11:22:33:44:55:66, aa:bb:cc:dd:ee:ff } drop", text)

    def test_never_emits_an_empty_nft_set(self):
        # `{ }` is a syntax error, so a client with only a MAC must not produce
        # an `ip saddr { }` rule.
        text = ruleset.build(POLICY, frozenset({"laptop"}))
        self.assertNotIn("{ }", text)
        self.assertNotIn("ip saddr", text)

    def test_exempt_destinations_accepted_before_any_drop(self):
        text = ruleset.build(POLICY, frozenset({"phone"}))
        self.assertLess(text.index("192.168.8.0/24"), text.index("drop"))

    def test_output_is_stable_for_the_same_input(self):
        # The enforcer skips applying when text is unchanged, so unstable
        # ordering would mean reloading rules on every tick.
        first = ruleset.build(POLICY, frozenset({"phone", "laptop"}))
        second = ruleset.build(POLICY, frozenset({"laptop", "phone"}))
        self.assertEqual(first, second)


class AddressFamilies(unittest.TestCase):
    """`ip saddr` matches IPv4 only. Handing it an IPv6 address is a syntax
    error, not a quiet non-match, so the families must not be mixed."""

    POLICY = parse(
        {
            "version": 1,
            "timezone": "UTC",
            "clients": {
                "v4": {"ip": "10.0.0.5"},
                "v6": {"ip": "fd00::5"},
                "both": {"mac": "aa:bb:cc:dd:ee:ff", "ip": "10.0.0.6"},
            },
            "windows": [],
            "exempt_destinations": ["192.168.8.0/24", "fd00:abcd::/64"],
        }
    )

    def test_ipv4_source_uses_ip_saddr(self):
        text = ruleset.build(self.POLICY, frozenset({"v4"}))
        self.assertIn("ip saddr { 10.0.0.5 } drop", text)
        self.assertNotIn("ip6 saddr", text)

    def test_ipv6_source_uses_ip6_saddr(self):
        text = ruleset.build(self.POLICY, frozenset({"v6"}))
        self.assertIn("ip6 saddr { fd00::5 } drop", text)
        # The v6 address must never appear under the v4 expression.
        self.assertNotIn("ip saddr { fd00::5 }", text)

    def test_both_families_get_their_own_rule(self):
        text = ruleset.build(self.POLICY, frozenset({"v4", "v6"}))
        self.assertIn("ip saddr { 10.0.0.5 } drop", text)
        self.assertIn("ip6 saddr { fd00::5 } drop", text)

    def test_destinations_are_split_by_family(self):
        text = ruleset.build(self.POLICY, frozenset())
        self.assertIn("ip daddr { 192.168.8.0/24 } accept", text)
        self.assertIn("ip6 daddr { fd00:abcd::/64 } accept", text)

    def test_mac_and_ip_on_one_client_both_appear(self):
        text = ruleset.build(self.POLICY, frozenset({"both"}))
        self.assertIn("ether saddr { aa:bb:cc:dd:ee:ff } drop", text)
        self.assertIn("ip saddr { 10.0.0.6 } drop", text)


class TableReplacement(unittest.TestCase):
    def test_uses_add_table_which_is_idempotent(self):
        # `add table` succeeds whether or not the table exists, which is what
        # makes the following `delete` safe on a fresh boot. This ruleset is
        # the one thing nft must never reject.
        text = ruleset.build(POLICY, frozenset())
        self.assertIn("add table inet tidegate", text)
        self.assertLess(
            text.index("add table inet tidegate"),
            text.index("delete table inet tidegate"),
        )


class UnknownDevices(unittest.TestCase):
    """`run --block-unknown-devices`: during a window for every client, drop
    what LAN devices the policy does not list send out. The danger is
    cutting off the whole household, so most of these pin what must still
    pass."""

    LAN = "br-lan"
    DROP = 'iifname "br-lan" oifname != "br-lan" ct direction original drop'

    def build(self, blocked, lan=LAN):
        return ruleset.build(POLICY, frozenset(blocked), unknown_devices_on=lan)

    def drop_line(self, text):
        return next(line for line in text.splitlines() if "iifname" in line)

    def test_off_by_default(self):
        text = ruleset.build(POLICY, frozenset({"phone", "laptop"}))
        self.assertNotIn("iifname", text)

    def test_drops_lan_sources_the_policy_does_not_list(self):
        self.assertIn(self.DROP, self.build({"phone", "laptop"}))

    def test_chain_policy_stays_accept(self):
        # Only the LAN interface's own traffic is caught. A chain-wide drop
        # would also stop replies from the internet to every device.
        self.assertIn("policy accept;", self.build({"phone", "laptop"}))

    def test_only_traffic_arriving_on_the_lan_leaving_elsewhere(self):
        # iifname: the upstream router's packets arrive on WAN, so they pass.
        # oifname !=: LAN-to-LAN traffic (a printer) is not ours to stop.
        line = self.drop_line(self.build({"phone", "laptop"}))
        self.assertIn('iifname "br-lan"', line)
        self.assertIn('oifname != "br-lan"', line)

    def test_only_connections_started_from_the_lan(self):
        # Replies are never dropped, so naming the WAN by mistake can't stop
        # the internet answering anyone; it would only stop new inbound ones.
        self.assertIn("ct direction original", self.drop_line(self.build({"phone", "laptop"})))

    def test_comes_after_exemptions_and_the_named_drops(self):
        text = self.build({"phone", "laptop"})
        self.assertLess(text.index("192.168.8.0/24"), text.index(self.DROP))
        self.assertLess(text.index("aa:bb:cc:dd:ee:ff } drop"), text.index(self.DROP))

    def test_a_listed_client_not_blocked_is_accepted_before_it(self):
        # The phone has an unlock; only the laptop is blocked. The phone must
        # not fall through to the unknown-device drop.
        text = self.build({"laptop"})
        self.assertIn("ether saddr { aa:bb:cc:dd:ee:ff } accept", text)
        self.assertIn("ip saddr { 10.0.0.5 } accept", text)
        self.assertLess(text.index("aa:bb:cc:dd:ee:ff } accept"), text.index(self.DROP))

    def test_a_blocked_client_is_never_accepted(self):
        text = self.build({"phone", "laptop"})
        accepted = [line for line in text.splitlines() if "saddr" in line and "accept" in line]
        self.assertEqual(accepted, [])

    def test_an_unsafe_interface_name_is_refused(self):
        with self.assertRaises(EnforcementError):
            self.build({"phone"}, lan='br-lan" drop; flush ruleset; "')

    def test_the_panic_ruleset_includes_it_when_asked(self):
        self.assertIn(self.DROP, ruleset.build_panic(POLICY, unknown_devices_on=self.LAN))
        self.assertNotIn("iifname", ruleset.build_panic(POLICY))


class Panic(unittest.TestCase):
    def test_panic_blocks_every_known_client(self):
        text = ruleset.build_panic(POLICY)
        self.assertIn("aa:bb:cc:dd:ee:ff", text)
        self.assertIn("11:22:33:44:55:66", text)

    def test_unknown_client_key_raises_rather_than_blocking_nothing(self):
        # Blocking nothing would be the silent failure we've promised never to
        # ship, so this must be an error.
        with self.assertRaises(EnforcementError):
            ruleset.build(POLICY, frozenset({"ghost"}))


if __name__ == "__main__":
    unittest.main()
