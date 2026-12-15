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
import time
import unittest
from unittest import mock
from datetime import datetime, timedelta, timezone
from pathlib import Path

from tidegate import audit, ui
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

    def test_the_page_never_offers_an_emergency(self):
        # It skips the delay, and the page cannot tell the owner from any
        # other device on the network. CLI only; see ui.py's header.
        idle = ui.render_page(self.status())
        self.lock.request(at())
        waiting = ui.render_page(self.status())
        for page in (idle, waiting):
            self.assertNotIn("/unlock/emergency", page)

    def test_the_page_still_shows_the_emergency_count(self):
        # Hidden as a button, not as a number: an allowance you can't see
        # isn't a real limit.
        self.assertIn("2 of 2", ui.render_page(self.status()))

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
        # Unpaced: these tests press buttons back to back. Pacing has its own.
        with mock.patch.object(ui, "PAGE_ACTION_INTERVAL_SECONDS", 0):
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

    def test_post_cannot_spend_an_emergency(self):
        # Any device on the LAN can POST without an Origin (curl), and an
        # emergency skips the delay for every client. So the route is gone.
        status, _ = self.call("POST", "/unlock/emergency")
        self.assertEqual(status, 404)
        self.assertEqual(self.lock.state().emergencies_used, 0)
        self.assertIsNone(self.lock.state().grant)

    # --- cross-site requests ----------------------------------------------
    #
    # Any page the owner visits could otherwise submit a hidden form here and
    # start, cancel or confirm an unlock. The box stays reachable during a
    # block, so "they can't load the page while blocked" is no defence.

    def test_a_form_from_another_site_cannot_start_a_request(self):
        status, _ = self.call("POST", "/unlock/request", {"Origin": "http://evil.example"})
        self.assertEqual(status, 403)
        self.assertIsNone(self.lock.state().pending)

    def test_the_fetch_metadata_header_alone_is_enough(self):
        status, _ = self.call("POST", "/unlock/request", {"Sec-Fetch-Site": "cross-site"})
        self.assertEqual(status, 403)
        self.assertIsNone(self.lock.state().pending)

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

    def test_dns_rebinding_cannot_start_a_request(self):
        # The attacker's page, its name re-pointed at the box: Origin and Host
        # agree, so the Origin check alone let this through.
        status, _ = self.call("POST", "/unlock/request",
                              {"Host": "evil.example", "Origin": "http://evil.example"})
        self.assertEqual(status, 403)
        self.assertIsNone(self.lock.state().pending)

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

    def test_dns_rebinding_cannot_read_the_status(self):
        # A rebound page can read what it fetches: when the blocks are, and
        # whether the owner is unlocked right now.
        for path in ("/status.json", "/"):
            with self.subTest(path=path):
                status, body = self.call("GET", path, {"Host": "evil.example"})
                self.assertEqual(status, 403)
                self.assertNotIn("phase", body)

    def test_unknown_route_is_404(self):
        self.assertEqual(self.call("GET", "/nope")[0], 404)
        self.assertEqual(self.call("POST", "/nope")[0], 404)


class APageErrorIsAnAnswer(unittest.TestCase):
    """A policy that fails to load used to raise inside the handler, which
    closed the connection with no response at all: a phone showed a blank
    'connection reset' instead of saying what was wrong."""

    def test_an_exception_while_rendering_is_a_500(self):
        from tidegate.errors import PolicyError

        def broken():
            raise PolicyError("policy.json: not valid JSON")

        server = ui.make_server(broken, lock=None, host="127.0.0.1", port=0)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=5)
        self.addCleanup(conn.close)
        with self.assertLogs("tidegate.ui", level="ERROR"):
            conn.request("GET", "/")
            response = conn.getresponse()
        self.assertEqual(response.status, 500)
        self.assertIn("not valid JSON", response.read().decode())


class ASlowClientCannotHoldThePage(unittest.TestCase):
    """The page runs in the daemon's process. Idle connections used to be
    held forever, one thread each, until the box ran out of memory and nft
    could no longer be spawned."""

    def serve(self):
        server = ui.make_server(lambda: POLICY, lock=None, host="127.0.0.1", port=0)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server.server_address[1]

    def connect(self, port):
        import socket
        sock = socket.create_connection(("127.0.0.1", port), timeout=3)
        self.addCleanup(sock.close)
        return sock

    def test_a_half_sent_request_is_dropped(self):
        original = ui.REQUEST_DEADLINE_SECONDS
        ui.REQUEST_DEADLINE_SECONDS = 0.3
        self.addCleanup(setattr, ui, "REQUEST_DEADLINE_SECONDS", original)
        sock = self.connect(self.serve())
        sock.sendall(b"GET / HTTP/1.1\r\n")  # and then nothing more
        # Closed by the server within its timeout; recv would block otherwise.
        self.assertEqual(sock.recv(1024), b"")

    def test_a_trickled_request_is_dropped_at_its_deadline(self):
        # One byte at a time, each well inside any per-read timeout: the
        # reviewer held a connection for 42 s this way, and 16 of them locked
        # everyone out of the page.
        import socket
        with mock.patch.object(ui, "REQUEST_DEADLINE_SECONDS", 0.5):
            port = self.serve()
        sock = self.connect(port)
        sock.sendall(b"GET / HTTP/1.1\r\nX-Slow: ")
        started = time.monotonic()
        closed = False
        while time.monotonic() - started < 3:
            try:
                sock.sendall(b"a")
                sock.settimeout(0.2)
                closed = sock.recv(1024) == b""
            except socket.timeout:
                continue
            except OSError:  # reset: we wrote after the server closed
                closed = True
            if closed:
                break
        self.assertTrue(closed, "a trickling client kept its connection past the deadline")
        self.assertLess(time.monotonic() - started, 2)

    def test_a_huge_header_block_is_refused_without_buffering_it(self):
        # http.server alone allows 100 headers of 64 KB each.
        sock = self.connect(self.serve())
        sock.sendall(b"GET / HTTP/1.1\r\nX-Pad: " + b"a" * (ui.MAX_HEAD_BYTES + 600) + b"\r\n")
        answer = sock.recv(1024)
        self.assertTrue(answer.startswith(b"HTTP/1.0 431"), answer[:40])

    def test_an_ordinary_request_with_bare_line_feeds_is_answered(self):
        # The head's end is found for "\n\n" too, as http.server accepts.
        sock = self.connect(self.serve())
        sock.sendall(b"GET /status.json HTTP/1.0\nHost: 127.0.0.1\n\n")
        self.assertTrue(sock.recv(1024).startswith(b"HTTP/1.0 200"))

    def test_one_address_cannot_take_every_slot(self):
        server = ui.make_server(lambda: POLICY, lock=None, host="127.0.0.1", port=0)
        self.addCleanup(server.server_close)
        taken = [server._take_slot("192.168.8.20") for _ in range(ui.MAX_CONNECTIONS_PER_CLIENT)]
        self.assertEqual(taken, [True] * ui.MAX_CONNECTIONS_PER_CLIENT)
        self.assertFalse(server._take_slot("192.168.8.20"), "past the per-address cap")
        self.assertTrue(server._take_slot("192.168.8.21"), "another device was locked out")
        server._give_back("192.168.8.20")
        self.assertTrue(server._take_slot("192.168.8.20"), "a slot given back was lost")

    def test_connections_past_the_cap_are_turned_away(self):
        original = ui.MAX_CONNECTIONS
        ui.MAX_CONNECTIONS = 2
        self.addCleanup(setattr, ui, "MAX_CONNECTIONS", original)
        port = self.serve()
        held = [self.connect(port) for _ in range(ui.MAX_CONNECTIONS)]
        extra = self.connect(port)
        self.assertEqual(extra.recv(1024), b"", "a connection past the cap was kept")
        for sock in held:
            sock.close()



class PageActionsArePaced(LockFixture):
    """Each action is a ledger line on the router's flash, and the page has
    no identity to limit per person: a request/cancel loop wrote ~1,700
    lines in 20 s."""

    def setUp(self):
        super().setUp()
        self.ledger = audit.AuditLog(Path(self._dir.name) / "audit.jsonl")
        self.lock = Lock(POLICY.lock, LockStore(Path(self._dir.name) / "lock.json"), self.ledger)
        server = ui.make_server(lambda: POLICY, lock=self.lock, host="127.0.0.1", port=0)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.port = server.server_address[1]

    def post(self, path):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            conn.request("POST", path, headers={"Content-Length": "0"})
            return conn.getresponse().read().decode()
        finally:
            conn.close()

    def test_a_request_and_cancel_loop_writes_one_line(self):
        for _ in range(5):
            self.post("/unlock/request")
            body = self.post("/unlock/cancel")
        self.assertIn("Too soon after the last unlock action", body)
        self.assertEqual(len(self.ledger.events()), 1)
        self.assertIsNotNone(self.lock.state().pending, "the refused cancel acted")

    def test_a_refused_action_does_not_use_up_the_turn(self):
        # A confirm that is too early changed nothing, so the next real
        # action must not be told to wait for it.
        self.post("/unlock/confirm")
        self.assertIn("Unlock requested", self.post("/unlock/request"))


class Pacer(unittest.TestCase):
    def test_lets_one_action_through_per_interval(self):
        pacer = ui._Pacer(0.2)
        ran = []
        self.assertEqual(pacer.run(lambda: ran.append(1)), 0)
        self.assertGreater(pacer.run(lambda: ran.append(2)), 0)
        time.sleep(0.25)
        self.assertEqual(pacer.run(lambda: ran.append(3)), 0)
        self.assertEqual(ran, [1, 3])

    def test_an_action_that_raises_does_not_count(self):
        pacer = ui._Pacer(60)

        def refused():
            raise ValueError("refused")

        with self.assertRaises(ValueError):
            pacer.run(refused)
        self.assertEqual(pacer.run(lambda: None), 0)


class TheScheduleIsWorkedOutOncePerMinute(unittest.TestCase):
    """Its countdowns step minute by minute two days ahead: 0.26 s a render
    at 20 clients and 20 windows, on every status page load."""

    def test_the_same_minute_is_answered_from_the_cache(self):
        cache = ui._ScheduleCache()
        with mock.patch.object(ui.schedule, "client_states",
                               wraps=ui.schedule.client_states) as work:
            first = cache.get(POLICY, MONDAY_10AM)
            again = cache.get(POLICY, MONDAY_10AM + timedelta(seconds=59))
            self.assertEqual(work.call_count, 1)
            self.assertEqual(first, again)
            cache.get(POLICY, MONDAY_10AM + timedelta(minutes=1))
            self.assertEqual(work.call_count, 2)

    def test_another_policy_is_worked_out_afresh(self):
        cache = ui._ScheduleCache()
        cache.get(POLICY, MONDAY_10AM)
        other = parse({"version": 1, "timezone": "UTC",
                       "clients": {"phone": {"mac": "aa:bb:cc:dd:ee:ff"}}, "windows": []})
        self.assertFalse(cache.get(other, MONDAY_10AM)[0].is_blocked)

    def test_the_repeated_hour_is_two_different_minutes(self):
        # 01:30 happens twice when New York's clocks go back, and the two
        # compare equal as wall times.
        from zoneinfo import ZoneInfo
        zone = ZoneInfo("America/New_York")
        first = datetime(2026, 11, 1, 1, 30, tzinfo=zone)
        second = first.replace(fold=1)
        cache = ui._ScheduleCache()
        with mock.patch.object(ui.schedule, "client_states", return_value=()) as work:
            cache.get(POLICY, first)
            cache.get(POLICY, second)
        self.assertEqual(work.call_count, 2)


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
                started = cli._start_status_page(lambda: POLICY, None, "0.0.0.0", 8777)
        finally:
            cli.ui.make_server = original
        self.assertFalse(started)

    def test_a_lan_address_that_cannot_be_bound_falls_back_to_every_interface(self):
        # The page is the only unlock path for an owner without root, so a
        # LAN address that is not up yet must not leave them with none.
        from tidegate import __main__ as cli
        bound = []

        def only_wildcard(provider, *, lock, host, port):
            if host != ui.DEFAULT_HOST:
                raise OSError("cannot assign requested address")
            bound.append(host)
            return mock.Mock()

        with mock.patch.object(cli.ui, "make_server", only_wildcard):
            with self.assertLogs(level="WARNING"):
                started = cli._start_status_page(lambda: POLICY, None, "192.168.8.1", 0)
        self.assertTrue(started)
        self.assertEqual(bound, [ui.DEFAULT_HOST])

    def test_under_run_the_page_shows_the_policy_being_enforced(self):
        # It used to re-read the file: an edited policy showed as in force
        # when it was not, and a damaged one broke every request.
        from tidegate import __main__ as cli
        from tidegate.errors import PolicyError

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            policy_path = root / "policy.json"
            policy_path.write_text(json.dumps({
                "version": 1, "timezone": "UTC", "windows": [],
                "clients": {"phone": {"mac": "aa:bb:cc:dd:ee:ff"}}}))
            paths = cli.Paths(root / "lock.json", root / "audit.jsonl",
                              root / "blocklist.conf", root / "heartbeat")
            enforcer = mock.Mock(policy=POLICY, lock=None)
            # SystemExit, not an Exception: the loop retries those forever.
            enforcer.apply.side_effect = SystemExit
            with mock.patch.object(cli, "_make_enforcer", return_value=enforcer), \
                 mock.patch.object(cli.signal, "signal"), \
                 mock.patch.object(cli.ui, "make_server") as make_server:
                with self.assertRaises(SystemExit):
                    cli.cmd_run(policy_path, paths, tick=1, serve=True,
                                host="127.0.0.1", port=0, dry_run=True)
            policy_path.write_bytes(b"\xff damaged")
            provider = make_server.call_args.args[0]
            try:
                shown = provider()
            except PolicyError:
                self.fail("the page read the file on disk, not the enforced policy")
        self.assertIs(shown, POLICY)


if __name__ == "__main__":
    unittest.main()
