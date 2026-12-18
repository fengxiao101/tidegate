"""The shared ledger fixtures (shared/conformance/ledger-cases.json).

The ledger floors the lifetime emergency count in both layers, so both must
read the same file the same way. An adversarial review found they did not:
Python's splitlines() split on characters Swift does not, and Swift treated
\\r\\n as one character. The Mac runs the same file in LedgerConformanceTests.
"""

import base64
import json
import tempfile
import unittest
from pathlib import Path

from tidegate import audit
from tests.support import FIXTURES, assert_none_failed

CASES = FIXTURES / "ledger-cases.json"


class LedgerConformance(unittest.TestCase):
    def test_every_case(self):
        spec = json.loads(CASES.read_text())
        failures = []
        for case in spec["cases"]:
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "audit.jsonl"
                path.write_bytes(base64.b64decode(case["bytes_base64"]))
                got = audit.AuditLog(path).count(spec["kind"])
            if got != case["expect_count"]:
                failures.append(f"{case['name']}: expected {case['expect_count']}, got {got}")
        assert_none_failed(self, failures)


if __name__ == "__main__":
    unittest.main()
