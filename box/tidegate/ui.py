# ui — status page and unlock controls on the box's own address.
#
# Reachable even while everything is blocked, because we only filter the
# `forward` hook and traffic to the box goes through `input` (see ruleset.py).
#
# Unlock actions are POST only. A GET must never change anything: browsers
# prefetch links, and an unlock you didn't ask for defeats the entire point.
#
# GOTCHA: there is deliberately no authentication. Anyone on the box's
# network can request an unlock — which is fine, because requesting one doesn't
# grant it. The delay is the security boundary, not a password. Don't add a
# password and assume it hardened anything; the person you're defending against
# knows it. A request from here is never scoped, so it unlocks every client.
#
# That is also why there is no emergency button. An emergency skips the delay,
# and with no identity here any device on the LAN (curl sends no Origin) could
# spend one for every client. It stays in the CLI, which needs root on the box.
#
# GOTCHA: for the same reason anyone here can cancel someone else's pending
# request, restarting their wait. That only ever delays an unlock, so it is
# accepted rather than guarded by an identity the page doesn't have. What is
# guarded is the cost to the box: actions are paced (one a minute, for
# everyone), and a connection gets a hard deadline and a size cap, because
# this page runs inside the enforcing daemon and must never take it down.
#
# But "no password" is not "anyone, from anywhere". A POST whose Origin is
# another site is refused: otherwise any web page the owner visits could
# submit a hidden form to this address — reachable even during a block — and
# start or cancel an unlock. That is cross-site request forgery, and the
# defence is not authentication: it only checks the request came from this
# page.

from __future__ import annotations

import html
import io
import ipaddress
import json
import logging
import math
import re
import socket
import socketserver
import threading
import time
from collections import Counter
from datetime import datetime
from urllib.parse import urlsplit
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Callable

from . import schedule
from .errors import TidegateError
from .lock import Instant, Lock, deadline_of, is_emergency_grant, phase_of
from .policy import Mode, Policy

logger = logging.getLogger(__name__)

#: Every interface, upstream included. The fallback when `--host auto` cannot
#: tell the LAN address (__main__._resolve_host), and it logs when it is used.
DEFAULT_HOST = "0.0.0.0"
#: High, so binding it needs no root.
DEFAULT_PORT = 8777

#: Seconds from accepting a connection to having its whole request line and
#: headers, however slowly they trickle in. A phone on weak Wi-Fi needs well
#: under one. A per-read timeout alone was no limit: one byte every 6 s held a
#: connection for ever, and 16 of them locked everyone out of the page.
REQUEST_DEADLINE_SECONDS = 10
#: Bytes of request line plus headers. A browser sends under 2 KB here; 16 KB
#: is nginx-sized headroom for cookies the router's own admin page set on this
#: address. http.server alone allows 100 headers of 64 KB: measured, 16 such
#: connections took the daemon from 23 MB to 148 MB, enough for a small
#: router's OOM killer to end enforcement with it.
MAX_HEAD_BYTES = 16 * 1024
#: Connections served at once; later ones are closed at once. A household's
#: phones fit with room to spare, and it bounds threads (and RAM) on a router.
MAX_CONNECTIONS = 16
#: Connections one address may hold, so one device cannot take every slot. A
#: browser needs one or two here (the page, then its favicon).
MAX_CONNECTIONS_PER_CLIENT = 4
#: Seconds after an unlock action from the page that changed something before
#: the next may. Each writes a line to the ledger on the router's flash, and
#: with no identity here a script looping request/cancel wrote ~1,700 lines in
#: 20 s. At one a minute, worst case is ~100 KB a day. A person never notices:
#: confirming comes a whole unlock delay after requesting.
PAGE_ACTION_INTERVAL_SECONDS = 60

_MODE_LABELS = {Mode.ALLOW: "open", Mode.SOFT: "soft block", Mode.BLOCK_ALL: "blocked"}


def render_lock(lock: Lock | None, instant: Instant) -> dict:
    """What the commitment layer is doing. Always reports the emergency count,
    because an allowance you can't see isn't a real limit."""
    if lock is None:
        return {"configured": False, "phase": "idle"}
    state = lock.state(instant)
    deadline = deadline_of(state, instant)
    return {
        "configured": True,
        "phase": phase_of(state, instant).value,
        "emergencies_remaining": lock.emergencies_remaining(state),
        "emergency_allowance": lock.settings.emergency_allowance,
        "delay_minutes": lock.settings.unlock_delay_minutes,
        "minutes_left": (
            schedule.minutes_remaining(deadline, instant.wall) if deadline else None
        ),
        "emergency_grant": is_emergency_grant(state, instant),
    }


class _ScheduleCache:
    """The last schedule.client_states answer, reused within its minute.

    Its countdowns step minute by minute up to two days ahead: 0.26 s per
    render at 20 clients and 20 windows, so a loop of GETs could keep the
    daemon's CPU busy. The answer depends only on the policy and the minute
    (windows have minute resolution, and the steps are whole minutes), so
    within one minute it cannot change. The lock's part of the page is never
    cached: it must show a button press at once.
    """

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._entry: tuple[tuple, Policy, tuple] | None = None

    def get(self, policy: Policy, moment: datetime) -> tuple:
        # The absolute minute plus the zone, not the wall time: in the hour a
        # clock goes back, the same wall minute happens twice and compares
        # equal, but the two have different countdowns.
        minute = (int(moment.timestamp() // 60), moment.tzinfo)
        with self._lock:
            entry = self._entry
        if entry is not None and entry[0] == minute and entry[1] == policy:
            return entry[2]
        states = schedule.client_states(policy, moment)
        with self._lock:
            self._entry = (minute, policy, states)
        return states


_client_states = _ScheduleCache().get


def render_status(
    policy: Policy, instant: Instant, lock: Lock | None = None
) -> dict:
    """The status payload. Shared by the HTML page and the JSON endpoint, so
    the two can't disagree.

    Takes an Instant rather than reading the clocks itself: one reading serves
    a whole request, and a test can drive the monotonic clock instead of
    waiting fifteen real minutes for a lock to mature.
    """
    states = _client_states(policy, instant.wall)
    return {
        "now": instant.wall.isoformat(timespec="seconds"),
        "timezone": policy.timezone,
        "lock": render_lock(lock, instant),
        "clients": [
            {
                "key": state.key,
                "label": state.label,
                "mode": state.mode.name.lower(),
                "mode_label": _MODE_LABELS[state.mode],
                "blocked": state.is_blocked,
                "countdown": schedule.format_countdown(state.minutes_until_change),
                "reasons": list(state.reasons),
            }
            for state in states
        ],
    }


_PAGE = """<!doctype html>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Tidegate</title>
<style>
  body {{ font: 16px/1.5 -apple-system, system-ui, sans-serif;
         margin: 0; padding: 2rem 1.25rem; background: #14161a; color: #e8eaed; }}
  main {{ max-width: 34rem; margin: 0 auto; }}
  h1 {{ font-size: 1.1rem; letter-spacing: .08em; text-transform: uppercase;
       color: #8b929e; margin: 0 0 1.5rem; }}
  .client {{ border: 1px solid #272b33; border-radius: .6rem;
            padding: 1rem 1.1rem; margin-bottom: .75rem; }}
  .label {{ font-weight: 600; }}
  .mode {{ float: right; font-size: .8rem; padding: .15rem .55rem;
          border-radius: 1rem; background: #272b33; color: #9aa2ae; }}
  .blocked .mode {{ background: #3b1f22; color: #ff8a8a; }}
  .meta {{ color: #8b929e; font-size: .875rem; margin-top: .35rem; }}
  footer {{ color: #5f6671; font-size: .8rem; margin-top: 2rem; }}
  .lock {{ border: 1px solid #272b33; border-radius: .6rem; padding: 1rem 1.1rem;
          margin-top: 1.25rem; }}
  .lock.waiting {{ border-color: #4a3c1d; }}
  .lock.ready {{ border-color: #1d4a35; }}
  .lock.granted {{ border-color: #1d3a4a; }}
  .lock form {{ margin: .6rem 0 0; }}
  button {{ font: inherit; font-size: .9rem; padding: .45rem 1rem; cursor: pointer;
           border: 0; border-radius: .4rem; background: #e8eaed; color: #14161a; }}
  button.quiet {{ background: transparent; color: #8b929e;
                 border: 1px solid #343941; }}
  .notice {{ border-radius: .5rem; padding: .7rem 1rem; margin-bottom: 1rem;
            font-size: .9rem; }}
  .notice.ok {{ background: #16291f; color: #86e0ab; }}
  .notice.error {{ background: #2b1a1c; color: #ff9c9c; }}
</style>
<main>
  <h1>Tidegate</h1>
  {clients}
  {lock}
  <footer>{now} &middot; {timezone}</footer>
</main>
"""

#: One template per phase. A table beats an if-chain that builds markup in four
#: near-identical branches, and it keeps the copy for each state in one place.
_LOCK_PANELS = {
    "idle": """  <div class="lock">
    <div class="meta">Blocks lift only after a {delay_minutes}-minute wait.</div>
    <form method="post" action="/unlock/request">
      <button type="submit">Request unlock</button>
    </form>
    {emergency}
  </div>
""",
    "waiting": """  <div class="lock waiting">
    <div class="label">Unlock requested</div>
    <div class="meta">Confirm in {minutes_left} min. You'll have to ask again
      then &mdash; this won't unlock on its own.</div>
    <form method="post" action="/unlock/cancel">
      <button type="submit" class="quiet">Cancel request</button>
    </form>
    {emergency}
  </div>
""",
    "confirmable": """  <div class="lock ready">
    <div class="label">Wait served &mdash; confirm within {minutes_left} min</div>
    <div class="meta">Let this expire and the full wait starts over.</div>
    <form method="post" action="/unlock/confirm">
      <button type="submit">Unlock now</button>
    </form>
  </div>
""",
    "granted": """  <div class="lock granted">
    <div class="label">Unlocked{emergency_note}</div>
    <div class="meta">Blocks return in {minutes_left} min.</div>
  </div>
""",
}

#: A count, not a button: emergencies are CLI only (see the header).
_EMERGENCY_NOTE = """    <div class="meta">
      {emergencies_remaining} of {emergency_allowance} emergency unlocks left
      &mdash; from the box&rsquo;s command line only.</div>
"""

_NOTICE = """  <div class="notice {kind}">{message}</div>
"""

_CLIENT = """  <div class="client{blocked_class}">
    <span class="mode">{mode_label}</span>
    <span class="label">{label}</span>
    <div class="meta">{countdown}{reasons}</div>
  </div>
"""


def render_lock_panel(lock_status: dict) -> str:
    if not lock_status.get("configured"):
        return ""
    template = _LOCK_PANELS.get(lock_status["phase"], "")
    if not template:
        return ""
    # Only the idle and waiting panels have an {emergency} slot.
    emergency = _EMERGENCY_NOTE.format(
        emergencies_remaining=lock_status.get("emergencies_remaining", 0),
        emergency_allowance=lock_status.get("emergency_allowance", 0),
    )
    return template.format(
        delay_minutes=lock_status.get("delay_minutes", 0),
        minutes_left=lock_status.get("minutes_left") or 0,
        emergency=emergency,
        emergency_note=" (emergency)" if lock_status.get("emergency_grant") else "",
    )


def render_page(status: dict, notice: tuple[str, str] | None = None) -> str:
    blocks = []
    if notice is not None:
        kind, message = notice
        blocks.append(_NOTICE.format(kind=html.escape(kind), message=html.escape(message)))
    for client in status["clients"]:
        reasons = client["reasons"]
        blocks.append(
            _CLIENT.format(
                blocked_class=" blocked" if client["blocked"] else "",
                mode_label=html.escape(client["mode_label"]),
                label=html.escape(client["label"]),
                countdown=html.escape(client["countdown"]),
                reasons=(
                    " &middot; " + html.escape(", ".join(reasons)) if reasons else ""
                ),
            )
        )
    return _PAGE.format(
        clients="".join(blocks) or "  <p>No clients configured.</p>",
        lock=render_lock_panel(status.get("lock", {})),
        now=html.escape(status["now"]),
        timezone=html.escape(status["timezone"]),
    )


def make_server(
    policy_provider: Callable[[], Policy],
    *,
    lock: Lock | None = None,
    host: str = DEFAULT_HOST,
    port: int = DEFAULT_PORT,
) -> ThreadingHTTPServer:
    """Build the status server.

    Takes a callable so `serve` can re-read the file per request, while
    `run --serve` hands over the policy the enforcer actually loaded.
    """

    #: Path -> the Lock method that serves it, and the message on success. Each
    #: action is one line here rather than its own handler branch. Methods, not
    #: names: a misspelt name would only fail when the button was pressed.
    #: No emergency, on purpose: see the header.
    actions: dict[str, tuple[Callable[[Lock, Instant], object], str]] = {
        "/unlock/request": (Lock.request, "Unlock requested. Come back when the wait is up."),
        "/unlock/confirm": (Lock.confirm, "Unlocked."),
        "/unlock/cancel": (Lock.cancel, "Request cancelled."),
    }

    #: One for the whole page, shared by every connection's thread.
    pacer = _Pacer(PAGE_ACTION_INTERVAL_SECONDS)

    class Handler(BaseHTTPRequestHandler):
        server_version = "tidegate"
        # Read at server build time, so tests can shorten them. `timeout` is
        # per socket operation: it bounds sending the answer, not reading.
        timeout = REQUEST_DEADLINE_SECONDS
        deadline_seconds = REQUEST_DEADLINE_SECONDS
        head_limit = MAX_HEAD_BYTES

        def setup(self) -> None:
            """Read the whole request head before http.server parses any of
            it, against one deadline and one size cap. Left to itself,
            http.server reads line by line with a timeout per read: a trickle
            never trips it, and each line may be 64 KB."""
            super().setup()
            deadline = time.monotonic() + self.deadline_seconds
            self.head_too_large = False
            try:
                head = read_head(self.connection, deadline, self.head_limit)
            except HeadTooLarge:
                head, self.head_too_large = None, True
            self.connection.settimeout(self.timeout)
            # Parsed from memory. Nothing (None) when the client gave up or
            # ran out of time: an empty request is answered with silence.
            self.rfile.close()
            self.rfile = io.BytesIO(head or b"")

        def handle(self) -> None:
            if self.head_too_large:
                # Set by hand: http.server fills these in only once it parses.
                self.command, self.requestline, self.request_version = "", "", "HTTP/1.0"
                self._send_text(431, "request headers too large\n")
                return
            super().handle()

        def do_GET(self) -> None:  # noqa: N802 — name fixed by BaseHTTPRequestHandler
            self._answer(self._get)

        def do_POST(self) -> None:  # noqa: N802
            self._answer(self._post)

        def _answer(self, respond: Callable[[], None]) -> None:
            """Run a route, turning any exception into a 500. Without this a
            damaged policy closed the connection with no response at all.
            Safe because every body is rendered before its headers go out."""
            try:
                respond()
            except Exception as exc:
                logger.exception("status page request failed")
                self._send_text(500, f"tidegate status page error: {exc}\n")

        def _get(self) -> None:
            # GETs too: a rebound page cannot change anything, but it could
            # read status.json and learn when the blocks are and when the
            # owner is unlocked.
            if self._foreign_host():
                self._refuse_foreign()
                return
            route = self.path.rstrip("/")
            if route in ("", "/status"):
                self._send_page()
            elif route == "/status.json":
                self._send(200, "application/json", json.dumps(self._status(), indent=2))
            elif route in actions:
                # These exist, but only over POST (see the header). Saying so
                # beats a 404.
                self._send_text(405, "use POST\n")
            else:
                self._send_text(404, "not found\n")

        def _post(self) -> None:
            route = self.path.rstrip("/")
            if route not in actions:
                self._send_text(404, "not found\n")
                return
            if self._cross_site():
                self._refuse_foreign()
                return
            if lock is None:
                self._send_page(notice=("error", "No commitment layer configured."))
                return

            step, success = actions[route]
            instant = self._now()
            try:
                wait = pacer.run(lambda: step(lock, instant))
                if wait:
                    notice = ("error", "Too soon after the last unlock action. Try again in "
                              f"{math.ceil(wait)} seconds.")
                else:
                    notice = ("ok", success)
            except TidegateError as exc:
                # Refusals are normal here — asking to confirm too early, or
                # with no emergencies left. Show the reason, don't 500.
                notice = ("error", str(exc))
            except OSError as exc:
                notice = ("error", f"Could not save lock state: {exc}")
            self._send_page(notice=notice)

        def _refuse_foreign(self) -> None:
            self._send_text(403, "refused: this came from another site's page, or from a name "
                            "that is not the box's own. Open the page at the box's IP address "
                            f"(http://<box IP>:{DEFAULT_PORT}) and try again.\n")

        def _foreign_host(self) -> bool:
            """Whether the request is addressed to a name that is not this
            box's. DNS rebinding: a page at evil.example re-points that name
            at the box, so the browser treats the box as evil.example and
            lets the page read and post to it. Only the box's own names close
            that. No Host at all (HTTP/1.0, a script) names nothing foreign."""
            host = self.headers.get("Host")
            return host is not None and not names_this_box(host)

        def _cross_site(self) -> bool:
            """Whether a browser sent this POST from another site's page.

            Browsers say so two ways; either is enough. A request with
            neither header (curl, a script on the box) is not a browser page
            and is let through — it can do no more than the buttons can.
            An Origin of "null" (sandboxed frames, file://) has no host, so it
            never matches, and is refused.
            """
            fetch_site = self.headers.get("Sec-Fetch-Site")
            if fetch_site is not None and fetch_site not in ("same-origin", "none"):
                return True
            # Plain-HTTP origins get no Sec-Fetch-Site from browsers, so a
            # rebound name is caught only here.
            if self._foreign_host():
                return True
            origin = self.headers.get("Origin")
            if origin is None:
                return False
            return urlsplit(origin).netloc != (self.headers.get("Host") or "")

        def _now(self) -> Instant:
            return Instant.now(schedule.local_now(policy_provider()))

        def _status(self) -> dict:
            return render_status(policy_provider(), self._now(), lock)

        def _send_page(self, notice: tuple[str, str] | None = None) -> None:
            self._send(200, "text/html; charset=utf-8", render_page(self._status(), notice))

        def _send_text(self, code: int, body: str) -> None:
            self._send(code, "text/plain; charset=utf-8", body)

        def _send(self, code: int, content_type: str, body: str) -> None:
            encoded = body.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(encoded)))
            # The status page must never be cached — a stale countdown on a
            # phone is exactly the kind of quiet wrongness we're avoiding.
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(encoded)

        def log_message(self, *args) -> None:
            pass  # Quiet: this runs under a service manager.

    return _StatusServer((host, port), Handler)


#: Suffixes nobody can register publicly, so a name under one is this
#: network's own: OpenWrt's default domain is "lan"; ".local" is mDNS;
#: ".home.arpa" (RFC 8375) and ".internal" are reserved for exactly this.
_PRIVATE_SUFFIXES = ("lan", "local", "home.arpa", "internal", "localdomain")


def names_this_box(host_header: str, hostname: str | None = None) -> bool:
    """Whether a Host header can only mean this box: an IP address, localhost,
    or the box's own hostname, bare or under a private suffix. Not merely a
    name *starting* with the hostname — openwrt.attacker.example would pass."""
    name = urlsplit("//" + host_header).hostname or ""
    try:
        ipaddress.ip_address(name)
        return True
    except ValueError:
        pass
    own = (hostname or socket.gethostname()).split(".")[0].lower()
    ours = {"localhost", own} | {f"{own}.{suffix}" for suffix in _PRIVATE_SUFFIXES}
    return name.rstrip(".") in ours


class HeadTooLarge(Exception):
    """A request line and headers past MAX_HEAD_BYTES."""


#: The blank line that ends a request head. "\n\n" as well as "\r\n\r\n":
#: http.server accepts bare line feeds, so this must not stall on them.
_HEAD_END = re.compile(rb"\n\r?\n")
#: Bytes asked of the socket per read. Any size works; this is one page.
_READ_CHUNK = 4096


def read_head(connection: socket.socket, deadline: float, limit: int) -> bytes | None:
    """Read up to and including the blank line that ends a request head.

    None if the client closes, or `deadline` (time.monotonic) passes, first:
    a half-sent request is dropped, never parsed as if it were complete.
    Raises HeadTooLarge past `limit` bytes, so a connection never buffers
    more than about `limit` plus one read.
    """
    received = bytearray()
    while True:
        end = _HEAD_END.search(received)
        if end is not None:
            if end.end() > limit:
                raise HeadTooLarge
            return bytes(received)
        if len(received) > limit:
            raise HeadTooLarge
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return None
        # Re-armed before every read, so the deadline is the whole request's.
        connection.settimeout(remaining)
        try:
            chunk = connection.recv(_READ_CHUNK)
        except OSError:  # socket.timeout included
            return None
        if not chunk:
            return None
        received += chunk


class _Pacer:
    """Lets an action run only if the last one that succeeded was at least
    `interval` seconds ago. One for the whole page, not per client: clients
    here have no identity, and an address is free to change."""

    def __init__(self, interval: float) -> None:
        self._interval = interval
        self._last: float | None = None
        # Held across the action too, so two requests at once cannot both
        # find the way clear.
        self._lock = threading.Lock()

    def run(self, action: Callable[[], object]) -> float:
        """Run `action` and return 0, or return the seconds still to wait
        without running it. An action that raises changed nothing, so it
        does not count against the next one."""
        with self._lock:
            now = time.monotonic()
            if self._last is not None:
                wait = self._last + self._interval - now
                if wait > 0:
                    return wait
            action()
            self._last = now
            return 0.0


class _StatusServer(ThreadingHTTPServer):
    """ThreadingHTTPServer without the hostname lookup, and with caps on
    connections served at once, in all and from any one address.

    GOTCHA: HTTPServer.server_bind calls socket.getfqdn(), which needs
    Python's "idna" codec — and OpenWrt's python3-light does not ship it.
    Measured on OpenWrt 25.12: the status page raised LookupError on start,
    and because the daemon started the page first, enforcement never ran.
    Nothing here uses the name, so it is simply not looked up.

    BYPASS: a device with several LAN addresses can still fill every slot.
    That denies only the page, never enforcement: each connection is bounded
    in time and memory, and a page you cannot reach unlocks nothing.
    """

    def __init__(self, *args, **kwargs) -> None:
        # Read here so tests can lower the caps.
        self._max_total = MAX_CONNECTIONS
        self._max_per_client = MAX_CONNECTIONS_PER_CLIENT
        #: Address -> connections it holds. One lock guards it, so the two
        #: caps are checked against the same count.
        self._held: Counter[str] = Counter()
        self._held_lock = threading.Lock()
        super().__init__(*args, **kwargs)

    def process_request(self, request, client_address) -> None:
        address = client_address[0]
        if not self._take_slot(address):
            # Full: close rather than queue, so a flood costs no threads.
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self._give_back(address)  # no thread started to give it back
            raise

    def process_request_thread(self, request, client_address) -> None:
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._give_back(client_address[0])

    def _take_slot(self, address: str) -> bool:
        with self._held_lock:
            if sum(self._held.values()) >= self._max_total:
                return False
            if self._held[address] >= self._max_per_client:
                return False
            self._held[address] += 1
            return True

    def _give_back(self, address: str) -> None:
        with self._held_lock:
            self._held[address] -= 1
            if self._held[address] <= 0:
                del self._held[address]

    def server_bind(self) -> None:
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = str(host)
        self.server_port = port
