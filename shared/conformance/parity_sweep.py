#!/usr/bin/env python3
"""Compare the two implementations at every half hour over a span of days.

The fixtures in this directory are hand-picked cases: they say what the spec
means. This is the complement — it says nothing about what is *correct*, only
that the two layers give the SAME answer, including at moments nobody thought
to write a case for. A disagreement here is a bug in one of them even when
both look reasonable.

    python3 shared/conformance/parity_sweep.py
    python3 shared/conformance/parity_sweep.py --step 15 --days 3

Needs the Swift binary built:  cd macos && swift build
"""

import argparse
import pathlib
import subprocess
import sys
from datetime import datetime, timedelta, timezone

ROOT = pathlib.Path(__file__).resolve().parents[2]
SWIFT = ROOT / "macos/.build/debug/tidegatectl"
#: The example, plus one built for the edges it lacks: windows ending at
#: 24:00, a hand-off between modes at midnight, and a whole-day block — all
#: in a DST timezone, so the countdowns cross both.
POLICIES = [
    ROOT / "shared/example-policy.json",
    ROOT / "shared/conformance/sweep-policy-midnight.json",
]

sys.path.insert(0, str(ROOT / "box"))
from tidegate import schedule                       # noqa: E402
from tidegate.policy import load                    # noqa: E402

#: Spans worth sweeping. The DST ones are the point: America/New_York changes
#: offset inside them, so a layer that hardcodes an offset — or reads UTC —
#: disagrees here and nowhere else.
SPANS = [
    ("an ordinary week", datetime(2026, 12, 6, tzinfo=timezone.utc)),
    ("spring forward (EST -> EDT)", datetime(2026, 3, 6, tzinfo=timezone.utc)),
    ("fall back (EDT -> EST)", datetime(2026, 10, 30, tzinfo=timezone.utc)),
]


def swift_status(policy_path, client, instant):
    """(mode, countdown) as the Swift CLI reports them.

    Two answers per call, not one: the mode says what is in force, and the
    countdown says when that changes. The countdown is where DST arithmetic
    goes wrong, and it went wrong on the Python side first — a layer that
    walks the wall clock rather than elapsed time disagrees only inside a
    DST span, which is exactly what the spans below cover.
    """
    result = subprocess.run(
        [str(SWIFT), "status", "--policy", str(policy_path),
         "--client", client, "--at", instant.strftime("%Y-%m-%dT%H:%M:%SZ")],
        capture_output=True, text=True,
    )
    if result.returncode != 0:
        raise SystemExit(f"swift failed at {instant}: {result.stderr.strip()}")
    # Line 1 is "laptop: block_all", line 2 the countdown. Soft mode adds a
    # third advisory line; parsing the whole output made every soft moment
    # look like a disagreement with itself.
    lines = result.stdout.strip().splitlines()
    return lines[0].split(": ", 1)[1].strip(), lines[1].strip()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--step", type=int, default=30, help="minutes")
    parser.add_argument("--days", type=int, default=8)
    args = parser.parse_args()

    if not SWIFT.exists():
        raise SystemExit(f"no binary at {SWIFT}. Run: cd macos && swift build")

    disagreements = []
    compared = 0
    clients = set()

    for policy_path, (label, start) in (
        (path, span) for path in POLICIES for span in SPANS
    ):
        policy = load(policy_path)
        clients |= set(policy.clients)
        label = f"{policy_path.stem} / {label}"
        points = (args.days * 24 * 60) // args.step
        for index in range(points):
            instant = start + timedelta(minutes=index * args.step)
            moment = schedule.local_now(policy, now=instant)
            for client in sorted(policy.clients):
                python_answers = (
                    schedule.effective_mode(policy, client, moment).name.lower(),
                    schedule.format_countdown(
                        schedule.minutes_until_mode_change(policy, client, moment)
                    ),
                )
                swift_answers = swift_status(policy_path, client, instant)
                compared += len(python_answers)
                for what, mine, theirs in zip(
                    ("mode", "countdown"), python_answers, swift_answers
                ):
                    if mine != theirs:
                        disagreements.append(
                            f"{label}: {instant:%Y-%m-%d %H:%M}Z / {client} / {what}: "
                            f"python={mine!r} swift={theirs!r} "
                            f"(local {moment:%a %H:%M %Z})"
                        )
        print(f"  swept {label}: {args.days} days at {args.step}-minute steps")

    print()
    print(f"{compared} comparisons across {len(clients)} clients "
          f"(mode and countdown at each moment)")
    if disagreements:
        print(f"{len(disagreements)} DISAGREEMENT(S):")
        for line in disagreements[:20]:
            print(f"  {line}")
        if len(disagreements) > 20:
            print(f"  ... and {len(disagreements) - 20} more")
        return 1
    print("the two layers agree at every point")
    return 0


if __name__ == "__main__":
    sys.exit(main())
