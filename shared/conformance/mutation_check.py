#!/usr/bin/env python3
"""Negative control for the conformance fixtures, in both languages.

A fixture file that passes proves nothing by itself — it has to be able to
FAIL. This breaks each implementation on purpose, in ways someone plausibly
could, and checks the tests notice. A MISSED line means the tests have a blind
spot; it does not mean the code is fine.

Two scopes, because they answer different questions. By default a mutation is
checked against the SHARED fixtures only, which answers "do the two layers
really hold each other to this?". A mutation tagged `full` is checked against
the whole suite instead, for properties only one layer can have — file locking,
the ledger floor — where there is nothing to agree about.

    python3 shared/conformance/mutation_check.py          # both
    python3 shared/conformance/mutation_check.py python    # one language

GOTCHA: this rewrites source files in place and restores them in a `finally`.
If it is killed hard, check the tree before trusting it — an earlier version
died between write and restore and left a mutation behind, which the test
suite then blamed on the conformance file.
"""

import os
import pathlib
import signal
import subprocess
import sys
from typing import NamedTuple

ROOT = pathlib.Path(__file__).resolve().parents[2]

# Each language says where to mutate and how to ask the fixtures.
SUITES = {
    "python": {
        "cwd": ROOT / "box",
        "command": [sys.executable, "-m", "unittest", "tests.test_conformance"],
        "full": [sys.executable, "-m", "unittest", "discover", "-s", "tests", "-t", ".", "-q"],
    },
    "swift": {
        "cwd": ROOT / "macos",
        "command": ["swift", "test", "--filter", "Conformance"],
        "full": ["swift", "test"],
    },
}

SCHEDULE_PY = ROOT / "box/tidegate/schedule.py"
LOCK_PY = ROOT / "box/tidegate/lock.py"
LOCK_SWIFT = ROOT / "macos/Sources/TidegateCore/Lock.swift"
LOCK_STORE_SWIFT = ROOT / "macos/Sources/TidegateCore/LockStore.swift"
LOCK_KEEPER_SWIFT = ROOT / "macos/Sources/TidegateCore/LockKeeper.swift"
POLICY_PY = ROOT / "box/tidegate/policy.py"
RULESET_PY = ROOT / "box/tidegate/ruleset.py"
SCHEDULE_SWIFT = ROOT / "macos/Sources/TidegateCore/Schedule.swift"
WEEKDAY_SWIFT = ROOT / "macos/Sources/TidegateCore/Weekday.swift"
MODE_SWIFT = ROOT / "macos/Sources/TidegateCore/Mode.swift"
MAIN_PY = ROOT / "box/tidegate/__main__.py"
TRIAL_TEMPLATE = ROOT / "macos/ops/tidegate-trial.template.sh"
TIME_SWIFT = ROOT / "macos/Sources/TidegateCore/TimeOfDay.swift"
FLAGS_SWIFT = ROOT / "macos/Sources/TidegateCore/CommandFlags.swift"
INSTALL_SH = ROOT / "macos/ops/install.sh"
UNINSTALL_SH = ROOT / "macos/ops/uninstall.sh"
PFCTL_SWIFT = ROOT / "macos/Sources/TidegateCore/Pfctl.swift"
CLI_SWIFT = ROOT / "macos/Sources/tidegatectl/main.swift"
DAEMON_SWIFT = ROOT / "macos/Sources/tidegatectl/Daemon.swift"
PFCONF_SWIFT = ROOT / "macos/Sources/TidegateCore/PfConf.swift"
RELEASE_SWIFT = ROOT / "macos/Sources/TidegateCore/Release.swift"
UI_PY = ROOT / "box/tidegate/ui.py"
AUDIT_PY = ROOT / "box/tidegate/audit.py"
POLICY_SWIFT = ROOT / "macos/Sources/TidegateCore/Policy.swift"
STRICT_PY = ROOT / "box/tidegate/strictness.py"
STRICT_SWIFT = ROOT / "macos/Sources/TidegateCore/Strictness.swift"
PFRULESET_SWIFT = ROOT / "macos/Sources/TidegateCore/PfRuleset.swift"
PARSING_SWIFT = ROOT / "macos/Sources/TidegateCore/PolicyParsing.swift"
ENFORCER_PY = ROOT / "box/tidegate/enforcer.py"
DNS_PY = ROOT / "box/tidegate/dns.py"
DOCTOR_PY = ROOT / "box/tidegate/doctor.py"
AGENT_SWIFT = ROOT / "macos/Sources/TidegateCore/MacAgent.swift"
QUICK_PAUSE_SWIFT = ROOT / "macos/Sources/TidegateCore/QuickPause.swift"
GATE_SWIFT = ROOT / "macos/Sources/TidegateCore/Gate.swift"
GATE_CONTROLLER_SWIFT = ROOT / "macos/Sources/TidegateCore/GateController.swift"
CONTROL_SWIFT = ROOT / "macos/Sources/TidegateCore/Control.swift"
AWAY_SWIFT = ROOT / "macos/Sources/TidegateCore/AwayGate.swift"
CODE_IDENTITY_SWIFT = ROOT / "macos/Sources/TidegateCore/CodeIdentity.swift"
PFLOG_SWIFT = ROOT / "macos/Sources/TidegateCore/BlockedAttempts.swift"
SOCKETS_SWIFT = ROOT / "macos/Sources/TidegateCore/SocketScanner.swift"
ADMIN_SWIFT = ROOT / "macos/Sources/TidegateCore/AdminCommand.swift"
GATE_SETTINGS_SWIFT = ROOT / "macos/Sources/TidegateCore/GateSettings.swift"
AUDIT_REPORT_SWIFT = ROOT / "macos/Sources/TidegateCore/AuditReport.swift"
TRAFFIC_SWIFT = ROOT / "macos/Sources/TidegateCore/TrafficRecord.swift"
CLOCK_WATCH_SWIFT = ROOT / "macos/Sources/TidegateCore/ClockWatch.swift"
MENU_STATE_SWIFT = ROOT / "macos/Sources/TidegateCore/MenuState.swift"
DIAGNOSTICS_SWIFT = ROOT / "macos/Sources/TidegateCore/Diagnostics.swift"
SELFTEST_SWIFT = ROOT / "macos/Sources/TidegateCore/SelfTest.swift"
DAEMON_TICK_SWIFT = ROOT / "macos/Sources/TidegateCore/DaemonTick.swift"
STOPPED_SWIFT = ROOT / "macos/Sources/TidegateCore/StoppedPrograms.swift"
SUBPROCESS_SWIFT = ROOT / "macos/Sources/TidegateCore/Subprocess.swift"
RETRY_SWIFT = ROOT / "macos/Sources/TidegateCore/RetryFilter.swift"

# (language, file, description, find, replace)
class Mutation(NamedTuple):
    language: str          # which suite runs it: "python" or "swift"
    path: pathlib.Path
    description: str
    find: str              # must appear exactly once in `path`
    replace: str
    scope: str = "command"  # or "full": the whole suite, not just conformance


_TABLE = [
    # --- the commitment layer -----------------------------------------------
    #
    # Every one of these makes an unlock easier to get. That is the direction
    # mistakes go in here: nobody accidentally writes a stricter lock.
    ("python", LOCK_PY, "lock: reboot while waiting does not restart the wait",
     "return instant.monotonic < baseline_monotonic", "return False"),
    ("python", LOCK_PY, "lock: reboot while unlocked keeps the unlock",
     """        if _rebooted_since(grant.monotonic_at_grant, grant.boot_at_grant, instant):
            logger.warning("reboot detected while unlocked — the unlock ends")
            grant = None
        elif grant.elapsed(instant) >= grant.duration_seconds:""",
     """        if grant.elapsed(instant) >= grant.duration_seconds:"""),
    ("python", LOCK_PY, "lock: confirmable before the wait is served",
     "if state.pending.elapsed(instant) < state.pending.required_seconds:",
     "if False:"),
    ("python", LOCK_PY, "lock: the confirm window never closes",
     """        return self.required_seconds + self.confirm_window_seconds""",
     """        return float("inf")"""),
    ("swift", LOCK_SWIFT, "lock: reboot while waiting does not restart the wait",
     "instant.monotonic < baseline", "false"),
    ("swift", LOCK_SWIFT, "lock: confirmable before the wait is served",
     "return pending.elapsed(instant) < pending.requiredSeconds ? .waiting : .confirmable",
     "return .confirmable"),
    ("swift", LOCK_SWIFT, "lock: the confirm window never closes",
     ">= current.requiredSeconds + current.confirmWindowSeconds {",
     ">= Double.infinity {"),
    ("swift", LOCK_SWIFT, "lock: an expired grant still counts",
     "} else if current.elapsed(instant) >= current.durationSeconds {",
     "} else if false {"),
    ("python", SCHEDULE_PY, "end boundary inclusive not exclusive",
     "window.start_min <= minute < window.end_min",
     "window.start_min <= minute <= window.end_min"),
    ("python", SCHEDULE_PY, "start boundary exclusive not inclusive",
     "window.start_min <= minute < window.end_min",
     "window.start_min < minute < window.end_min"),
    ("python", SCHEDULE_PY, "midnight crossing: drop yesterday's tail",
     "return started_today or started_yesterday", "return started_today"),
    ("python", SCHEDULE_PY, "week wrap: (today - 1) without modulo",
     "yesterday = (today - 1) % 7", "yesterday = today - 1"),
    ("python", SCHEDULE_PY, "precedence: first match not strictest",
     "return max(modes, default=Mode.ALLOW)",
     "return next(iter(modes), Mode.ALLOW)"),
    ("python", POLICY_PY, "client scoping ignored",
     "return self.client_keys is None or client_key in self.client_keys",
     "return True"),

    # The countdown, which the fixtures only started asserting once a real
    # DST bug got through: the box walked the wall clock, so on the night the
    # clocks move it told the owner a block ends an hour before it does.
    ("python", SCHEDULE_PY, "countdown walks the wall clock across DST",
     "shifted = moment.astimezone(timezone.utc) + timedelta(minutes=minutes)\n"
     "    return shifted.astimezone(moment.tzinfo)",
     "return moment + timedelta(minutes=minutes)"),
    ("python", SCHEDULE_PY, "countdown horizon halved",
     "DEFAULT_HORIZON_MINUTES = 2 * MINUTES_PER_DAY",
     "DEFAULT_HORIZON_MINUTES = MINUTES_PER_DAY"),

    ("swift", SCHEDULE_SWIFT, "end boundary inclusive not exclusive",
     "startMinute <= minute && minute < endMinute",
     "startMinute <= minute && minute <= endMinute"),
    ("swift", SCHEDULE_SWIFT, "start boundary exclusive not inclusive",
     "startMinute <= minute && minute < endMinute",
     "startMinute < minute && minute < endMinute"),
    ("swift", SCHEDULE_SWIFT, "midnight crossing: drop yesterday's tail",
     "return startedToday || startedYesterday", "return startedToday"),
    ("swift", SCHEDULE_SWIFT, "week wrap: today - 1 without modulo",
     "let yesterday = (today + 6) % 7", "let yesterday = today - 1"),
    ("swift", SCHEDULE_SWIFT, "precedence: first match not strictest",
     ".max() ?? .allow", ".first ?? .allow"),
    ("swift", SCHEDULE_SWIFT, "countdown horizon halved",
     "horizonMinutes: Int = 2 * TimeOfDay.minutesPerDay",
     "horizonMinutes: Int = TimeOfDay.minutesPerDay"),
    ("swift", SCHEDULE_SWIFT, "countdown scan starts a minute late",
     "for offset in 1...horizonMinutes", "for offset in 2...horizonMinutes"),

    ("swift", SCHEDULE_SWIFT, "client scoping ignored",
     ".filter { $0.applies(to: clientKey) }", ".filter { _ in true }"),
    # The headline parity hazard: Foundation counts 1=Sunday, the policy files
    # count 0=Monday. Both plausible wrong conversions must be caught.
    ("swift", WEEKDAY_SWIFT, "weekday conversion off by one",
     "(weekday + 5) % 7", "(weekday + 6) % 7"),
    ("swift", WEEKDAY_SWIFT, "weekday conversion left as Foundation's",
     "(weekday + 5) % 7", "weekday % 7"),
    # The timezone cases were added because every earlier fixture was UTC,
    # so these two mutations are what prove that gap is now closed.
    ("python", POLICY_PY, "policy timezone ignored, everything read as UTC",
     "        return zoneinfo.ZoneInfo(name)", "        return fixed_timezone.utc"),
    ("swift", SCHEDULE_SWIFT, "policy timezone ignored, everything read as UTC",
     "TimeZone(identifier: timezone)", 'TimeZone(identifier: "UTC")'),

    ("swift", MODE_SWIFT, "mode strictness flattened",
     "Mode.allCases.firstIndex(of: self) ?? 0", "0"),

    # --- below, mostly one layer at a time ----------------------------------
    #
    # Entries marked "full" are checked against the whole suite, not just the
    # conformance tests. The first two were real defects found by writing this list, not
    # hypotheticals: neither property was pinned by any test until they were.
    ("python", LOCK_PY, "lock: the ledger no longer floors the count", """        if self.log is None:
            return state""", """        if True:
            return state""", "full"),
    ("swift", LOCK_KEEPER_SWIFT, "lock: the ledger no longer floors the count",
     "guard recorded > state.emergenciesUsed else { return state }",
     "guard false else { return state }", "full"),
    ("python", LOCK_PY, "lock: transitions stop serializing",
     "            fcntl.flock(handle, fcntl.LOCK_EX)", "            pass", "full"),
    # `guard true else` means flock is never called at all. An earlier version
    # of this mutation passed LOCK_NB instead, which still TAKES a free lock —
    # so it changed nothing and survived. A mutation has to actually remove the
    # property it claims to remove.
    ("swift", LOCK_STORE_SWIFT, "lock: transitions stop serializing",
     "guard flock(descriptor, LOCK_EX) == 0 else {", "guard true else {", "full"),
    ("swift", LOCK_STORE_SWIFT, "lock: an unchanged transaction rewrites the file",
     "if next != current { try save(next) }", "try save(next)", "full"),

    # A reboot used to be detected only as "uptime went backwards", which
    # misses every reboot where the new boot's uptime is already past the old
    # reading -- so an unlock survived a power-cycle. Found by an independent
    # safety audit; both layers failed the new fixtures before the fix.
    ("python", LOCK_PY, "lock: a change of boot is not treated as a reboot",
     "    if baseline_boot is None or baseline_boot != instant.boot:",
     "    if baseline_boot is None:"),
    ("swift", LOCK_SWIFT, "lock: a change of boot is not treated as a reboot",
     "guard let baselineBoot, baselineBoot == instant.boot else { return true }",
     "guard baselineBoot != nil else { return true }"),
    # The trial is the first-install safety net. It used to leave the daemon's
    # plist, so a reboot after expiry blocked again with nothing to undo it.
    ("swift", TRIAL_TEMPLATE, "trial: the daemon's plist survives expiry",
     "/bin/rm -f __PLIST__ __WATCHDOG_PLIST__", "/bin/rm -f __WATCHDOG_PLIST__", "full"),

    # The Mac's doctor could report all-ok while nothing followed the schedule:
    # the watchdog check passed on its plist FILE, and nothing compared the
    # live rules with the schedule. Found by an independent safety audit.
    ("swift", AGENT_SWIFT, "doctor: a watchdog launchd is not running passes",
     "        guard loaded else {", "        guard loaded || true else {", "full"),
    ("swift", AGENT_SWIFT, "doctor: a missing scheduled block is not noticed",
     "        case (true, true), (false, false):", "        case (true, true), (false, false), (true, false):", "full"),

    # The latest expressible end used to be 23:59, and windows exclude their
    # end minute -- so "the whole day" left 23:59-00:00 open every night, on
    # the advice of the tool's own error message.
    ("python", POLICY_PY, "policy: 24:00 is not accepted as an end",
     "    if text == END_OF_DAY:", "    if False:"),
    ("swift", TIME_SWIFT, "policy: 24:00 is not accepted as an end",
     "        if text == endOfDay {", "        if false {"),

    # Choosing the moment (--at) on a command that acts is an unlock with
    # extra steps. The guard lived untested in the CLI until it moved into
    # CommandFlags; this is its first negative control.
    ("swift", FLAGS_SWIFT, "flags: --at is accepted by unlock",
     '"--at": ["status", "rules"],', '"--at": ["status", "rules", "unlock"],', "full"),

    # Re-running the installer with a looser policy during a block was an
    # unlock with no wait and no record; the uninstaller already refused it.
    ("swift", INSTALL_SH, "install: a loosening during a block goes through",
     "            elif [[ $FORCE -eq 0 ]]; then\n                echo \"\" >&2\n                echo \"REFUSING",
     "            elif false; then\n                echo \"\" >&2\n                echo \"REFUSING",
     "full"),
    ("swift", INSTALL_SH, "install: a trial during a block goes through",
     'if [[ $CHANGES_POLICY -eq 1 || $CHANGES_CLIENT -eq 1 || "$TRIAL_MINUTES" != 0 ]]; then',
     'if [[ $CHANGES_POLICY -eq 1 || $CHANGES_CLIENT -eq 1 ]]; then',
     "full"),

    # Any page the owner visits could submit a hidden form to the box and
    # spend a lifetime emergency unlock: the page had no cross-site check.
    ("python", UI_PY, "ui: a form from another site is obeyed",
     "            if self._cross_site():", "            if False:", "full"),

    # From the adversarial review of 2026-12-10.
    ("python", AUDIT_PY, "ledger: lines split by splitlines() again",
     "                for number, raw in enumerate(handle, 1):",
     "                for number, raw in enumerate([line.encode() for line in "
     "handle.read().decode('utf-8', 'replace').splitlines()], 1):", "full"),
    # Aimed at the real fix. An earlier version of this mutation removed a
    # line that stripped a trailing \r, and survived: \r is JSON whitespace,
    # so that line was dead code. The mutation tool found it.
    ("swift", LOCK_STORE_SWIFT, "ledger: a CRLF file reads as no lines",
     "        return data.split(separator: 0x0A).compactMap { slice in",
     "        return String(decoding: data, as: UTF8.self).split(separator: \"\\n\")"
     ".map { Data($0.utf8) }.compactMap { slice in", "full"),
    ("swift", AGENT_SWIFT, "doctor: a daemon that is not running passes",
     "        guard running else {", "        guard running || true else {", "full"),
    ("python", MAIN_PY, "box: a damaged policy stops the daemon and reads as no block",
     "        last_good = last_good_path(policy_path)\n        if not last_good.exists():\n            raise",
     "        last_good = last_good_path(policy_path)\n        if True:\n            raise", "full"),
    ("swift", LOCK_STORE_SWIFT, "lock: a damaged file blocks every unlock action",
     "        let current = (try? load()) ?? LockState()", "        let current = try load()", "full"),

    # (A time with a trailing newline is now refused by the control-character
    # rule before the time pattern sees it, so relaxing \Z to $ is an
    # equivalent mutant; "control characters are accepted" pins it instead.)
    ("swift", TIME_SWIFT, "policy: a time with a sign is accepted",
     "        guard parts.count == 2, digitsOnly,", "        guard parts.count == 2,"),

    # A client with no mac is matched in one IP family only, and devices use
    # IPv6 by themselves: the box let an IPv4-only client's IPv6 traffic pass,
    # and nothing said so.
    ("python", POLICY_PY, "policy: a one-family client is reported as covered",
     "        missing = {4, 6} - families\n        return min(missing) if missing else None",
     "        return None", "full"),
    ("swift", POLICY_SWIFT, "policy: a one-family client is reported as covered",
     "        let missing = Set([4, 6]).subtracting(selectors.compactMap(\\.family))\n        return missing.min()",
     "        return nil", "full"),

    # Policy typos that used to validate as OK while weakening the block
    # (second newcomer review): a /0 exemption, an unknown key meaning the
    # default, an abbreviation meaning a fixed offset.
    ("python", POLICY_PY, "policy: an exemption of everything is accepted",
     "    if network.prefixlen < widest:", "    if False:"),
    ("swift", POLICY_SWIFT, "policy: an exemption of everything is accepted",
     "if let widest = widestPrefix[family], prefix < widest {",
     "if let widest = widestPrefix[family], prefix < widest && false {"),
    ("python", POLICY_PY, "policy: unknown keys are ignored",
     "        if key.startswith(\"_\") or key in known:", "        if True:"),
    ("swift", POLICY_SWIFT, "policy: unknown keys are ignored",
     "for key in raw.keys.sorted() where !key.hasPrefix(\"_\") && !known.contains(key) {",
     "for key in raw.keys.sorted() where false {"),

    # The two layers' validate once warned about different things.
    ("python", POLICY_PY, "policy: an omitted timezone goes unmentioned",
     "    if not timezone_given:", "    if False:"),
    ("swift", PARSING_SWIFT, "policy: an omitted timezone goes unmentioned",
     "        if !timezoneGiven {", "        if false {"),
    ("python", POLICY_PY, "policy: a soft window that blocks nothing goes unmentioned",
     "            if window.mode is Mode.SOFT:", "            if False:"),
    ("swift", PARSING_SWIFT, "policy: a soft window that blocks nothing goes unmentioned",
     "for window in policy.windows where window.mode == .soft {",
     "for window in policy.windows where false {"),

    # Checkpoint 7: parsers must be total, and agree (parser_fuzz.py runs
    # the policies; these show its rules are load-bearing).
    ("python", POLICY_PY, "policy: a zone-indexed address reaches nft",
     '    if "%" in text:', "    if False:"),
    ("swift", POLICY_SWIFT, "policy: a zone-indexed address reaches pf",
     'guard parts.count <= 2, !text.contains("%") else {', "guard parts.count <= 2 else {"),
    ("python", POLICY_PY, "policy: a fixed-offset zone outside the tz areas is accepted",
     '    if name.split("/")[0] not in TIMEZONE_AREAS or "/" not in name:',
     '    if "/" not in name:'),
    ("swift", PARSING_SWIFT, "policy: a fixed-offset zone outside the tz areas is accepted",
     'let isAreaLocation = timezone.contains("/") && timezoneAreas.contains(area)',
     'let isAreaLocation = timezone.contains("/")'),
    # The old behaviour exactly: null read as "missing", so the default.
    # (Merely skipping the check is no mutant: null then fails the type check
    # and is still refused.)
    ("swift", POLICY_SWIFT, "policy: null silently means the default",
     "        if found is NSNull {\n            throw PolicyError(",
     "        if found is NSNull {\n            return nil\n            throw PolicyError("),
    ("python", MAIN_PY, "fallback: the note claims a refused last-good copy is enforced",
     "        load(last_good)\n    except PolicyError as exc:\n        print(\n            f\"WARNING",
     "        pass\n    except PolicyError as exc:\n        print(\n            f\"WARNING", "full"),

    ("python", UI_PY, "status page: DNS rebinding can spend an emergency",
     "            return host is not None and not names_this_box(host)",
     "            return False", "full"),
    ("python", MAIN_PY, "unlock: a foreign policy sets the cost of an unlock",
     "    if not files.same_file(args.policy, DEFAULT_POLICY_PATH):",
     "    if False:", "full"),
    ("swift", FLAGS_SWIFT, "unlock: a foreign policy sets the cost of an unlock",
     "if !sameFile(policyPath, InstallPaths.policy) {", "if false {", "full"),

    ("swift", PFRULESET_SWIFT, "gates: a flushed live anchor hides the block",
     "let otherwise = decided ?? (persisted.map(blocks) ?? false)",
     "let otherwise = decided ?? false", "full"),

    ("swift", AGENT_SWIFT, "watchdog: a frozen daemon with a pid counts as working",
     "        return age > -60 && age < staleAfterSeconds", "        return true", "full"),
    ("swift", AGENT_SWIFT, "watchdog: a future-dated heartbeat counts as fresh",
     "        return age > -60 && age < staleAfterSeconds", "        return age < staleAfterSeconds",
     "full"),
    ("python", POLICY_PY, "policy: a range exemption goes unmentioned",
     '        if "/" in network.value:\n            found.append(f"exempt_destinations',
     '        if False:\n            found.append(f"exempt_destinations'),
    ("swift", PARSING_SWIFT, "policy: a range exemption goes unmentioned",
     'where network.value.contains("/") {', "where false {"),
    ("python", MAIN_PY, "gates: a deleted table hides the block",
     "    blocking = bool(decided) or \" drop\" in live",
     "    blocking = \" drop\" in live", "full"),

    ("python", AUDIT_PY, "ledger: one unconvertible line stops every unlock",
     "    except (ValueError, RecursionError):\n        logger.warning(\"skipping unreadable audit line",
     "    except json.JSONDecodeError:\n        logger.warning(\"skipping unreadable audit line",
     "full"),

    # From the fourth review of the box (2026-12-15): ways the status page,
    # which runs inside the enforcing daemon, could be used to take it down
    # or to get an unlock cheaper. One block, prefixed "box review 4:".
    ("python", UI_PY, "box review 4: the request deadline is per read again",
     "        remaining = deadline - time.monotonic()",
     "        remaining = 10", "full"),
    ("python", UI_PY, "box review 4: request headers are buffered without limit",
     "        if len(received) > limit:\n            raise HeadTooLarge",
     "        if False:\n            raise HeadTooLarge", "full"),
    ("python", UI_PY, "box review 4: one address can take every slot",
     "            if self._held[address] >= self._max_per_client:\n                return False",
     "            if False:\n                return False", "full"),
    ("python", UI_PY, "box review 4: page actions are not paced",
     "                if wait > 0:\n                    return wait",
     "                if False:\n                    return wait", "full"),
    ("python", UI_PY, "box review 4: a rebound page can read the status",
     "            if self._foreign_host():\n                self._refuse_foreign()\n"
     "                return\n            route",
     "            route", "full"),
    ("python", UI_PY, "box review 4: the schedule is worked out on every load",
     "        if entry is not None and entry[0] == minute and entry[1] == policy:",
     "        if False:", "full"),
    ("python", LOCK_PY, "box review 4: a wait can be served before its block starts",
     "    if restricted is not None and not covers_a_block(scope, restricted):",
     "    if False:", "full"),
    ("python", LOCK_PY, "box review 4: a pending request outlives its block",
     "    if pending is None or covers_a_block(pending.scope, restricted):",
     "    if True:", "full"),
    ("python", MAIN_PY, "box review 4: the installed lock does not know the schedule",
     "        restricted_at=functools.partial(schedule.restricted_now, policy),",
     "        restricted_at=None,", "full"),
    ("python", AUDIT_PY, "box review 4: the ledger is read whole to count it",
     "                for number, raw in enumerate(handle, 1):",
     "                for number, raw in enumerate(handle.read().split(b'\\n'), 1):", "full"),
    ("python", AUDIT_PY, "box review 4: a cached count hides a new emergency",
     "        counts += added\n", "", "full"),
    ("python", AUDIT_PY, "B9: every count reads the whole ledger again",
     "                start, counts = self._counted_to, Counter(self._counts)",
     "                start, counts = 0, Counter()", "full"),
    ("python", AUDIT_PY, "B9: a shorter ledger is counted from where the longer one ended",
     "            if self._counted_file == identity and size >= self._counted_to:",
     "            if self._counted_file == identity:", "full"),
    ("python", AUDIT_PY, "B9: a line still being written is not counted",
     "        return counts[kind] + (1 if partial == kind else 0)", "        return counts[kind]", "full"),
    ("python", ROOT / "box/tidegate/files.py",
     "box review 4: an atomic write removes another writer's temp file",
     "    descriptor = os.open(temp, flags, mode)\n    try:\n",
     "    try:\n        descriptor = os.open(temp, flags, mode)\n", "full"),
    ("python", ROOT / "box/ops/tidegate.init", "box review 4: procd gives up after five deaths",
     "    procd_set_param respawn 3600 5 0", "    procd_set_param respawn", "full"),

    # Strictness: the install gates let a tightening through during a block
    # on this answer, so a wrong "stricter" is an unrecorded unlock.
    ("python", STRICT_PY, "strictness: a shorter window counts as stricter",
     "            if now < was:", "            if False:"),
    ("swift", STRICT_SWIFT, "strictness: a shorter window counts as stricter",
     "                if now < was {", "                if false {"),
    ("python", STRICT_PY, "strictness: a new exemption counts as stricter",
     "        covered = any(", "        covered = True or any("),
    ("swift", STRICT_SWIFT, "strictness: a new exemption counts as stricter",
     "let covered = old.exemptDestinations.contains { contains($0, candidate) }",
     "let covered = true"),
    ("python", STRICT_PY, "strictness: a shorter unlock delay counts as stricter",
     '("unlock_delay_minutes", "falls", lambda o, n: n < o),',
     '("unlock_delay_minutes", "falls", lambda o, n: False),'),
    ("swift", STRICT_SWIFT, "strictness: a shorter unlock delay counts as stricter",
     "let cheaper = row.cheaperWhenLower ? now < was : now > was",
     "let cheaper = row.cheaperWhenLower ? false : now > was"),
    ("python", STRICT_PY, "strictness: a new timezone counts as stricter",
     "    if new.timezone != old.timezone:\n        # Even", "    if False:\n        # Even"),
    ("swift", STRICT_SWIFT, "strictness: a new timezone counts as stricter",
     "        if !sameZone {", "        if false {"),
    ("swift", INSTALL_SH, "install: a loosening during a block passes as a tightening",
     '    elif ! LOOSER="$("$BINARY_SOURCE" compare', '    elif false && ! LOOSER="$("$BINARY_SOURCE" compare',
     "full"),

    # Third adversarial review: policy text must never become config.
    ("python", POLICY_PY, "policy: any client key is accepted",
     "    return (0 < len(key) <= MAX_KEY_LENGTH", "    return True or (0 < len(key) <= MAX_KEY_LENGTH"),
    ("swift", PARSING_SWIFT, "policy: any client key is accepted",
     "return first.isASCII && (first.isLetter || first.isNumber) && key.allSatisfy(allowed.contains)",
     "return true"),
    ("python", POLICY_PY, "policy: any domain is accepted",
     "    return len(text) <= 253 and all(", "    return True or all("),
    ("swift", PARSING_SWIFT, "policy: any domain is accepted",
     "return text.count <= 253 && labels.allSatisfy { label in",
     "return true || labels.allSatisfy { label in"),
    ("python", POLICY_PY, "policy: control characters are accepted",
     "    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in value):", "    if False:"),
    ("swift", PARSING_SWIFT, "policy: control characters are accepted",
     "if text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {",
     "if false {"),
    ("python", POLICY_PY, "policy: a lone surrogate is accepted",
     '            raise PolicyError("the policy contains text that is not valid Unicode "',
     '            return\n            raise PolicyError("the policy contains text that is not valid Unicode "',
     "full"),
    ("python", ENFORCER_PY, "enforcer: a rule-building error loads nothing",
     "        except Exception as exc:\n            return self._fail_closed(moment, frozenset(), frozenset(),",
     "        except ZeroDivisionError as exc:\n            return self._fail_closed(moment, frozenset(), frozenset(),",
     "full"),
    ("python", ENFORCER_PY, "enforcer: an unexpected nft error loads nothing",
     "        # went past this, so neither the rules nor the fallback were loaded.\n        except Exception as exc:",
     "        # went past this, so neither the rules nor the fallback were loaded.\n        except EnforcementError as exc:",
     "full"),
    ("python", RULESET_PY, "rules: an unsafe key is written into nft",
     "        if unsafe:\n            raise EnforcementError(f\"refusing to write unsafe client keys",
     "        if False:\n            raise EnforcementError(f\"refusing to write unsafe client keys",
     "full"),
    ("python", DNS_PY, "dns: an unsafe domain is written into dnsmasq",
     "    if unsafe:\n        raise EnforcementError(f\"refusing to write unsafe domains",
     "    if False:\n        raise EnforcementError(f\"refusing to write unsafe domains",
     "full"),

    # Third adversarial review: the installed state, reached sideways.
    ("python", MAIN_PY, "installed state: --audit-log /dev/null skips the ledger",
     "    if not files.same_file(paths.audit_log, audit.DEFAULT_PATH):", "    if False:", "full"),
    ("python", MAIN_PY, "installed state: a policy edited under the scheduler is used",
     "            and DEFAULT_POLICY_PATH.read_bytes() != last_good.read_bytes():",
     "            and False:", "full"),
    ("python", MAIN_PY, "installed state: serve may use another policy",
     'or args.command == "serve" or (', "or False or (", "full"),
    ("python", MAIN_PY, "policy: a loosening loaded by hand leaves no record",
     '        if looser:\n            logging.warning("POLICY LOOSENED',
     '        if False:\n            logging.warning("POLICY LOOSENED', "full"),
    ("swift", FLAGS_SWIFT, "installed state: --ledger /dev/null skips the ledger",
     "if !sameFile(ledgerPath, InstallPaths.ledger) {", "if false {", "full"),
    ("swift", FLAGS_SWIFT, "installed state: a firmlink spelling is another file",
     "    private static func identity(_ path: String) -> String {\n",
     "    private static func identity(_ path: String) -> String {\n        return resolved(path)\n",
     "full"),
    ("swift", FLAGS_SWIFT, "installed state: a policy edited under the daemon is used",
     "guard let inForce, installed != inForce else { return nil }", "guard false else { return nil }",
     "full"),
    ("swift", FLAGS_SWIFT, "installed state: another client's rules may be committed",
     "guard let installed, let given, given != installed else { return nil }",
     "guard false else { return nil }", "full"),
    ("swift", PFRULESET_SWIFT, "gates: a stale anchor file outranks the schedule",
     "let otherwise = decided ?? (persisted.map(blocks) ?? false)",
     "let otherwise = persisted.map(blocks) ?? false", "full"),
    ("swift", INSTALL_SH, "install: a client change during a block goes through",
     'if [[ -n "$INSTALLED_CLIENT" && "$INSTALLED_CLIENT" != "$CLIENT" ]]; then',
     "if false; then", "full"),
    ("swift", INSTALL_SH, "install: deleting the installed policy opens the gate",
     '   && [[ -f "$POLICY" || -f "$PLIST" ]]; then', '   && [[ -f "$POLICY" ]]; then', "full"),
    ("swift", FLAGS_SWIFT, "installed state: a committed apply skips the client and edit checks",
     "        commit && followsPolicyInForce.contains(command)",
     "        false && followsPolicyInForce.contains(command)", "full"),
    # Run by the Python suite: its test reads the Swift file.
    ("python", RELEASE_SWIFT, "release: the layers name different versions",
     '    public static let version = "', '    public static let version = "9.', "full"),
    ("python", MAIN_PY, "box: a forced change past a damaged policy goes unrecorded",
     '    if args.command == "record-forced":\n        return\n', "", "full"),
    ("python", ENFORCER_PY, "box: failing closed is recorded on every tick",
     "        if self._applied_text != panic_text:\n            self._record(",
     "        if True:\n            self._record(", "full"),
    ("python", ENFORCER_PY, "box: failing closed is never recorded",
     "        if self._applied_text != panic_text:\n            self._record(",
     "        if False:\n            self._record(", "full"),
    ("swift", AGENT_SWIFT, "mac: failing closed is recorded on every tick",
     "        guard !wasAlready else { return }", "        guard true else { return }", "full"),
    ("swift", AGENT_SWIFT, "mac: failing closed is never recorded",
     "        guard !wasAlready else { return }", "        return", "full"),
    ("swift", PFCONF_SWIFT, "pf.conf: a load line in a comment counts as loading",
     '        activeLines(text).contains { $0.hasPrefix("load " + anchorLine) }',
     '        activeLines(text).contains { $0.contains("load " + anchorLine) }', "full"),
    ("swift", CLI_SWIFT, "cli: a committed change with another policy goes through",
     "        try refuseUnsafeInvocation(command, options)\n", "", "full"),
    ("swift", DAEMON_SWIFT, "cli: run starts without saying whether it enforces",
     'guard options.commit != options.dryRun else {\n        throw Failure(\n            "run needs',
     'guard true else {\n        throw Failure(\n            "run needs', "full"),
    ("swift", PFCTL_SWIFT, "apply: rules are loaded before they are written down",
     "        try persist(ruleset)\n        try load(ruleset)",
     "        try load(ruleset)\n        try persist(ruleset)", "full"),
    ("swift", UNINSTALL_SH, "uninstall: an unreadable block is lifted unrecorded, as root",
     'if [[ "$LIVE_BLOCK" == unknown && $COMMIT -eq 1 ]]; then', "if false; then", "full"),
    ("swift", UNINSTALL_SH, "uninstall: a block in force is lifted without --force",
     "        if [[ $FORCE -eq 0 ]]; then", "        if false; then", "full"),
    ("swift", UNINSTALL_SH, "uninstall: sets a key it never checks is present",
     "           LOCK_STATE SERVICE_STATUS QUICK_PAUSE APP_REQUIREMENT UNINSTALLER; do",
     "           SERVICE_STATUS QUICK_PAUSE APP_REQUIREMENT UNINSTALLER; do", "full"),
    ("swift", AGENT_SWIFT, "quick pause weakens an existing scheduled block",
     "        let quickPauseAddsBlock = quickPause && decision.mode < .blockAll",
     "        let quickPauseAddsBlock = quickPause", "full"),
    ("swift", QUICK_PAUSE_SWIFT, "a named pipe as the request freezes the root daemon",
     "O_RDONLY | O_NOFOLLOW | O_NONBLOCK", "O_RDONLY | O_NOFOLLOW", "full"),
    ("swift", QUICK_PAUSE_SWIFT, "a hard link points root at another file",
     "info.st_nlink == 1 else {", "true else {", "full"),
    ("swift", QUICK_PAUSE_SWIFT, "a dry run tells the menu the pause is verified",
     "applied.map { $0.committed && $0.ok }", "applied.map { $0.ok }", "full"),
    ("swift", QUICK_PAUSE_SWIFT, "a menu click no longer wakes the daemon",
     "        notify_post(notificationName)", "        _ = notificationName", "full"),
    ("swift", GATE_SWIFT, "gate: the app left in front counts as in use after you walk away",
     "        if context.presence == .present, app.signer.isVouched,\n",
     "        if app.signer.isVouched,\n", "full"),
    ("swift", GATE_SWIFT, "gate: unsigned code earns background access by being opened once",
     "        guard frontmost.isVouched else { return }", "", "full"),
    # (Incoming connections are pf's alone: "gate: connections from the
    # internet are let in by pf", below. Gate.decide no longer sees them.)
    ("swift", GATE_CONTROLLER_SWIFT, "gate: unknown idle time opens the gate",
     "            idleSeconds: idle ?? .infinity,\n            attention:",
     "            idleSeconds: idle ?? 0,\n            attention:", "full"),
    ("swift", PFRULESET_SWIFT, "gate: connections from the internet are let in by pf",
     '                "block drop in log quick all",\n', "", "full"),
    ("swift", PFRULESET_SWIFT, "gate: closing cuts open downloads and calls",
     '"pass out log quick from any to <\\(gateTable)> keep state"',
     '"pass out log quick from any to <\\(gateTable)> no state"', "full"),
    ("swift", CONTROL_SWIFT, "control: another user's session may drive the gate",
     "        guard let user = consoleUser(), connection.effectiveUserIdentifier == user else { return false }",
     "        guard consoleUser() != nil else { return false }", "full"),
    ("swift", CONTROL_SWIFT, "control: with no pinned app, any caller is accepted",
     '        listener.setConnectionCodeSigningRequirement(requirement ?? ControlChannel.refuseEveryone)',
     '        if let requirement { listener.setConnectionCodeSigningRequirement(requirement) }', "full"),
    ("swift", AWAY_SWIFT, "away: an unsigned parent vouches for its child",
     "            guard let ancestorSigner = signer(ancestor), ancestorSigner.isVouched else { return false }",
     "            guard let ancestorSigner = signer(ancestor) else { return false }", "full"),
    ("swift", AWAY_SWIFT, "away: a flood of blocked packets costs a scan each",
     "        guard !fresh.isEmpty, takeScanSlot(now) else { return [] }",
     "        guard !fresh.isEmpty else { return [] }", "full"),
    ("swift", CODE_IDENTITY_SWIFT, "pin: a bundle edited after signing is pinned anyway",
     "            throw PfctlError(\"\\(path) fails its signature check (\\(validity)): modified since it was signed?\")",
     "            return \"cdhash H\\\"0000000000000000000000000000000000000000\\\"\"", "full"),
    ("swift", PFRULESET_SWIFT, "local rules pass only connection openers, so localhost replies drop",
     '        "pass out quick \\(match) no state"', '        "pass out quick \\(match)"', "full"),

    # --- the daily traffic report ---------------------------------------------
    #
    # The report reads pf's log, which now carries passes as well as drops.
    # Mistaking one for the other would let the away gate act on traffic that
    # already got through, or another anchor's drops.
    ("swift", PFLOG_SWIFT, "pflog: a passed connection is taken for a blocked attempt",
     "        action == .drop ? newConnectionOut : nil",
     "        newConnectionOut", "full"),
    ("swift", PFLOG_SWIFT, "pflog: another anchor's drops are ours to undo",
     "        guard direction == .outbound, opensConnection, ruleset == PfRuleset.anchor else { return nil }",
     "        guard direction == .outbound, opensConnection else { return nil }", "full"),
    ("swift", PFLOG_SWIFT, "pflog: an unrecognised header layout is trusted",
     "        guard bytes.count > 64, Int(bytes[0]) == pflogHeaderLength,",
     "        guard bytes.count > 64,", "full"),
    ("swift", PFRULESET_SWIFT, "gate: lookups to any resolver while open (DNS tunnel)",
     '                "block drop out log quick proto { tcp, udp } from any to any port 53",\n', "", "full"),
    ("swift", PFRULESET_SWIFT, "gate: refused incoming connections go unrecorded",
     '                "block drop in log quick all",', '                "block drop in quick all",', "full"),
    ("swift", AUDIT_REPORT_SWIFT, "report: unsigned software nobody started is only for information",
     "                level: program.startedByUser ? .forInformation : .worthALook,",
     "                level: .forInformation,", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "report: hidden folders are not odd places to run from",
     '        return path.split(separator: "/").dropLast().contains { $0.hasPrefix(".") }',
     "        return false", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "report: a program's name can start new lines",
     "            if category == .control || category == .format",
     "            if category == .format", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "report: any Apple program may look names up itself",
     '            if program.kind == .apple && program.signedBy == "com.apple.mDNSResponder" { return nil }',
     "            if program.kind == .apple { return nil }", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "report: port scans go unnoticed",
     "            guard ports.count >= scanThreshold else { return nil }",
     "            guard ports.count >= 1000 else { return nil }", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "report: delivered again every minute",
     "        if let lastDelivered, lastDelivered >= day, lastDelivered < today { return nil }\n", "", "full"),
    ("swift", TRAFFIC_SWIFT, "report: any text names a day (path traversal)",
     "\n            && digits.allSatisfy { $0.allSatisfy { $0.isASCII && $0.isNumber } }", "", "full"),
    ("swift", CONTROL_SWIFT, "report: the control channel passes any day on",
     '        guard AuditReport.isDayName(day) else { return reply(nil, "Not a day: \\(day)") }\n', "", "full"),
    ("swift", TRAFFIC_SWIFT, "report: a sleeping Mac counts as time on",
     "            if elapsed > 0, elapsed < Self.longestTick {", "            if elapsed > 0 {", "full"),
    ("swift", TRAFFIC_SWIFT, "report: the browsing history is world-readable",
     "            try AtomicFile.write(text, to: Self.path(day: day.day, directory: directory), mode: 0o600)",
     "            try AtomicFile.write(text, to: Self.path(day: day.day, directory: directory), mode: 0o644)", "full"),
    ("swift", TRAFFIC_SWIFT, "report: a flood grows the queue without bound",
     "        if pending.count < Self.capacity {", "        if true {", "full"),
    ("swift", TRAFFIC_SWIFT, "report: every logged packet counts as a connection",
     "        guard record.opensConnection else { return }\n", "", "full"),

    # --- strict mode (closed even while you are here) -------------------------
    ("swift", GATE_CONTROLLER_SWIFT, "strict: the gate opens while you are here anyway",
     "        let openForYou = next.presence == .present && !next.strict",
     "        let openForYou = next.presence == .present", "full"),
    ("swift", GATE_SETTINGS_SWIFT, "strict: a settings file from before it reads as damaged",
     "try keys.decodeIfPresent(Bool.self, forKey: .strictWhilePresent) ?? false",
     "try keys.decode(Bool.self, forKey: .strictWhilePresent)", "full"),
    ("swift", AWAY_SWIFT, "strict: helpers are judged as themselves, so Safari waits",
     "        return Parties(app: app, process: process)", "        return Parties(process)", "full"),
    ("swift", AWAY_SWIFT, "strict: a helper of a vanished app inherits nothing but is trusted",
     "        guard let owner = responsible(pid), owner != pid, owner > 1,",
     "        guard let owner = responsible(pid),", "full"),
    ("swift", CONTROL_SWIFT, "strict: a stale app in front keeps its servers opening",
     "        guard let latestFrontmost, now.secondsForExpiry(since: latestFrontmost.at) < UserState.staleAfterSeconds",
     "        guard let latestFrontmost", "full"),

    # --- the 2026-12-15 security review -----------------------------------------
    #
    # Each was found by an independent reviewer and confirmed before fixing.
    ("swift", PFRULESET_SWIFT, "review: a trusted network opens everything (rule without direction)",
     '            "pass in quick from <\\(lanTable)> no state",', '            "pass quick from <\\(lanTable)> no state",', "full"),
    ("swift", PFRULESET_SWIFT, "review: DHCP to any server is a tunnel",
     "to { 255.255.255.255, \\(dhcpServers) } port 67 no state", "to any port 67 no state", "full"),
    ("swift", PFRULESET_SWIFT, "review: link-local neighbours may connect in",
     '            "pass out quick inet6 to fe80::/10 keep state",',
     '            "pass quick inet6 from fe80::/10 to any no state",', "full"),
    ("swift", SOCKETS_SWIFT, "review: a socket bound to anywhere vouches for any packet",
     "                && entry.remoteAddress == remoteAddress && entry.remotePort == remotePort",
     "                && (entry.remoteAddress == nil || entry.remoteAddress == remoteAddress)", "full"),
    ("swift", SOCKETS_SWIFT, "review: a shared port names one of its holders",
     "        return pids.count == 1 ? pids.first : nil", "        return pids.first", "full"),
    ("swift", SELFTEST_SWIFT, "E3: selftest holds no lease, so a tick lifts its block",
     "            try? SelfTestLease.take(until: Date().addingTimeInterval(SelfTestLease.testSeconds), path: leasePath)",
     "            _ = leasePath", "full"),
    ("swift", SELFTEST_SWIFT, "E3: any lease is honoured, however far ahead",
     "        return left > 0 && left <= maximumSeconds", "        return left > 0", "full"),
    ("swift", AGENT_SWIFT, "E4: a replaced anchor goes unnoticed",
     "        } else if anchorWasReplaced(written: written, live: live) {", "        } else if false {", "full"),
    ("swift", AGENT_SWIFT, "E4: the same replaced listing floods the ledger",
     "        return seen.insert(value).inserted", "        seen.insert(value); return true", "full"),
    ("swift", GATE_CONTROLLER_SWIFT, "G18: silent audio keeps the gate open without the menu",
     "        let attended = report != nil && cachedAttention", "        let attended = cachedAttention", "full"),
    ("swift", DIAGNOSTICS_SWIFT, "M8: notifications turned off go unmentioned",
     "        if let notifications = notificationsCheck(inputs.notifications) { checks.append(notifications) }\n",
     "", "full"),
    ("swift", DIAGNOSTICS_SWIFT, "M8: a report from the future proves the service alive",
     "        guard age <= MenuState.staleAfter, age >= -MenuState.staleAfter else {",
     "        guard age <= MenuState.staleAfter else {", "full"),
    ("swift", DIAGNOSTICS_SWIFT, "M8: an unconfirmed gate reads as working",
     "        case .gate where status.verified:", "        case .gate where status.verified || true:", "full"),
    ("swift", DIAGNOSTICS_SWIFT, "M8: checks go on after the service went quiet",
     "        guard service.result == .good, let status = inputs.status else { return checks }",
     "        guard let status = inputs.status else { return checks }", "full"),
    ("swift", MENU_STATE_SWIFT, "M8: an open-ended pause is announced as ending",
     "        guard case .quickPause(let endsAt) = previous, endsAt != nil else { return false }",
     "        guard case .quickPause = previous else { return false }", "full"),
    ("swift", TRAFFIC_SWIFT, "A9: a general tool's runner is never recorded",
     "            label.runBy = runBy(pid: pid)\n", "", "full"),
    ("swift", TRAFFIC_SWIFT, "A9: code passed with -lc is recorded as a script",
     "            if isShortOptions && argument.dropFirst().contains(where: { $0 == \"c\" || $0 == \"e\" }) {",
     "            if isShortOptions && argument == \"-c\" {", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "A10: a refused tool is said to have connected",
     "            let what = reached.isEmpty", "            let what = rows.isEmpty", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "A9: Xcode's python3 is not a general tool",
     "            || (path.hasPrefix(\"/Applications/Xcode\") && path.contains(\".app/Contents/Developer/\"))",
     "", "full"),
    ("swift", SOCKETS_SWIFT, "A9: the environment is read as arguments",
     "        while arguments.count < argc, index < bytes.count {", "        while index < bytes.count {", "full"),
    ("swift", GATE_SWIFT, "A8: a VPN peer is the internet",
     "            case (100, 64...127): return .sharedAddressSpace", "            case (100, 64...127): return .internet", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "A8: an IPv6 neighbour is the internet",
     "        entry.onLink == true || isLocal(entry.remote)", "        isLocal(entry.remote)", "full"),
    ("swift", TRAFFIC_SWIFT, "A8: a neighbour's /64 is never noticed",
     "            onLink: Destination.sameIPv6Network(record.remoteAddress, record.localAddress) ? true : nil,",
     "            onLink: nil,", "full"),
    ("swift", CLOCK_WATCH_SWIFT, "G19: a clock set back freezes every expiry",
     "        return elapsed < 0 ? .infinity : elapsed", "        return elapsed", "full"),
    ("swift", DAEMON_TICK_SWIFT, "G19: a clock set back means a longer pause",
     "        let sinceDecision = max(0, now.timeIntervalSince(decidedAt))",
     "        let sinceDecision = now.timeIntervalSince(decidedAt)", "full"),
    ("swift", DAEMON_TICK_SWIFT, "G19: a clock set back means a longer sleep",
     "        let elapsed = Int(max(0, now.timeIntervalSince(decidedAt)).rounded(.down))",
     "        let elapsed = Int(now.timeIntervalSince(decidedAt).rounded(.down))", "full"),
    ("swift", LOCK_SWIFT, "E7: a wait can be served before its block starts",
     "        if let restricted, !coversABlock(scope, restricted: restricted) {",
     "        if let restricted, restricted.isEmpty && false {", "full"),
    ("swift", LOCK_SWIFT, "E7: a pending request outlives its block",
     "        guard let pending = state.pending, !coversABlock(pending.scope, restricted: restricted) else {",
     "        guard let pending = state.pending, pending.scope == nil && false else {", "full"),
    ("swift", LOCK_KEEPER_SWIFT, "E7: the keeper never drops a request outside its block",
     "        return Lock.dropRequestOutsideBlock(floored, restricted: restricted)",
     "        return floored", "full"),
    ("swift", LOCK_KEEPER_SWIFT, "E7: the keeper's request ignores the schedule",
     "                restricted: restrictedAt?(instant.wall)", "                restricted: nil", "full"),
    ("swift", CLI_SWIFT, "E7: the installed lock does not know the schedule",
     "        restrictedAt: { policy.restrictedClients(at: $0) }", "        restrictedAt: nil", "full"),
    ("swift", SCHEDULE_SWIFT, "E7: every client counts as blocked at all times",
     "        return Set(clients.keys.filter { effectiveMode(for: $0, at: moment) != .allow })",
     "        return Set(clients.keys)", "full"),
    ("swift", GATE_SETTINGS_SWIFT, "G20: a copied router address is enough to be trusted",
     "        router == current.router && security == current.security",
     "        router == current.router", "full"),
    ("swift", GATE_SETTINGS_SWIFT, "G20: another network's name is ignored",
     "            && (name == nil || name == current.name)", "            && true", "full"),
    ("swift", GATE_SETTINGS_SWIFT, "G20: Wi-Fi of unknown security counts as wired",
     "        guard let security = fields[\"Security\"], !security.isEmpty else { return nil }",
     "        let security = fields[\"Security\"] ?? NetworkFingerprint.wired", "full"),
    ("swift", GATE_SWIFT, "G14: any Apple-signed tool reaches Apple's network",
     "        if flow.destination == .appleNetwork, case .apple = process.signer, process.isSystemService {",
     "        if flow.destination == .appleNetwork, case .apple = process.signer {", "full"),
    ("swift", GATE_SWIFT, "G14: a system service reaches the whole internet",
     "        if flow.destination == .appleNetwork, case .apple = process.signer, process.isSystemService {",
     "        if case .apple = process.signer, process.isSystemService {", "full"),
    ("swift", AWAY_SWIFT, "G14: a path alone makes a system service",
     "        guard case .apple = signer, let path else { return false }",
     "        guard let path else { return false }", "full"),
    ("swift", SOCKETS_SWIFT, "G15: a connection someone else holds a copy of names its holder",
     "        guard !matches.contains(where: \\.shared) else { return nil }\n", "", "full"),
    ("swift", SOCKETS_SWIFT, "G15: the kernel's shared flag is never read",
     "        let shared = info.pfi.fi_status & UInt32(PROC_FP_SHARED) != 0",
     "        let shared = false", "full"),
    ("swift", AWAY_SWIFT, "review: a child of an app is judged as the app",
     "              !ancestry(pid).contains(owner), let app = identify(owner) else {",
     "              let app = identify(owner) else {", "full"),
    ("swift", AWAY_SWIFT, "review: work started after you left counts as yours",
     "            startedByUser = work.contains { startTime($0).map { $0 < awaySince } ?? false }",
     "            startedByUser = true", "full"),
    ("swift", AWAY_SWIFT, "review: a previous run's openings stay open",
     "        lock.lock(); opened = [:]; lock.unlock()\n        load()\n",
     "        lock.lock(); opened = [:]; lock.unlock()\n", "full"),
    ("swift", GATE_CONTROLLER_SWIFT, "review: a locked screen needs the menu app to say so",
     "            screenLocked: cachedSystemLock || (report.map",
     "            screenLocked: (report.map", "full"),
    ("swift", GATE_SWIFT, "review: unsigned code in front gets its servers in Strict",
     "           app.signer.family == context.frontmost?.family {",
     "           app.signer.family == context.frontmost?.family || true {", "full"),
    ("swift", CONTROL_SWIFT, "review: with no pin, a program signed 'none' is accepted",
     '    public static let refuseEveryone = "never"',
     '    public static let refuseEveryone = #"identifier "none" and !anchor apple"#', "full"),
    ("swift", CONTROL_SWIFT, "review: a standard account may turn protection off",
     "        guard !weakens || who.isAdministrator else {",
     "        guard !weakens || who.isAdministrator || true else {", "full"),
    ("swift", CONTROL_SWIFT, "review: another account's session drives this one's gate",
     "        guard who.atScreen else {", "        guard who.atScreen || true else {", "full"),
    ("swift", CONTROL_SWIFT, "review: apps are learned behind a locked screen",
     "            if inFront >= Self.learnAfterSeconds && usedWhileInFront && screenInUse {",
     "            if inFront >= Self.learnAfterSeconds && usedWhileInFront {", "full"),
    ("swift", CONTROL_SWIFT, "review: a moment in front teaches an app",
     "            let usedWhileInFront = idle.map { $0 < inFront } ?? false",
     "            let usedWhileInFront = true", "full"),
    ("swift", ADMIN_SWIFT, "review: setup runs a bundle changed since the app opened",
     '        if ! /usr/bin/codesign --verify --strict -R="$requirement" "$stage/Tidegate.app" 2>/dev/null; then',
     "        if false; then", "full"),
    ("swift", ADMIN_SWIFT, "review: root inherits the app's environment",
     '        ["/usr/bin/env", "-i", "PATH=\\(safePath)", program] + arguments',
     '        ["/usr/bin/env", "PATH=\\(safePath)", program] + arguments', "full"),
    ("swift", AUDIT_REPORT_SWIFT, "review: script malware using Apple's tools gets no finding",
     "            guard isGeneralTool(program), !program.startedByUser else { return nil }",
     "            guard false else { return nil }", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "review: names may reverse text with bidi characters",
     "            if category == .control || category == .format || category == .lineSeparator",
     "            if category == .control || category == .lineSeparator", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "review: a future 'last delivered' silences reports",
     "        if let lastDelivered, lastDelivered >= day, lastDelivered < today { return nil }",
     "        if let lastDelivered, lastDelivered >= day { return nil }", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "review: a lost flood is only for information",
     "                level: .worthALook, rule: \"incomplete\",",
     "                level: .forInformation, rule: \"incomplete\",", "full"),
    ("swift", TRAFFIC_SWIFT, "A10: an opening the program never used is reported as a refusal",
     "            if openedByGate[flow] != nil {", "            if false {", "full"),
    ("swift", TRAFFIC_SWIFT, "review: a wait is reported as a refusal",
     "            if waited { recorder.addWaited(at: item.time) }\n",
     "", "full"),
    ("swift", TRAFFIC_SWIFT, "review: one program's flood crowds out the day",
     "        if owned < Self.maximumPerOwner && entries.count < Self.maximumEntries {",
     "        if entries.count < Self.maximumEntries {", "full"),
    ("swift", TRAFFIC_SWIFT, "review: 'you started it' carries over to background runs",
     '            + (program.startedByUser ? " you" : " background")',
     '            + ""', "full"),
    ("swift", PFLOG_SWIFT, "review: later fragments are read as connections",
     "            guard fragmentOffset == 0 else { return nil }\n", "", "full"),

    ("swift", PFRULESET_SWIFT, "per-connection: a rule lets any local address through",
     "from \\(connection.localAddress) port", "from any port", "full"),
    ("swift", PFRULESET_SWIFT, "per-connection: the sub-ruleset's log records are not ours",
     "        ruleset == anchor || ruleset == awayAnchor", "        ruleset == anchor", "full"),
    ("swift", AWAY_SWIFT, "per-connection: an allowed connection waits for the next expiry",
     "            expire(now: now, force: true)   // keeps the cap, and loads the rules",
     "            expire(now: now)", "full"),
    ("swift", AWAY_SWIFT, "per-connection: a refused load is never tried again",
     "        let mustLoad = force || stale || !gone.isEmpty", "        let mustLoad = force || !gone.isEmpty", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "everyday: a program is named once per finding",
     "            if items.contains(where: { $0.subject == subject }) { continue }\n", "", "full"),

    # --- the read-only commands really are read-only -------------------------
    #
    # `rules` and a --commit-less `apply` exist so a destructive change can be
    # read before it is applied. Both of these mutations were run against the
    # first version of tests/test_cli.py and SURVIVED, which is why they are
    # here: the preview test used a policy that blocked nothing at that hour,
    # so a wrong derivation printed the same empty ruleset as a right one.
    ("python", MAIN_PY, "rules: the preview derives its own answer",
     "        blocked, soft, text = enforcer.desired(moment)",
     "        blocked, soft, text = frozenset(), frozenset(), "
     "ruleset.build(policy, frozenset())", "full"),
    ("python", MAIN_PY, "rules: the preview applies what it prints",
     "    enforcer = _make_enforcer(policy, paths, dry_run=True,\n"
     "                              unknown_devices_on=unknown_devices_on)\n"
     "    moment = schedule.local_now(policy)",
     "    enforcer = _make_enforcer(policy, paths, dry_run=False,\n"
     "                              unknown_devices_on=unknown_devices_on)\n"
     "    enforcer.apply()\n    moment = schedule.local_now(policy)", "full"),
    # --- tampering with the live rules is noticed ---------------------------
    #
    # Both layers restore their own rules on the next tick, which is right.
    # Doing it silently was not: measured in a container, a flush gave
    # internet immediately, the block returned within one tick, and the audit
    # log held nothing. The two false-positive cases matter as much as the
    # true one, so there is a mutation for each.
    ("python", ENFORCER_PY, "tampering: a removed table is restored silently",
     "        if removed:", "        if False:", "full"),
    ("swift", AGENT_SWIFT, "tampering: an emptied anchor is restored silently",
     "guard !repairedReference, pfIsHealthy else { return nil }",
     "guard false else { return nil }", "full"),
    ("swift", AGENT_SWIFT, "tampering: fires without checking we had written rules",
     """        guard let written = pfctl.persistedRuleset(),
              !PfRuleset.ruleLines(written).isEmpty else { return nil }""",
     '        let written = pfctl.persistedRuleset() ?? ""', "full"),
    # --- soft mode actually reaches the resolver ----------------------------
    #
    # Found by running dns.py against a real dnsmasq for the first time: the
    # apply wrote the blocklist, reported success, and the domain kept
    # resolving. dnsmasq does not re-read config on SIGHUP (docs/01 §6).
    ("python", DNS_PY, "dns: reload goes back to a signal that cannot work",
     """RELOAD_COMMANDS = (
    ["/etc/init.d/dnsmasq", "restart"],
    ["systemctl", "restart", "dnsmasq"],
)""",
     """RELOAD_COMMANDS = (
    ["/etc/init.d/dnsmasq", "reload"],
    ["systemctl", "reload", "dnsmasq"],
    ["killall", "-HUP", "dnsmasq"],
)""", "full"),
    ("python", DOCTOR_PY, "doctor: DNS interception always looks fine",
     "    if not missing:", "    if True:", "full"),
    # "Nothing is loaded" is not "I could not look". Collapsing the two hid
    # the warning in the one case where it was most true: a box with no
    # firewall rules at all. Found by running doctor, not by reading it.
    ("python", DOCTOR_PY, "doctor: an empty ruleset is mistaken for an unreadable one",
     "    if live is None:", "    if not live:", "full"),
    # The rules are the ROUTER's, not ours: our table is rewritten on every
    # apply. A check that looked in our own table would never find them and
    # would warn forever.
    ("python", DOCTOR_PY, "doctor: DNS interception looks in our own table",
     "    live = nft.full_ruleset()", "    live = nft.current_ruleset()", "full"),
    ("python", MAIN_PY, "rules: soft mode stops admitting it is not enforcement",
     'f"# soft: {\', \'.join(sorted(soft))} — NOT in these rules.',
     'f"# soft: {\', \'.join(sorted(soft))} — blocked.', "full"),
    # What keeps things working (docs/08 §6.6, 2026-12-15): the watch week,
    # the stopped list and Allow, VMs, remote access, the lease's DHCP
    # server, well-known developers.
    ("swift", PFLOG_SWIFT, "watch: name lookups are judged as if the gate decided them",
     "        guard action == .pass, remotePort != 53 else { return nil }",
     "        guard action == .pass else { return nil }", "full"),
    ("swift", AWAY_SWIFT, "watch: judging a passed connection adds a rule for it",
     "            if verdict.allowed && !watching { allowed.append(OpenConnection(attempt)) }",
     "            if verdict.allowed { allowed.append(OpenConnection(attempt)) }", "full"),
    ("swift", GATE_CONTROLLER_SWIFT, "watch: the gate closes while you are away anyway",
     "        next.open = next.enabled && (openForYou || next.watching)",
     "        next.open = next.enabled && openForYou", "full"),
    ("swift", GATE_CONTROLLER_SWIFT, "tables: every table is rewritten on every change",
     "            for table in next.tables where before[table.name] != table.addresses {",
     "            for table in next.tables {", "full"),
    ("swift", GATE_CONTROLLER_SWIFT, "remote access: open whenever the gate is on",
     "        next.remoteAccess = next.enabled && cachedSettings.remoteAccess",
     "        next.remoteAccess = next.enabled", "full"),
    ("swift", PFRULESET_SWIFT, "vms: a packet anywhere claiming a VM's address is let in",
     '            "pass in quick on \\(vmBridges) from <\\(vmTable)> to any keep state",',
     '            "pass in quick from <\\(vmTable)> to any keep state",', "full"),
    ("swift", PFRULESET_SWIFT, "dhcp: the lease's own server is not reachable (G13)",
     '    static let dhcpServers = "10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, <\\(dhcpTable)>"',
     '    static let dhcpServers = "10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10"', "full"),
    ("swift", GATE_SETTINGS_SWIFT, "watch: every turn-on starts another week of no blocking",
     "        guard on, watchStarted == nil else { return }",
     "        guard on else { return }", "full"),
    ("swift", GATE_SETTINGS_SWIFT, "vms: Internet Sharing's real devices count as this Mac's VMs",
     '            guard !members.isEmpty, members.allSatisfy({ $0.hasPrefix("vmenet") }) else { continue }',
     "            guard !members.isEmpty else { continue }", "full"),
    ("swift", GATE_SWIFT, "well-known: a big developer's helper waits until its app is opened",
     "        if case .developer(let team, _) = signer, wellKnownTeams[team] != nil { return true }",
     "        if case .developer(let team, _) = signer, wellKnownTeams[team] == team { return true }", "full"),
    ("swift", CONTROL_SWIFT, "allow: unsigned code can be allowed from the menu",
     '        guard entry.allowable, entry.family.hasPrefix("team:") else {',
     "        guard true else {", "full"),
    ("swift", AWAY_SWIFT, "away: a long job's new children are not yours (the old rule)",
     "            let work = chain[chain.startIndex..<app]",
     "            let work = chain.prefix(1)", "full"),
    ("swift", AWAY_SWIFT, "away: Terminal itself vouches for a shell opened after you left",
     "            let work = chain[chain.startIndex..<app]",
     "            let work = chain[chain.startIndex...app]", "full"),
    ("swift", STOPPED_SWIFT, "allow: Apple's general tools (curl) are offered Allow",
     "        case .apple(let id):\n            identifier = id\n",
     "        case .apple(let id):\n            identifier = id; allowable = true\n", "full"),
    ("swift", CONTROL_SWIFT, "allow: any name the menu sends can be allowed",
     "        guard let entry = stopped.entry(family: family) else {",
     '        guard let entry = stopped.entry(family: family) ?? StoppedProgram(family: family, name: family, '
     'identifier: family, vouched: true, wouldHave: false, count: 0, last: Date(), lastServer: "") else {', "full"),
    ("swift", CONTROL_SWIFT, "allow: anyone at the screen may let a program through",
     "        if let refusal = refusal(weakens: true) { return reply(refusal) }\n        guard let entry = stopped.entry",
     "        if let refusal = refusal(weakens: false) { return reply(refusal) }\n        guard let entry = stopped.entry", "full"),
    ("swift", CONTROL_SWIFT, "watch: anyone at the screen may start a week of no blocking",
     "        if let refusal = refusal(weakens: on) { return reply(refusal) }\n        let until",
     "        if let refusal = refusal(weakens: false) { return reply(refusal) }\n        let until", "full"),
    ("swift", CONTROL_SWIFT, "remote access: anyone at the screen may open the Mac to the internet",
     "        if let refusal = refusal(weakens: on) { return reply(refusal) }\n        changeSettings(reply) { $0.remoteAccess = on }",
     "        if let refusal = refusal(weakens: false) { return reply(refusal) }\n        changeSettings(reply) { $0.remoteAccess = on }", "full"),
    ("swift", STOPPED_SWIFT, "stopped: allowed connections are listed as stopped",
     "        let refused = outcomes.filter { $0.verdict?.allowed == false }",
     "        let refused = outcomes.filter { $0.verdict != nil }", "full"),
    ("swift", STOPPED_SWIFT, "stopped: a real refusal still reads as only noted",
     "        existing.wouldHave = existing.wouldHave && entry.wouldHave",
     "        existing.wouldHave = existing.wouldHave", "full"),
    ("swift", STOPPED_SWIFT, "stopped: a flood of programs grows the list without bound",
     "        let overflow = entries.count - Self.maximum",
     "        let overflow = 0", "full"),

    # --- resources the daemon holds for weeks ---------------------------------
    ("swift", GATE_SWIFT, "apple network: Apple's Asian IPv6 block is left out",
     "        [0x24, 0x03, 0x03, 0x00],   // 2403:300::/32, APNIC: Apple South Asia\n", "", "full"),
    ("swift", GATE_SWIFT, "apple network: Apple's European IPv6 block is left out",
     "        [0x2a, 0x01, 0xb7, 0x40],   // 2a01:b740::/32, RIPE: Apple Distribution International\n", "", "full"),
    ("swift", STOPPED_SWIFT, "stopped list: Apple's services and general tools look the same",
     "            generalTool = path.isEmpty ? nil : Rules.isGeneralToolPath(path)",
     "            generalTool = nil", "full"),
    ("swift", AUDIT_REPORT_SWIFT, "report: the same tip is given twice",
     "        return forInformation.compactMap(\\.everyday).filter { seen.insert($0).inserted }",
     "        return forInformation.compactMap(\\.everyday)", "full"),
    ("swift", RETRY_SWIFT, "retry filter: every retry of a refused connection is counted",
     "            guard judged[outcome.attempt] == nil else { continue }\n", "", "full"),
    ("swift", RETRY_SWIFT, "retry filter: an unnamed try hides the named retry after it",
     "            guard outcome.verdict != nil else { first.append(outcome); continue }\n", "", "full"),
    ("swift", SUBPROCESS_SWIFT, "subprocess: our pipe ends are left for Foundation to close",
     "        try? out.fileHandleForReading.close()\n        try? err.fileHandleForReading.close()\n",
     "", "full"),
    ("swift", SELFTEST_SWIFT, "selftest: one survey after restoring, before the gate is refilled",
     "    static let restoreSurveys = 4", "    static let restoreSurveys = 1", "full"),
    ("swift", SELFTEST_SWIFT, "selftest: the daemon is woken while the lease still keeps it away",
     "        leasePath.map(SelfTestLease.release(path:))\n        afterRestore()",
     "        afterRestore()\n        leasePath.map(SelfTestLease.release(path:))", "full"),
    ("swift", AGENT_SWIFT, "block: open connections are left running when a block starts",
     "        if blocking && loaded != before {", "        if false {", "full"),
    ("swift", AGENT_SWIFT, "block: every tick of a block cuts connections again",
     "        if blocking && loaded != before {", "        if blocking {", "full"),
    ("swift", AGENT_SWIFT, "block: a failed cut is not reported",
     '                problems.append("connections open before the block still carry data: \\(error)")\n', "", "full"),
    ("swift", TRAFFIC_SWIFT, "report: a launchd job's shell hides that launchd started it (A9)",
     "            if parentPID != 1, parent(parentPID) == 1 {", "            if false {", "full"),
]
MUTATIONS = [Mutation(*row) for row in _TABLE]


#: Per mutant, in seconds. A full Swift build and test run takes about two
#: minutes; ten leaves room for a busy machine. Without a limit, one mutant
#: that made a test start a real server hung the whole run for seven hours.
SUITE_TIMEOUT_SECONDS = 600


def run(language, scope="command"):
    """"caught" if the suite failed, "MISSED" if it passed, "HUNG" if it
    never finished. HUNG is a problem, not a catch: CI would hang the same
    way, so the test should fail instead of waiting."""
    suite = SUITES[language]
    # Its own process group, so a timeout also ends what the suite started
    # (swift test runs the build and xctest as children).
    with subprocess.Popen(
        suite[scope], cwd=suite["cwd"], start_new_session=True,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ) as process:
        try:
            returncode = process.wait(timeout=SUITE_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
            return "HUNG"
    return "caught" if returncode != 0 else "MISSED"


def check_anchors():
    """Every mutation's search text must appear exactly once, or that mutation
    silently stops testing anything. Seconds instead of a full run, so it can
    follow every refactor: twice in one day a refactor moved a line and the
    stale anchor only showed up at the end of a twenty-minute run.

        python3 shared/conformance/mutation_check.py --anchors
    """
    bad = []
    for m in MUTATIONS:
        count = m.path.read_text().count(m.find)
        if count != 1:
            bad.append(f"  {m.language:6} {m.description}: anchor appears {count}x in {m.path.name}")
    if bad:
        print("STALE ANCHORS — these mutations would test nothing:")
        print("\n".join(bad))
        return 1
    print(f"all {len(MUTATIONS)} anchors found exactly once")
    return 0


def main():
    if sys.argv[1:] == ["--anchors"]:
        return check_anchors()
    # `--match TEXT` runs only mutations whose description contains TEXT, for
    # re-checking one after a fix. Anything else is a suite name; an unknown
    # one is refused, because matching nothing reads as "no survivors".
    arguments = sys.argv[1:]
    match = ""
    if arguments[:1] == ["--match"] and len(arguments) == 2:
        match, arguments = arguments[1], []
    unknown = [name for name in arguments if name not in SUITES]
    if unknown:
        print(f"unknown suite(s) {unknown}; use {list(SUITES)}, --match TEXT or --anchors")
        return 2
    wanted = arguments or list(SUITES)
    selected = [m for m in MUTATIONS if match in m.description and m.language in wanted]
    if not selected:
        print(f"no mutation matches {match!r}")
        return 2
    pristine = {}
    survivors = []
    try:
        for mutation in selected:
            language, path, description, find, replace, scope = mutation
            pristine.setdefault(path, path.read_text())
            source = pristine[path]
            if source.count(find) != 1:
                print(f"  SKIP    {language:6} {description}: "
                      f"anchor appears {source.count(find)}x")
                survivors.append(f"{language}: {description} (bad anchor)")
                continue
            path.write_text(source.replace(find, replace))
            outcome = run(language, scope)
            suffix = "" if scope == "command" else "  [whole suite]"
            # Flushed: the run takes most of an hour, usually into a file.
            print(f"  {outcome:7} {language:6} {description}{suffix}", flush=True)
            if outcome != "caught":
                survivors.append(f"{language}: {description} ({outcome})")
            path.write_text(source)
    finally:
        for path, text in pristine.items():
            path.write_text(text)

    print()
    if survivors:
        print("PROBLEMS — MISSED: nothing pins this behaviour; HUNG: a test "
              "waits forever instead of failing:")
        for item in survivors:
            print(f"  - {item}")
        return 1
    print("no surviving mutants")
    return 0


if __name__ == "__main__":
    sys.exit(main())
