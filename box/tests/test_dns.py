# DNS blocklist rendering tests. Pure text, so no filesystem needed.

import tempfile
import unittest
from pathlib import Path

from tidegate import dns
from tidegate.errors import EnforcementError
from tidegate.policy import parse

POLICY = parse(
    {
        "version": 1,
        "timezone": "UTC",
        "clients": {"phone": {"mac": "aa:bb:cc:dd:ee:ff"}},
        "windows": [],
        "blocked_domains": ["reddit.com", "news.ycombinator.com"],
    }
)


class Render(unittest.TestCase):
    def test_active_lists_every_domain(self):
        text = dns.render(POLICY, active=True)
        self.assertIn("address=/reddit.com/", text)
        self.assertIn("address=/news.ycombinator.com/", text)

    def test_inactive_emits_an_empty_list_not_an_absent_file(self):
        # dnsmasq's config set must keep its shape, so a reload can't fail
        # because a file disappeared.
        text = dns.render(POLICY, active=False)
        self.assertNotIn("address=/", text)
        self.assertIn("No domains blocked", text)

    def test_header_warns_that_this_is_not_enforcement(self):
        # The BYPASS note has to survive into the generated file: anyone
        # reading it on the box should know DoH walks through this.
        self.assertIn("bypassed", dns.render(POLICY, active=True).lower())

    def test_no_domains_configured_is_handled(self):
        empty = parse(
            {
                "version": 1,
                "clients": {"phone": {"mac": "aa:bb:cc:dd:ee:ff"}},
                "windows": [],
            }
        )
        self.assertNotIn("address=/", dns.render(empty, active=True))


class Writer(unittest.TestCase):
    """The reload is the point: a blocklist dnsmasq hasn't re-read is inert,
    so writing the file without reloading would be a silent no-op."""

    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.path = Path(self._dir.name) / "blocklist.conf"
        # `true` stands in for a working reload; `false` for a broken one.
        # Both exist everywhere and need no dnsmasq installed.
        self.reloads = []

    def tearDown(self):
        self._dir.cleanup()

    def writer(self, command="true"):
        commands = ([command],)
        return dns.BlocklistWriter(self.path, reload_commands=commands)

    def test_writes_and_reports_the_change(self):
        self.assertTrue(self.writer().write(POLICY, active=True))
        self.assertIn("address=/reddit.com/", self.path.read_text())

    def test_second_write_of_identical_content_reports_no_change(self):
        # Avoids reloading dnsmasq on every scheduler tick.
        writer = self.writer()
        self.assertTrue(writer.write(POLICY, active=True))
        self.assertFalse(writer.write(POLICY, active=True))
        self.assertTrue(writer.write(POLICY, active=False))

    def test_a_failed_reload_is_an_error_not_a_quiet_success(self):
        with self.assertRaises(EnforcementError) as caught:
            self.writer("false").write(POLICY, active=True)
        self.assertIn("could not reload dnsmasq", str(caught.exception))

    def test_the_file_is_still_written_when_the_reload_fails(self):
        # So a later successful reload picks it up, rather than losing the list.
        with self.assertRaises(EnforcementError):
            self.writer("false").write(POLICY, active=True)
        self.assertIn("address=/reddit.com/", self.path.read_text())

    def test_missing_reload_binaries_are_reported_individually(self):
        writer = dns.BlocklistWriter(
            self.path, reload_commands=(["definitely-not-installed"], ["false"])
        )
        with self.assertRaises(EnforcementError) as caught:
            writer.write(POLICY, active=True)
        message = str(caught.exception)
        self.assertIn("not installed", message)
        self.assertIn("false", message)

    def test_dry_run_neither_writes_nor_reloads(self):
        writer = dns.BlocklistWriter(
            self.path, dry_run=True, reload_commands=(["false"],)
        )
        self.assertTrue(writer.write(POLICY, active=True))
        self.assertFalse(self.path.exists())

    def test_a_failed_reload_is_retried_on_the_next_write(self):
        # The file already matches after a failed reload, so comparing with
        # it alone said "nothing to do" forever and soft mode stayed off.
        writer = self.writer("false")
        with self.assertRaises(EnforcementError):
            writer.write(POLICY, active=True)
        with self.assertRaises(EnforcementError):
            writer.write(POLICY, active=True)
        writer.reload_commands = (["true"],)
        self.assertTrue(writer.write(POLICY, active=True))
        self.assertFalse(writer.write(POLICY, active=True))

    def test_a_corrupt_file_is_rewritten_rather_than_raising(self):
        self.path.write_bytes(b"\xff\xfe not utf-8")
        self.assertTrue(self.writer().write(POLICY, active=True))
        self.assertIn("address=/reddit.com/", self.path.read_text())

    def test_no_change_means_no_reload_attempt(self):
        # A broken reload must not raise on a write that didn't need to happen.
        self.writer().write(POLICY, active=True)
        broken = self.writer("false")
        self.assertFalse(broken.write(POLICY, active=True))



class TheReloadMechanismMustActuallyRereadConfig(unittest.TestCase):
    """The blocklist is a dnsmasq *config* file, and that narrows the options.

    dnsmasq's man page: "SIGHUP does NOT re-read the configuration file."
    Measured against dnsmasq 2.93 with a real blocklist on disk: two SIGHUPs
    changed nothing, a restart took effect at once. The ladder used to end in
    `killall -HUP dnsmasq`, report success, and leave soft mode doing nothing
    -- the silent failure the module's own header warns about.
    """

    def test_no_rung_relies_on_a_signal(self):
        for command in dns.RELOAD_COMMANDS:
            self.assertNotIn(
                "-HUP", command,
                f"{command} cannot apply a config change; see this class's docstring",
            )
            self.assertNotIn("killall", command[0])

    def test_no_rung_asks_for_a_reload(self):
        # `systemctl reload dnsmasq` is a SIGHUP on at least some
        # distributions, so "reload" is not a safe word here even when the
        # init system offers it.
        for command in dns.RELOAD_COMMANDS:
            self.assertNotIn("reload", command)

    def test_every_rung_restarts(self):
        # The positive form of the two above: if a rung is neither a reload
        # nor a signal, say what it must be, so an empty ladder cannot pass.
        self.assertTrue(dns.RELOAD_COMMANDS, "the ladder must not be empty")
        for command in dns.RELOAD_COMMANDS:
            self.assertIn("restart", command)


class WhatTheBlocklistActuallyTellsDnsmasq(unittest.TestCase):
    def test_a_blocked_domain_is_the_nxdomain_form(self):
        # `address=/d/` returns NXDOMAIN for the domain and its subdomains.
        # The 0.0.0.0 form is `address=/d/#`, which we deliberately do not
        # use: a resolution failure reads as "blocked", while a connection to
        # 0.0.0.0 reads as "broken".
        text = dns.render(POLICY, active=True)
        self.assertIn("address=/reddit.com/\n", text)
        self.assertNotIn("address=/reddit.com/#", text)
        self.assertNotIn("0.0.0.0", text)


if __name__ == "__main__":
    unittest.main()
