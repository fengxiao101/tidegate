#!/usr/bin/env python3
"""Every malformed policy must be *refused* by both layers — never crash them,
and never be accepted by one and refused by the other.

A crash is worse than it looks: the Mac's daemon and its watchdog read the
same policy, so a policy that crashes one crashes both, and pf is never
enabled after the next reboot. On the box, anything other than a PolicyError
escapes the last-good fallback. This puts every wrong-typed value in every
field of a valid policy, plus malformed addresses, and runs both parsers.

    python3 shared/conformance/parser_fuzz.py          # exit 1 on any problem
"""

from __future__ import annotations

import copy
import json
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "box"))

from tidegate.errors import PolicyError  # noqa: E402
from tidegate.policy import parse  # noqa: E402

TIDEGATECTL = ROOT / "macos/.build/debug/tidegatectl"

# Uses every field, so every field gets fuzzed.
VALID = {
    "version": 1,
    "timezone": "Europe/London",
    "clients": {
        "laptop": {"label": "Laptop", "mac": "aa:bb:cc:dd:ee:ff", "ip": "192.168.8.10"},
    },
    "windows": [
        {"name": "work", "mode": "block_all", "days": ["mon", "tue"],
         "start": "09:00", "end": "17:00", "clients": ["laptop"]},
        {"name": "evening", "mode": "soft", "days": ["everyday"],
         "start": "18:00", "end": "24:00"},
    ],
    "blocked_domains": ["example.com"],
    "exempt_destinations": ["192.168.8.0/24", "fd00::/16"],
    "lock": {"unlock_delay_minutes": 15, "confirm_window_minutes": 5,
             "unlock_duration_minutes": 30, "emergency_allowance": 3},
}

WRONG_VALUES = [None, True, 1, 1.5, "", "x", [], [None], [["a"]], [1], {}, {"a": 1},
                # Text that is a string but not safe text: it reached nft
                # comments and dnsmasq lines (third adversarial review).
                "a\nb", "\x1b[2J", "\ud800"]

# Client keys that are not safe names. Each must be refused by both.
BAD_KEYS = ["laptop\n        accept\n        #", "my laptop", "-laptop", "", "x" * 33,
            "\ud800", "laptop;", "lap/top"]

# Addresses that look nearly right. Each must be refused by both, wherever an
# address goes.
BAD_ADDRESSES = ["", "/", "192.168.1.0/", "/24", "fe80::1%eth0", "10.0.0.0/8/8",
                 "10.0.0.0/-1", "10.0.0.0/+8", "10.0.0.0/ 8", "::/", "1.2.3", "1.2.3.4.5"]


def paths(node, prefix=()):
    """Every location in the document, as a tuple of keys and indexes."""
    yield prefix
    if isinstance(node, dict):
        for key, child in node.items():
            yield from paths(child, prefix + (key,))
    elif isinstance(node, list):
        for index, child in enumerate(node):
            yield from paths(child, prefix + (index,))


def without(document, path):
    changed = copy.deepcopy(document)
    target = changed
    for key in path[:-1]:
        target = target[key]
    del target[path[-1]]
    return changed


def with_value(document, path, value):
    changed = copy.deepcopy(document)
    target = changed
    for key in path[:-1]:
        target = target[key]
    target[path[-1]] = value
    return changed


def cases():
    """(name, document, must_refuse). Wrong types and missing keys need only
    the same answer from both; a bad address must be refused by both."""
    for path in paths(VALID):
        if not path:
            continue
        where = ".".join(map(str, path))
        for value in WRONG_VALUES:
            yield f"{where} = {json.dumps(value)}", with_value(VALID, path, value), False
        if isinstance(path[-1], str):
            yield f"{where} missing", without(VALID, path), False
    for bad in BAD_KEYS:
        renamed = copy.deepcopy(VALID)
        renamed["clients"] = {bad: VALID["clients"]["laptop"]}
        renamed["windows"][0]["clients"] = [bad]
        yield f"client key {bad!r}", renamed, True
    for bad in BAD_ADDRESSES:
        yield f"exempt {bad!r}", with_value(VALID, ("exempt_destinations", 0), bad), True
        yield f"client ip {bad!r}", with_value(VALID, ("clients", "laptop", "ip"), bad), True


def python_verdict(document) -> str:
    try:
        parse(document)
    except PolicyError:
        return "refused"
    except Exception as exc:  # the bug this file exists to find
        return f"CRASHED ({type(exc).__name__}: {exc})"
    return "accepted"


def swift_verdict(document, scratch: pathlib.Path) -> str:
    scratch.write_text(json.dumps(document))
    result = subprocess.run([str(TIDEGATECTL), "validate", "--policy", str(scratch)],
                            capture_output=True, text=True)
    if result.returncode == 0:
        return "accepted"
    if result.returncode < 0 or "Fatal error" in result.stderr:
        return f"CRASHED ({result.stderr.strip().splitlines()[-1][:80] if result.stderr.strip() else result.returncode})"
    return "refused"


def main() -> int:
    if not TIDEGATECTL.exists():
        print(f"build the Mac CLI first: cd macos && swift build ({TIDEGATECTL})")
        return 2
    problems = []
    total = 0
    with tempfile.TemporaryDirectory() as tmp:
        scratch = pathlib.Path(tmp) / "policy.json"
        for name, document, must_refuse in cases():
            total += 1
            box = python_verdict(document)
            mac = swift_verdict(document, scratch)
            wrongly_accepted = must_refuse and "accepted" in (box, mac)
            if "CRASHED" in box or "CRASHED" in mac or box != mac or wrongly_accepted:
                problems.append(f"{name}: box {box}, mac {mac}")
    for problem in problems:
        print(" ", problem)
    print(f"{total} malformed policies; {len(problems)} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
