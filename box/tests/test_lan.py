# lan tests: reading this box's own network from `ip` output. Sample output
# is from a Raspberry Pi acting as a router (eth0 upstream, wlan0 the LAN).

import unittest

from tidegate import lan

ADDRESSES = (
    "1: lo    inet 127.0.0.1/8 scope host lo\\       valid_lft forever preferred_lft forever\n"
    "2: eth0    inet 192.168.1.10/24 brd 192.168.1.255 scope global dynamic eth0\\"
    "       valid_lft 86000sec preferred_lft 86000sec\n"
    "3: wlan0    inet 192.168.4.1/24 brd 192.168.4.255 scope global wlan0\\"
    "       valid_lft forever preferred_lft forever\n"
)
DOCKER = "4: docker0    inet 172.17.0.1/16 brd 172.17.255.255 scope global docker0\n"
LINKS = (
    "1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536 qdisc noqueue state UNKNOWN\n"
    "2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc mq state UP\n"
    "3: wlan0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc mq state UP\n"
    "5: eth0.10@eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 state UP\n"
)
ROUTE = "default via 192.168.1.254 dev eth0 proto dhcp src 192.168.1.10 metric 100\n"


def fake_ip(addresses=ADDRESSES, route=ROUTE, links=LINKS):
    answers = {
        ("-4", "-o", "addr", "show"): addresses,
        ("route", "show", "default"): route,
        ("-o", "link", "show"): links,
    }
    return lambda args: answers.get(tuple(args))


class Neighbours(unittest.TestCase):
    def test_only_entries_with_a_mac(self):
        text = ("192.168.8.20 dev br-lan lladdr AA:bb:cc:dd:ee:ff REACHABLE\n"
                "192.168.8.99 dev br-lan  FAILED\n")
        self.assertEqual(lan.parse_neighbours(text),
                         [lan.Neighbour("192.168.8.20", "br-lan", "aa:bb:cc:dd:ee:ff")])


class TheLanAddress(unittest.TestCase):
    def test_the_one_interface_that_is_not_upstream(self):
        self.assertEqual(lan.address(run_ip=fake_ip()), "192.168.4.1")

    def test_a_named_interface_gives_its_own_address(self):
        self.assertEqual(lan.address("eth0", run_ip=fake_ip()), "192.168.1.10")

    def test_two_candidates_is_no_answer(self):
        # A guess between the LAN and docker0 could put the page where no
        # phone can reach it, and the page is how an unlock is asked for.
        self.assertIsNone(lan.address(run_ip=fake_ip(ADDRESSES + DOCKER)))

    def test_no_default_route_is_no_answer(self):
        # At boot, before the uplink is up, every interface looks like LAN.
        self.assertIsNone(lan.address(run_ip=fake_ip(route="")))

    def test_no_ip_command_is_no_answer(self):
        self.assertIsNone(lan.address(run_ip=lambda args: None))


class LanInterfaceProblems(unittest.TestCase):
    def test_a_lan_interface_is_fine(self):
        self.assertIsNone(lan.interface_problem("wlan0", run_ip=fake_ip()))

    def test_a_vlan_is_found_under_its_own_name(self):
        self.assertIsNone(lan.interface_problem("eth0.10", run_ip=fake_ip()))

    def test_a_missing_interface_is_named(self):
        problem = lan.interface_problem("br-lan", run_ip=fake_ip())
        self.assertIn("no interface", problem)

    def test_the_upstream_interface_is_refused(self):
        problem = lan.interface_problem("eth0", run_ip=fake_ip())
        self.assertIn("default route", problem)

    def test_unknowable_without_ip(self):
        self.assertIn("could not", lan.interface_problem("br-lan", run_ip=lambda args: None))


if __name__ == "__main__":
    unittest.main()
