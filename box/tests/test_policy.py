# Policy parsing tests. The point is that bad policies are *refused loudly*,
# not silently reinterpreted — a policy that loads must be one we enforce
# exactly as written.

import unittest

from tidegate.errors import PolicyError
from tidegate.policy import Mode, parse

VALID = {
    "version": 1,
    "timezone": "UTC",
    "clients": {"phone": {"label": "iPhone", "mac": "aa:bb:cc:dd:ee:ff"}},
    "windows": [
        {
            "name": "sleep",
            "mode": "block_all",
            "days": ["everyday"],
            "start": "22:30",
            "end": "06:30",
        }
    ],
}


def with_change(**overrides):
    return {**VALID, **overrides}


class ValidPolicy(unittest.TestCase):
    def test_parses(self):
        policy = parse(VALID)
        self.assertEqual(policy.timezone, "UTC")
        self.assertEqual(policy.client_keys(), ("phone",))
        self.assertIs(policy.windows[0].mode, Mode.BLOCK_ALL)

    def test_midnight_crossing_is_detected(self):
        self.assertTrue(parse(VALID).windows[0].crosses_midnight)

    def test_label_defaults_to_key(self):
        policy = parse(
            with_change(clients={"phone": {"mac": "aa:bb:cc:dd:ee:ff"}})
        )
        self.assertEqual(policy.clients["phone"].label, "phone")

    def test_client_can_have_both_mac_and_ip(self):
        policy = parse(
            with_change(
                clients={"phone": {"mac": "aa:bb:cc:dd:ee:ff", "ip": "10.0.0.5"}}
            )
        )
        kinds = {s.kind for s in policy.clients["phone"].selectors}
        self.assertEqual(kinds, {"mac", "ip"})

    def test_mac_is_normalised_to_lowercase(self):
        policy = parse(with_change(clients={"phone": {"mac": "AA:BB:CC:DD:EE:FF"}}))
        self.assertEqual(policy.clients["phone"].selectors[0].value, "aa:bb:cc:dd:ee:ff")

    def test_records_the_address_family(self):
        # nftables needs a different match expression per family, so the family
        # has to survive parsing rather than be guessed at rule-build time.
        policy = parse(
            with_change(
                clients={"v4": {"ip": "10.0.0.5"}, "v6": {"ip": "fd00::5"}},
                exempt_destinations=["192.168.8.0/24", "fd00:abcd::/64"],
            )
        )
        self.assertEqual(policy.clients["v4"].selectors[0].family, 4)
        self.assertEqual(policy.clients["v6"].selectors[0].family, 6)
        self.assertEqual([n.family for n in policy.exempt_destinations], [4, 6])

    def test_ipv6_is_canonicalised(self):
        # nft is fussy about abbreviated IPv6, so store the canonical form.
        policy = parse(with_change(clients={"v6": {"ip": "FD00:0:0::0005"}}))
        self.assertEqual(policy.clients["v6"].selectors[0].value, "fd00::5")

    def test_host_bits_in_a_destination_are_refused_with_both_readings(self):
        # Once read leniently as "that host's /24". The same leniency read
        # "192.168.8.1/0" as 0.0.0.0/0 and exempted the whole internet.
        with self.assertRaises(PolicyError) as raised:
            parse(with_change(exempt_destinations=["192.168.8.5/24"]))
        message = str(raised.exception)
        self.assertIn("'192.168.8.0/24'", message)
        self.assertIn("'192.168.8.5'", message)

    def test_star_clients_means_everyone(self):
        window = {**VALID["windows"][0], "clients": ["*"]}
        policy = parse(with_change(windows=[window]))
        self.assertIsNone(policy.windows[0].client_keys)


class RejectedPolicies(unittest.TestCase):
    def assert_rejected(self, document, *, mentioning):
        with self.assertRaises(PolicyError) as caught:
            parse(document)
        self.assertIn(mentioning, str(caught.exception))

    def test_unsupported_version(self):
        self.assert_rejected(with_change(version=2), mentioning="version")

    def test_missing_clients(self):
        document = {k: v for k, v in VALID.items() if k != "clients"}
        self.assert_rejected(document, mentioning="clients")

    def test_empty_clients(self):
        self.assert_rejected(with_change(clients={}), mentioning="at least one client")

    def test_client_without_a_selector(self):
        self.assert_rejected(
            with_change(clients={"phone": {"label": "iPhone"}}), mentioning="mac or ip"
        )

    def test_malformed_mac(self):
        self.assert_rejected(
            with_change(clients={"phone": {"mac": "not-a-mac"}}), mentioning="clients.phone.mac"
        )

    def test_unknown_mode(self):
        window = {**VALID["windows"][0], "mode": "sort_of_block"}
        self.assert_rejected(with_change(windows=[window]), mentioning="unknown mode")

    def test_unknown_day(self):
        window = {**VALID["windows"][0], "days": ["funday"]}
        self.assert_rejected(with_change(windows=[window]), mentioning="unknown day")

    def test_malformed_time(self):
        window = {**VALID["windows"][0], "start": "9am"}
        self.assert_rejected(with_change(windows=[window]), mentioning="HH:MM")

    def test_out_of_range_time(self):
        window = {**VALID["windows"][0], "start": "25:00"}
        self.assert_rejected(with_change(windows=[window]), mentioning="HH:MM")

    def test_equal_start_and_end_is_ambiguous(self):
        # Could mean zero minutes or all day. We refuse rather than guess.
        window = {**VALID["windows"][0], "start": "09:00", "end": "09:00"}
        self.assert_rejected(with_change(windows=[window]), mentioning="ambiguous")

    def test_unknown_client_in_window(self):
        window = {**VALID["windows"][0], "clients": ["tablet"]}
        self.assert_rejected(with_change(windows=[window]), mentioning="unknown client")

    def test_empty_client_list_in_window(self):
        window = {**VALID["windows"][0], "clients": []}
        self.assert_rejected(with_change(windows=[window]), mentioning="empty")

    def test_boolean_is_not_accepted_as_version(self):
        # bool subclasses int in Python, so `true` would pass a naive check.
        self.assert_rejected(with_change(version=True), mentioning="boolean")

    def test_window_must_be_an_object(self):
        self.assert_rejected(with_change(windows=["sleep"]), mentioning="windows[0]")

    def test_malformed_client_ip(self):
        # Unvalidated, this reaches nft as a syntax error: the apply fails,
        # fail-closed trips, and one typo takes the whole network down.
        self.assert_rejected(
            with_change(clients={"phone": {"ip": "192.168.1.300"}}),
            mentioning="not a valid IP address",
        )

    def test_client_ip_cannot_be_a_range(self):
        # A client is one device; silently blocking a whole subnet because of a
        # stray /24 would be a bad surprise.
        self.assert_rejected(
            with_change(clients={"phone": {"ip": "10.0.0.0/8"}}),
            mentioning="single address",
        )

    def test_malformed_exempt_destination(self):
        self.assert_rejected(
            with_change(exempt_destinations=["192.168.1.0/99"]),
            mentioning="exempt_destinations[0]",
        )

    def test_garbage_exempt_destination(self):
        self.assert_rejected(
            with_change(exempt_destinations=["my-printer"]),
            mentioning="not a valid IP address",
        )

    def test_error_names_the_json_path(self):
        window = {**VALID["windows"][0], "days": ["funday"]}
        with self.assertRaises(PolicyError) as caught:
            parse(with_change(windows=[window]))
        self.assertIn("windows[0].days[0]", str(caught.exception))



class ClientsMatchedInOneFamilyOnly(unittest.TestCase):
    """A client known only by an IPv4 address is blocked only on IPv4; devices
    use IPv6 by themselves whenever it is offered."""

    def client(self, **selectors):
        policy = parse({"version": 1, "clients": {"x": selectors}, "windows": []})
        return policy.clients["x"]

    def test_a_mac_covers_both_families(self):
        self.assertIsNone(self.client(mac="aa:bb:cc:dd:ee:ff").unmatched_family())
        self.assertIsNone(self.client(mac="aa:bb:cc:dd:ee:ff", ip="192.168.1.2").unmatched_family())

    def test_ipv4_only_leaves_ipv6_open(self):
        self.assertEqual(self.client(ip="192.168.1.2").unmatched_family(), 6)

    def test_ipv6_only_leaves_ipv4_open(self):
        self.assertEqual(self.client(ip="2001:db8::2").unmatched_family(), 4)


class TyposThatUsedToWeakenTheBlockSilently(unittest.TestCase):
    """Found by a newcomer review: each of these validated as OK."""

    def test_a_slash_zero_exemption_is_refused(self):
        # This one exempted everything: `ip daddr { 0.0.0.0/0 } accept`.
        with self.assertRaises(PolicyError):
            parse(with_change(exempt_destinations=["192.168.8.1/0"]))
        with self.assertRaises(PolicyError) as raised:
            parse(with_change(exempt_destinations=["0.0.0.0/0"]))
        self.assertIn("covers too much", str(raised.exception))

    def test_the_widest_allowed_ranges_still_work(self):
        policy = parse(with_change(exempt_destinations=["10.0.0.0/8", "fd00::/16"]))
        self.assertEqual(len(policy.exempt_destinations), 2)

    def test_an_unknown_key_is_refused_at_every_level(self):
        cases = {
            "top": with_change(lock_settings={"unlock_delay_minutes": 5}),
            "lock": with_change(lock={"unlock_delay_minute": 60}),
            "client": with_change(clients={"x": {"mac": "aa:bb:cc:dd:ee:ff", "macc": "x"}}),
            "window": with_change(windows=[{**VALID["windows"][0], "start_time": "09:00"}]),
        }
        for where, document in cases.items():
            with self.subTest(where=where), self.assertRaises(PolicyError) as raised:
                parse(document)
            self.assertIn("unknown key", str(raised.exception))

    def test_underscore_keys_are_comments(self):
        policy = parse(with_change(_comment="why this window exists"))
        self.assertIsNotNone(policy)

    def test_abbreviations_and_fixed_offsets_are_refused(self):
        # EST resolves, to a fixed UTC-5 with no summer time: every window an
        # hour late from March to November.
        for zone in ("EST", "PST", "GMT-8", "Etc/GMT+8", "CET"):
            with self.subTest(zone=zone), self.assertRaises(PolicyError) as raised:
                parse(with_change(timezone=zone))
            self.assertIn("Area/Location", str(raised.exception))

    def test_area_location_names_and_utc_are_accepted(self):
        for zone in ("America/New_York", "Europe/London", "UTC"):
            with self.subTest(zone=zone):
                self.assertEqual(parse(with_change(timezone=zone)).timezone, zone)


class PolicyTextNeverBecomesConfig(unittest.TestCase):
    """A client key with a newline ended an nft comment, so the rest of the
    key became a rule — a bare `accept` ahead of the drops — and every check
    still said "blocked". Found by the third adversarial review."""

    def test_an_injecting_key_is_refused(self):
        with self.assertRaises(PolicyError):
            parse(with_change(clients={"x\n        accept\n        #": {"mac": "aa:bb:cc:dd:ee:ff"}}))

    def test_a_lone_surrogate_is_refused_not_crashed_on(self):
        with self.assertRaises(PolicyError):
            parse(with_change(clients={"\ud800": {"mac": "aa:bb:cc:dd:ee:ff"}}))
        with self.assertRaises(PolicyError):
            parse(with_change(clients={"a": {"mac": "aa:bb:cc:dd:ee:ff", "label": "\ud800"}}))

    def test_the_generators_refuse_unsafe_text_even_if_the_parser_let_it_by(self):
        # The backstop: build a policy as the parser would have, then corrupt it.
        from dataclasses import replace
        from tidegate import dns, ruleset
        from tidegate.errors import EnforcementError
        policy = parse(with_change(blocked_domains=["x.com"]))
        client = next(iter(policy.clients.values()))
        bad_key = "x\n accept"
        sneaky = replace(policy, clients={bad_key: replace(client, key=bad_key)})
        with self.assertRaises(EnforcementError):
            ruleset.build(sneaky, frozenset({bad_key}))
        with self.assertRaises(EnforcementError):
            dns.render(replace(policy, blocked_domains=("x.com\ndhcp-script=/x",)), active=True)


if __name__ == "__main__":
    unittest.main()
