"""Check generated rulesets against a real `nft`.

Every match expression in ruleset.py -- "ether saddr", "ip6 daddr" and the
rest -- is a hand-written string that nftables has to accept. Nothing else in
this suite can tell us whether it does: the other tests compare our output
against our own expectations, which is the same author checking their own
spelling.

`nft -c` parses and validates without committing, so this loads nothing. On
macOS there is no `nft` at all, so it runs in a container; the test SKIPS
rather than fails when no checker is available, because a missing container
runtime is not a defect in the ruleset. Skipping silently would be, though,
so the skip message says exactly how to get one.

    box/ops/nft-check.sh      # the same check, by hand
"""

from __future__ import annotations

import os
import shutil
import subprocess
import unittest
from pathlib import Path

from tidegate import ruleset
from tidegate.errors import PolicyError
from tidegate.policy import Policy, load, parse

IMAGE = "tidegate-nft:local"
OPS = Path(__file__).resolve().parents[1] / "ops"


def _checker():
    """A callable that returns (ok, message) for a ruleset, or None."""
    # A real nft on this machine, but only as root. GOTCHA: even `nft -c`
    # asks the kernel for its current tables (its "cache") before checking a
    # ruleset that deletes one, and that needs CAP_NET_ADMIN: as an ordinary
    # user it fails with "Operation not permitted" before reading a line.
    # GitHub's runners have nft and no root, and found this.
    if shutil.which("nft") is not None and os.geteuid() == 0:
        def check(text: str):
            done = subprocess.run(
                ["nft", "-c", "-f", "-"], input=text,
                capture_output=True, text=True,
            )
            return done.returncode == 0, done.stderr.strip()
        return check

    if shutil.which("docker") is None:
        return None
    present = subprocess.run(
        ["docker", "image", "inspect", IMAGE], capture_output=True
    )
    if present.returncode != 0:
        return None

    def check(text: str):
        done = subprocess.run(
            ["docker", "run", "--rm", "-i", "--cap-add=NET_ADMIN", IMAGE,
             "nft", "-c", "-f", "-"],
            input=text, capture_output=True, text=True,
        )
        return done.returncode == 0, done.stderr.strip()
    return check


CHECK = _checker()
WHY_SKIPPED = (
    f"no real nft available. Install a container runtime and build the image:\n"
    f"    brew install colima docker && colima start --vm-type=vz\n"
    f"    docker build -f {OPS}/nft-check.Dockerfile -t {IMAGE} {OPS.parent}"
)


def _policy(clients: dict, exempt: list[str] | None = None) -> Policy:
    return parse({
        "version": 1,
        "timezone": "UTC",
        "clients": clients,
        "windows": [{
            "name": "all day", "mode": "block_all", "days": ["everyday"],
            "start": "00:00", "end": "24:00",
        }],
        "exempt_destinations": exempt or [],
    })


@unittest.skipIf(CHECK is None, WHY_SKIPPED)
class RealNftAcceptsOurRulesets(unittest.TestCase):
    def assertValid(self, text: str, what: str):
        ok, message = CHECK(text)
        self.assertTrue(ok, f"nft rejected the {what} ruleset:\n{message}\n\n{text}")

    # Each selector kind separately, because each is a different hand-written
    # expression and a typo in one would be hidden by the others passing.
    def test_a_mac_selector(self):
        policy = _policy({"phone": {"label": "P", "mac": "aa:bb:cc:dd:ee:ff"}})
        self.assertValid(ruleset.build(policy, frozenset({"phone"})), "mac")

    def test_an_ipv4_selector(self):
        policy = _policy({"laptop": {"label": "L", "ip": "192.168.1.20"}})
        self.assertValid(ruleset.build(policy, frozenset({"laptop"})), "ipv4")

    def test_an_ipv6_selector(self):
        policy = _policy({"laptop": {"label": "L", "ip": "2001:db8::5"}})
        self.assertValid(ruleset.build(policy, frozenset({"laptop"})), "ipv6")

    def test_a_range_is_refused_as_a_client_rather_than_generated(self):
        # Not an nft question — the policy refuses it before the generator sees
        # it, because a client is one device and silently blocking a whole
        # subnet is a bad surprise. Ranges go in exempt_destinations, which the
        # test below checks against real nft.
        with self.assertRaises(PolicyError):
            _policy({"guests": {"label": "G", "ip": "192.168.5.0/24"}})

    def test_every_selector_kind_at_once(self):
        # The grouping path: three expressions, each with its own nft set.
        policy = _policy({
            "phone": {"label": "P", "mac": "aa:bb:cc:dd:ee:ff"},
            "laptop": {"label": "L", "mac": "11:22:33:44:55:66", "ip": "192.168.1.20"},
            "tablet": {"label": "T", "ip": "2001:db8::5"},
        })
        text = ruleset.build(policy, frozenset({"phone", "laptop", "tablet"}))
        self.assertValid(text, "mixed")
        # Guard the premise: if the generator stopped emitting one of these,
        # this test would pass while checking nothing.
        for expression in ("ether saddr", "ip saddr", "ip6 saddr"):
            self.assertIn(expression, text)

    def test_exempt_destinations_of_both_families(self):
        policy = _policy(
            {"phone": {"label": "P", "mac": "aa:bb:cc:dd:ee:ff"}},
            exempt=["192.168.1.0/24", "10.0.0.5", "2001:db8:1::/48"],
        )
        text = ruleset.build(policy, frozenset({"phone"}))
        self.assertValid(text, "exempt destinations")
        for expression in ("ip daddr", "ip6 daddr"):
            self.assertIn(expression, text)

    def test_nothing_blocked(self):
        # The empty case is where an empty nft set `{ }` would be a syntax
        # error, so it is worth checking rather than assuming.
        policy = _policy({"phone": {"label": "P", "mac": "aa:bb:cc:dd:ee:ff"}})
        self.assertValid(ruleset.build(policy, frozenset()), "nothing-blocked")

    def test_the_panic_ruleset(self):
        # The one that loads when we have no idea what the policy says. It
        # being invalid would mean fail-closed fails.
        policy = _policy({"phone": {"label": "P", "mac": "aa:bb:cc:dd:ee:ff"}})
        self.assertValid(ruleset.build_panic(policy), "panic")

    def test_the_unknown_device_drop(self):
        # --block-unknown-devices: iifname/oifname, ct direction and a rule
        # comment are expressions nothing else here uses. One client freed by
        # an unlock, so the accept rules ahead of the drop are checked too.
        policy = _policy(
            {"phone": {"label": "P", "mac": "aa:bb:cc:dd:ee:ff", "ip": "192.168.1.20"},
             "laptop": {"label": "L", "mac": "11:22:33:44:55:66", "ip": "2001:db8::5"}},
            exempt=["192.168.1.0/24"],
        )
        text = ruleset.build(policy, frozenset({"laptop"}), unknown_devices_on="br-lan")
        self.assertValid(text, "unknown-devices")
        for expression in ("ether saddr", "ip saddr", "ct direction original", "comment"):
            self.assertIn(expression, text)
        self.assertValid(ruleset.build_panic(policy, unknown_devices_on="br-lan"),
                         "unknown-devices panic")

    def test_the_last_resort_ruleset(self):
        # Loaded when even the panic ruleset could not be built.
        self.assertValid(ruleset.DROP_EVERYTHING, "drop-everything")

    def test_the_shipped_example_policy(self):
        example = Path(__file__).resolve().parents[2] / "shared/example-policy.json"
        policy = load(example)
        everyone = frozenset(policy.clients)
        for name, blocked in (("example/all", everyone), ("example/none", frozenset())):
            self.assertValid(ruleset.build(policy, blocked), name)
