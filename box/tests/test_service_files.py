# The service managers' restart settings. A daemon that stays dead freezes
# the rules wherever they were, so the next block never starts: these lines
# are enforcement, not packaging, and nothing else would notice them change.

import re
import unittest
from pathlib import Path

OPS = Path(__file__).resolve().parents[1] / "ops"


class TheServiceIsRestartedForEver(unittest.TestCase):
    def test_procd_never_stops_respawning(self):
        # Bare `respawn` is 3600 5 5: five quick deaths (an OOM loop, say)
        # and procd gave up for good. A last value of 0 means no limit.
        script = (OPS / "tidegate.init").read_text()
        found = re.findall(r"^\s*procd_set_param respawn\b(.*)$", script, re.MULTILINE)
        self.assertEqual(len(found), 1, "expected exactly one respawn line")
        values = found[0].split()
        self.assertEqual(len(values), 3, "respawn needs threshold, delay and retry")
        self.assertEqual(values[2], "0", "a non-zero retry count gives up after that many")

    def test_systemd_never_hits_its_start_limit(self):
        unit = (OPS / "tidegate.service").read_text()
        self.assertRegex(unit, r"(?m)^Restart=always$")
        self.assertRegex(unit, r"(?m)^StartLimitIntervalSec=0$")


if __name__ == "__main__":
    unittest.main()
