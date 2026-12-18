"""What the box's tests share: temporary directories, quiet loggers, and the
repository's root. One definition each, rather than one per test file."""

from __future__ import annotations

import json
import logging
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
#: The files both layers are tested against (shared/conformance/README.md).
FIXTURES = REPO_ROOT / "shared" / "conformance"
EXAMPLE_POLICY = REPO_ROOT / "shared" / "example-policy.json"

#: A fixed weekday morning, so a test about the schedule never depends on
#: when it runs. 2026-12-07 is a Monday.
MONDAY_10AM = datetime(2026, 12, 7, 10, 0, tzinfo=timezone.utc)


def load_fixture(name: str):
    return json.loads((FIXTURES / name).read_text(encoding="utf-8"))


def assert_none_failed(test: unittest.TestCase, failures: list[str], *,
                       checked: int | None = None, what: str = "assertions") -> None:
    """Every failure in one report, so one run shows all a fixture breaks."""
    heading = f"\n{len(failures)} of {checked} {what} failed:" if checked is not None else ""
    test.assertEqual(failures, [], heading + "\n  " + "\n  ".join(failures))


def temp_dir(test: unittest.TestCase) -> Path:
    """A fresh directory, removed when `test` ends, pass or fail."""
    directory = tempfile.TemporaryDirectory()
    test.addCleanup(directory.cleanup)
    return Path(directory.name)


def quiet(test: unittest.TestCase, *loggers: str) -> None:
    """Silence warnings the code under test gives on purpose, for one test.
    assertLogs still sees them: it sets its own level while it listens."""
    for name in loggers:
        _silence(name, test.addCleanup)


def quiet_module(*loggers: str) -> None:
    """quiet() for a whole test module; call it from setUpModule."""
    for name in loggers:
        _silence(name, unittest.addModuleCleanup)


def _silence(name: str, add_cleanup) -> None:
    logger = logging.getLogger(name)
    add_cleanup(logger.setLevel, logger.level)
    logger.setLevel(logging.CRITICAL)
