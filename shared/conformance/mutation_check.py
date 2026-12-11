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
     '        for number, line in enumerate(raw.split("\\n"), 1):',
     '        for number, line in enumerate(raw.splitlines(), 1):', "full"),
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
     "            if host is not None and not names_this_box(host):",
     "            if False:", "full"),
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
     "            except (ValueError, RecursionError):\n                logger.warning(\"skipping unreadable audit line",
     "            except json.JSONDecodeError:\n                logger.warning(\"skipping unreadable audit line",
     "full"),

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
    ("swift", CLI_SWIFT, "cli: run starts without saying whether it enforces",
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
     "           LOCK_STATE UNINSTALLER; do", "           UNINSTALLER; do", "full"),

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
     "    enforcer = _make_enforcer(policy, paths, dry_run=True)\n"
     "    moment = schedule.local_now(policy)",
     "    enforcer = _make_enforcer(policy, paths, dry_run=False)\n"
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
