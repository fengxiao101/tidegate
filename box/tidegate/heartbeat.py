# heartbeat — proof that the scheduler loop is alive, written by `run` and by
# nothing else.
#
# This used to be read from the lock state's last_seen_at, which every lock
# transition stamps: `unlock request`, `apply --commit` and `clear` all made a
# dead scheduler look alive to `doctor` for minutes afterwards. A separate
# file with exactly one writer cannot be refreshed by anything else.
#
# In /var/run because liveness should not survive a reboot (after one, "no
# beat yet" is the truth until the first tick), and because /var/run is RAM on
# both OpenWrt and systemd machines, so a write every tick wears nothing.

from __future__ import annotations

import logging
from datetime import datetime
from pathlib import Path

from . import files

logger = logging.getLogger(__name__)

DEFAULT_PATH = Path("/var/run/tidegate.heartbeat")


def beat(path: Path, now: datetime) -> None:
    """Record that the loop completed a tick at `now`. Never raises: failing
    to write the heartbeat must not stop the loop it reports on."""
    try:
        files.write_atomic(path, now.isoformat())
    except OSError as exc:
        logger.warning("could not write the heartbeat at %s: %s", path, exc)


def last(path: Path) -> datetime | None:
    """When the loop last completed a tick, or None if it has not since boot."""
    try:
        return datetime.fromisoformat(path.read_text(encoding="utf-8").strip())
    except (OSError, ValueError):
        return None
