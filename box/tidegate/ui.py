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
# knows it.
#
# But "no password" is not "anyone, from anywhere". A POST whose Origin is
# another site is refused: otherwise any web page the owner visits could
# submit a hidden form to this address — reachable even during a block — and
# spend a lifetime emergency unlock, which has no delay to protect it. That
# is cross-site request forgery, and the defence is not authentication: it
# only checks the request came from this page.

from __future__ import annotations

import html
import ipaddress
import json
import socket
import socketserver
from urllib.parse import urlsplit
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Callable

from . import schedule
from .errors import TidegateError
from .lock import Instant, Lock, deadline_of, is_emergency_grant, phase_of
from .policy import Mode, Policy

#: Bind to the LAN so phones can reach it. Port is high so we need no root.
DEFAULT_HOST = "0.0.0.0"
DEFAULT_PORT = 8777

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


def render_status(
    policy: Policy, instant: Instant, lock: Lock | None = None
) -> dict:
    """The status payload. Shared by the HTML page and the JSON endpoint, so
    the two can't disagree.

    Takes an Instant rather than reading the clocks itself: one reading serves
    a whole request, and a test can drive the monotonic clock instead of
    waiting fifteen real minutes for a lock to mature.
    """
    states = schedule.client_states(policy, instant.wall)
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

_EMERGENCY_FORM = """    <form method="post" action="/unlock/emergency">
      <button type="submit" class="quiet">
        Emergency unlock ({emergencies_remaining} of {emergency_allowance} left)
      </button>
    </form>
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
    # Emergencies are offered only where skipping the delay makes sense; in
    # CONFIRMABLE the wait is already served, so spending one would be waste.
    emergency = ""
    if lock_status["phase"] in ("idle", "waiting") and lock_status.get(
        "emergencies_remaining", 0
    ):
        emergency = _EMERGENCY_FORM.format(
            emergencies_remaining=lock_status["emergencies_remaining"],
            emergency_allowance=lock_status["emergency_allowance"],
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

    Takes a callable rather than a Policy so an edited policy file shows up
    without a restart — the CLI passes a loader.
    """

    #: Path -> the Lock method that serves it, and the message on success. Each
    #: action is one line here rather than its own handler branch. Methods, not
    #: names: a misspelt name would only fail when the button was pressed.
    actions: dict[str, tuple[Callable[[Lock, Instant], object], str]] = {
        "/unlock/request": (Lock.request, "Unlock requested. Come back when the wait is up."),
        "/unlock/confirm": (Lock.confirm, "Unlocked."),
        "/unlock/cancel": (Lock.cancel, "Request cancelled."),
        "/unlock/emergency": (Lock.emergency, "Emergency unlock used."),
    }

    class Handler(BaseHTTPRequestHandler):
        server_version = "tidegate"

        def do_GET(self) -> None:  # noqa: N802 — name fixed by BaseHTTPRequestHandler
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

        def do_POST(self) -> None:  # noqa: N802
            route = self.path.rstrip("/")
            if route not in actions:
                self._send_text(404, "not found\n")
                return
            if self._cross_site():
                self._send_text(403, "refused: this came from another site's page, or from a name "
                                "that is not the box's own. Open the page at the box's IP address "
                                f"(http://<box IP>:{DEFAULT_PORT}) and try again.\n")
                return
            if lock is None:
                self._send_page(notice=("error", "No commitment layer configured."))
                return

            step, success = actions[route]
            instant = self._now()
            try:
                step(lock, instant)
                notice = ("ok", success)
            except TidegateError as exc:
                # Refusals are normal here — asking to confirm too early, or
                # with no emergencies left. Show the reason, don't 500.
                notice = ("error", str(exc))
            except OSError as exc:
                notice = ("error", f"Could not save lock state: {exc}")
            self._send_page(notice=notice)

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
            host = self.headers.get("Host")
            # DNS rebinding: a page at evil.example re-points that name at the
            # box, so Origin and Host both say evil.example and agree. Only
            # the box's own names close it. (Plain-HTTP origins get no
            # Sec-Fetch-Site from browsers, so that check cannot help here.)
            if host is not None and not names_this_box(host):
                return True
            origin = self.headers.get("Origin")
            if origin is None:
                return False
            return urlsplit(origin).netloc != (host or "")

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


class _StatusServer(ThreadingHTTPServer):
    """ThreadingHTTPServer without the hostname lookup.

    GOTCHA: HTTPServer.server_bind calls socket.getfqdn(), which needs
    Python's "idna" codec — and OpenWrt's python3-light does not ship it.
    Measured on OpenWrt 25.12: the status page raised LookupError on start,
    and because the daemon started the page first, enforcement never ran.
    Nothing here uses the name, so it is simply not looked up.
    """

    def server_bind(self) -> None:
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = str(host)
        self.server_port = port
