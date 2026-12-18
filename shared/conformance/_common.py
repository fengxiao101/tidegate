"""What parity_sweep.py and parser_fuzz.py share: where the repository is,
the box's package on the import path, and the Mac's CLI they compare it with.

Run as scripts, they find this file because Python puts a script's own
directory on the import path.
"""

import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "box"))

#: The Mac layer's command-line tool, as `swift build` leaves it.
TIDEGATECTL = ROOT / "macos/.build/debug/tidegatectl"


def require_tidegatectl() -> None:
    """Exit 2 (could not check, which is not a failed check) when the Mac CLI
    is not built, saying how to build it."""
    if not TIDEGATECTL.exists():
        print(f"no Mac CLI at {TIDEGATECTL}. Build it first: cd macos && swift build",
              file=sys.stderr)
        raise SystemExit(2)
