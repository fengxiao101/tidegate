# Status page tests.
#
# Two things matter here beyond "does it render": the page must never act on a
# GET (browsers prefetch, and an unlock nobody asked for defeats the point),
# and the HTML and JSON views must not be able to disagree.

import http.client
import json
import logging
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

from tidegate import ui
from tidegate.lock import Instant, Lock, LockStore, Phase, phase_of
from tidegate.policy import parse

POLICY = parse(
    {
        "version": 1,
        "timezone": "UTC",
        "clients": {
            "phone": {"label": "iPhone", "mac": "aa:bb:cc:dd:ee:ff"},
            "laptop": {"label": "MacBook", "mac": "11:22:33:44:55:66"},
        },
        "windows": [
            {
                "name": "deep work",
                "mode": "block_all",
                "days": ["mon"],
                "start": "09:00",
                "end": "12:00",
            }
        ],
        "lock": {"unlock_delay_minutes": 15, "emergency_allowance": 2},
    }
)

MONDAY_10AM = datetime(2026, 12, 7, 10, 0, tzinfo=timezone.utc)
MONO0 = 50_000.0


def at(minutes=0.0):
    """A clock reading `minutes` after the fixture start. Drives the monotonic
    clock, which is the only thing lock deadlines respond to."""
    return Instant.at(MONDAY_10AM + timedelta(minutes=minutes), MONO0 + minutes * 60)


def setUpModule():
    logging.getLogger("tidegate.lock").setLevel(logging.CRITICAL)


def tearDownModule():
    logging.getLogger("tidegate.lock").setLevel(logging.NOTSET)


class LockFixture(unittest.TestCase):
    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.lock = Lock(POLICY.lock, LockStore(Path(self._dir.name) / "lock.json"))

    def tearDown(self):
        self._dir.cleanup()

    def status(self, instant=None):
        return ui.render_status(POLICY, instant or at(), self.lock)


class StatusPayload(LockFixture):
    def test_reports_blocked_clients(self):
        clients = {c["key"]: c for c in self.status()["clients"]}
        self.assertTrue(clients["phone"]["blocked"])

    def test_always_reports_the_emergency_count(self):
        # An allowance you can't see isn't a real limit.
        self.assertEqual(self.status()["lock"]["emergencies_remaining"], 2)

    def test_phase_tracks_the_lock(self):
        self.assertEqual(self.status()["lock"]["phase"], "idle")
        self.lock.request(at())
        self.assertEqual(self.status()["lock"]["phase"], "waiting")

    def test_waiting_reports_minutes_left_exactly(self):
        self.lock.request(at())
        self.assertEqual(self.status()["lock"]["minutes_left"], 15)

    def test_granted_is_flagged_as_emergency_when_it_was_one(self):
        self.lock.emergency(at())
        lock_status = self.status()["lock"]
        self.assertEqual(lock_status["phase"], "granted")
        self.assertTrue(lock_status["emergency_grant"])

    def test_no_lock_configured_is_reported_not_crashed(self):
        payload = ui.render_status(POLICY, at(), None)
        self.assertFalse(payload["lock"]["configured"])


class PageRendering(LockFixture):
    def test_renders_every_client(self):
        self.assertEqual(ui.render_page(self.status()).count('class="client'), 2)

    def test_idle_offers_a_request_button(self):
        page = ui.render_page(self.status())
        self.assertIn('action="/unlock/request"', page)
        self.assertNotIn('action="/unlock/confirm"', page)

    def test_waiting_offers_cancel_but_not_confirm(self):
        self.lock.request(at())
        page = ui.render_page(self.status())
        self.assertIn('action="/unlock/cancel"', page)
        self.assertNotIn('action="/unlock/confirm"', page)

    def test_confirmable_offers_confirm(self):
        self.lock.request(at())
        later = at(16)
        self.assertIs(phase_of(self.lock.state(later), later), Phase.CONFIRMABLE)
        page = ui.render_page(ui.render_status(POLICY, later, self.lock))
        self.assertIn('action="/unlock/confirm"', page)

    def test_confirmable_does_not_offer_an_emergency(self):
        # The wait is already served, so spending one would be pure waste.
        self.lock.request(at())
        page = ui.render_page(ui.render_status(POLICY, at(16), self.lock))
        self.assertNotIn('action="/unlock/emergency"', page)

    def test_exhausted_allowance_hides_the_emergency_button(self):
        self.lock.emergency(at())
        self.lock.tick(at(119))
        self.lock.emergency(at(120))
        self.lock.tick(at(240))
        page = ui.render_page(ui.render_status(POLICY, at(240), self.lock))
        self.assertNotIn('action="/unlock/emergency"', page)

    def test_granted_shows_no_action_buttons(self):
        self.lock.emergency(at())
        page = ui.render_page(self.status())
        self.assertNotIn("<form", page)

    def test_notice_is_escaped(self):
        page = ui.render_page(self.status(), ("error", "<script>x</script>"))
        self.assertNotIn("<script>", page)
        self.assertIn("&lt;script&gt;", page)


class Routes(LockFixture):
    """Exercised over real HTTP, because the GET/POST split is the thing most
    worth proving and it only exists in the handler."""

    def setUp(self):
        super().setUp()
        self.server = ui.make_server(lambda: POLICY, lock=self.lock, host="127.0.0.1", port=0)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        super().tearDown()

    def call(self, method, path, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            conn.request(method, path, headers={"Content-Length": "0", **(headers or {})})
            response = conn.getresponse()
            return response.status, response.read().decode()
        finally:
            conn.close()

    def test_status_page_is_served(self):
        status, body = self.call("GET", "/")
        self.assertEqual(status, 200)
        self.assertIn("Tidegate", body)

    def test_json_endpoint_matches_the_page_state(self):
        _, body = self.call("GET", "/status.json")
        self.assertEqual(json.loads(body)["lock"]["phase"], "idle")

    def test_get_on_an_unlock_route_does_not_act(self):
        # The important one. A prefetch or a pasted link must not start a
        # request, let alone grant anything.
        status, _ = self.call("GET", "/unlock/request")
        self.assertEqual(status, 405)
        self.assertIsNone(self.lock.state().pending)

    def test_get_cannot_spend_an_emergency(self):
        self.call("GET", "/unlock/emergency")
        self.assertEqual(self.lock.state().emergencies_used, 0)

    def test_post_starts_a_request(self):
        status, body = self.call("POST", "/unlock/request")
        self.assertEqual(status, 200)
        self.assertIn("Unlock requested", body)
        self.assertIsNotNone(self.lock.state().pending)

    def test_post_confirm_too_early_shows_the_reason(self):
        self.call("POST", "/unlock/request")
        status, body = self.call("POST", "/unlock/confirm")
        # A refusal is normal, not a server error.
        self.assertEqual(status, 200)
        self.assertIn("still waiting", body)
        self.assertIsNone(self.lock.state().grant)

    def test_post_cancel_clears_the_request(self):
        self.call("POST", "/unlock/request")
        self.call("POST", "/unlock/cancel")
        self.assertIsNone(self.lock.state().pending)

    def test_post_emergency_grants_and_counts(self):
        self.call("POST", "/unlock/emergency")
        self.assertEqual(self.lock.state().emergencies_used, 1)
        self.assertIsNotNone(self.lock.state().grant)

    # --- cross-site requests ----------------------------------------------
    #
    # Any page the owner visits could otherwise submit a hidden form here and
    # spend a lifetime emergency unlock. The box stays reachable during a
    # block, so "they can't load the page while blocked" is no defence.

    def test_a_form_from_another_site_cannot_spend_an_emergency(self):
        status, _ = self.call("POST", "/unlock/emergency", {"Origin": "http://evil.example"})
        self.assertEqual(status, 403)
        self.assertEqual(self.lock.state().emergencies_used, 0)
        self.assertIsNone(self.lock.state().grant)

    def test_the_fetch_metadata_header_alone_is_enough(self):
        status, _ = self.call("POST", "/unlock/emergency", {"Sec-Fetch-Site": "cross-site"})
        self.assertEqual(status, 403)
        self.assertEqual(self.lock.state().emergencies_used, 0)

    def test_a_null_origin_is_refused(self):
        # Sandboxed iframes and file:// pages send Origin: null.
        status, _ = self.call("POST", "/unlock/request", {"Origin": "null"})
        self.assertEqual(status, 403)
        self.assertIsNone(self.lock.state().pending)

    def test_the_pages_own_buttons_still_work(self):
        # The control: a same-origin form post, as the page itself sends.
        here = f"127.0.0.1:{self.port}"
        status, _ = self.call("POST", "/unlock/request",
                              {"Origin": f"http://{here}", "Sec-Fetch-Site": "same-origin"})
        self.assertEqual(status, 200)
        self.assertIsNotNone(self.lock.state().pending)

    def test_dns_rebinding_cannot_spend_an_emergency(self):
        # The attacker's page, its name re-pointed at the box: Origin and Host
        # agree, so the Origin check alone let this through.
        status, _ = self.call("POST", "/unlock/emergency",
                              {"Host": "evil.example", "Origin": "http://evil.example"})
        self.assertEqual(status, 403)
        self.assertEqual(self.lock.state().emergencies_used, 0)

    def test_the_boxs_own_names_still_work(self):
        from tidegate.ui import names_this_box
        for host in ("192.168.8.1", "192.168.8.1:8777", "[fd00::1]:8777", "localhost:8777",
                     "OpenWrt", "openwrt.lan:8777", "openwrt.home.arpa", "openwrt.lan."):
            with self.subTest(host=host):
                self.assertTrue(names_this_box(host, hostname="OpenWrt"))

    def test_names_that_only_look_like_the_box_are_refused(self):
        from tidegate.ui import names_this_box
        for host in ("openwrt.attacker.example", "evil.example", "openwrt.lan.attacker.example",
                     "lan", "xopenwrt.lan"):
            with self.subTest(host=host):
                self.assertFalse(names_this_box(host, hostname="OpenWrt"))

    def test_unknown_route_is_404(self):
        self.assertEqual(self.call("GET", "/nope")[0], 404)
        self.assertEqual(self.call("POST", "/nope")[0], 404)



class TheStatusPageNeverTakesEnforcementDown(unittest.TestCase):
    """Measured on OpenWrt 25.12: the page crashed on start, and because the
    daemon started it first, nothing was ever enforced."""

    def test_it_starts_without_the_hostname_lookup_openwrt_cannot_do(self):
        # python3-light has no "idna" codec, which socket.getfqdn needs.
        # Simulate that machine exactly: make the lookup fail as it did there.
        import socket
        original = socket.getfqdn

        def no_idna(*args, **kwargs):
            raise LookupError("unknown encoding: idna")

        socket.getfqdn = no_idna
        try:
            server = ui.make_server(lambda: POLICY, lock=None, port=0, host="127.0.0.1")
        finally:
            socket.getfqdn = original
        server.server_close()

    def test_a_page_that_cannot_start_is_survived(self):
        from tidegate import __main__ as cli
        original = cli.ui.make_server

        def broken(*args, **kwargs):
            raise OSError("address already in use")

        cli.ui.make_server = broken
        try:
            with self.assertLogs(level="ERROR"):
                started = cli._start_status_page(Path("/nonexistent"), None, 8777)
        finally:
            cli.ui.make_server = original
        self.assertFalse(started)


if __name__ == "__main__":
    unittest.main()
