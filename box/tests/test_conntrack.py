# conntrack tests: which addresses get their connections ended, and that a
# missing or failing `conntrack` never becomes an error. Whether ending them
# really stops an offloaded stream is a hardware question (box/README.md).

import subprocess
import unittest
from unittest import mock

from tidegate import conntrack
from tidegate.errors import EnforcementError
from tidegate.policy import parse

POLICY = parse({
    "version": 1, "timezone": "UTC", "windows": [],
    "clients": {
        "phone": {"label": "iPhone", "mac": "aa:bb:cc:dd:ee:ff", "ip": "10.0.0.5"},
        "laptop": {"label": "MacBook", "mac": "11:22:33:44:55:66"},
    },
})

NEIGHBOURS = (
    "10.0.0.7 dev br-lan lladdr 11:22:33:44:55:66 REACHABLE\n"
    "fd00::7 dev br-lan lladdr 11:22:33:44:55:66 STALE\n"
    "10.0.0.9 dev br-lan lladdr 99:99:99:99:99:99 REACHABLE\n"
    "10.0.0.8 dev br-lan  FAILED\n"
)


def finished(args, code=0, stderr="", **kwargs):
    return subprocess.CompletedProcess(args, code, stdout="", stderr=stderr)


class WhichAddresses(unittest.TestCase):
    def addresses(self, keys, neighbours=NEIGHBOURS):
        tool = conntrack.Conntrack(run_ip=lambda args: neighbours)
        return tool.addresses_of(POLICY, frozenset(keys))

    def test_an_address_written_in_the_policy(self):
        self.assertEqual(self.addresses({"phone"}), ["10.0.0.5"])

    def test_addresses_the_box_sees_for_a_listed_mac(self):
        # Most clients are MAC-only; the neighbour table is how we learn
        # their current addresses, IPv6 included.
        self.assertEqual(self.addresses({"laptop"}), ["10.0.0.7", "fd00::7"])

    def test_never_another_devices_address(self):
        self.assertNotIn("10.0.0.9", self.addresses({"phone", "laptop"}))

    def test_no_ip_command_still_uses_the_policy(self):
        self.assertEqual(self.addresses({"phone", "laptop"}, neighbours=None), ["10.0.0.5"])


class EndingConnections(unittest.TestCase):
    def end(self, keys, *, run, exists=True, dry_run=False):
        tool = conntrack.Conntrack(run_ip=lambda args: NEIGHBOURS, dry_run=dry_run)
        with mock.patch.object(conntrack.proc, "exists", return_value=exists), \
             mock.patch.object(conntrack.proc, "run", side_effect=run) as ran:
            tool.end_connections(POLICY, frozenset(keys))
        return [call.args[0] for call in ran.call_args_list]

    def test_one_delete_per_address_with_its_family(self):
        calls = self.end({"laptop"}, run=finished)
        self.assertEqual(calls, [
            ["conntrack", "-D", "-f", "ipv4", "-s", "10.0.0.7"],
            ["conntrack", "-D", "-f", "ipv6", "-s", "fd00::7"],
        ])

    def test_without_the_tool_it_warns_and_runs_nothing(self):
        with self.assertLogs("tidegate.conntrack", level="WARNING") as logged:
            calls = self.end({"laptop"}, run=finished, exists=False)
        self.assertEqual(calls, [])
        self.assertIn("conntrack", logged.output[0])

    def test_a_dry_run_runs_nothing(self):
        self.assertEqual(self.end({"laptop"}, run=finished, dry_run=True), [])

    def test_nothing_to_delete_is_not_a_warning(self):
        # conntrack exits 1 when no entry matched: the device had nothing open.
        def none_matched(args, **kwargs):
            return finished(args, 1, "conntrack v1.4.7 (conntrack-tools): "
                                     "0 flow entries have been deleted.")
        with self.assertNoLogs("tidegate.conntrack", level="WARNING"):
            self.end({"laptop"}, run=none_matched)

    def test_a_real_failure_is_a_warning_and_the_rest_still_run(self):
        def first_fails(args, **kwargs):
            if args[-1] == "10.0.0.7":
                raise EnforcementError("conntrack timed out after 15s")
            return finished(args)
        with self.assertLogs("tidegate.conntrack", level="WARNING") as logged:
            calls = self.end({"laptop"}, run=first_fails)
        self.assertEqual(len(calls), 2)
        self.assertIn("timed out", logged.output[0])


if __name__ == "__main__":
    unittest.main()
