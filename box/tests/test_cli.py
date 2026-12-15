"""Tests for the command-line layer.

__main__.py had no tests at all: ~550 lines deciding which command runs, with
what paths, committing or not. Everything underneath it was covered, which is
the comfortable half -- the half that can still strand a box is the dispatch.

The property worth defending here is that the read-only commands really are
read-only. `rules` and a `--commit`-less `apply` exist so a destructive change
can be read before it is applied (CLAUDE.md: "destructive operations need a dry
run"), and a preview that quietly wrote state, or that printed something other
than what would actually load, would be worse than having none.
"""

from __future__ import annotations

import contextlib
import io
import json
import subprocess
import tempfile
import unittest
from unittest import mock
from pathlib import Path

from tidegate import audit, nft, proc

EXAMPLE_POLICY = Path(__file__).resolve().parents[2] / "shared/example-policy.json"
from tidegate.__main__ import main

POLICY = {
    "version": 1,
    "timezone": "UTC",
    "clients": {
        "laptop": {"label": "MacBook", "mac": "11:22:33:44:55:66"},
        "phone": {"label": "iPhone", "ip": "192.168.1.120"},
    },
    # Deliberately a window that is never in force, so a scheduled block
    # cannot be confused with the --mode override these tests ask for.
    "windows": [{
        "name": "never", "mode": "block_all", "days": ["mon"],
        "start": "03:00", "end": "03:01",
    }],
    "blocked_domains": ["example.com"],
    "exempt_destinations": ["192.168.1.0/24"],
}


def capture_main(*argv: str) -> tuple[int, str, str]:
    """main() with its output captured: (exit code, stdout, stderr)."""
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = main(list(argv))
    return code, out.getvalue(), err.getvalue()


class CommandLine(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.dir = Path(temporary.name)
        self.policy = self.dir / "policy.json"
        self.policy.write_text(json.dumps(POLICY))
        # Paths that must stay absent: creating them is the failure.
        self.lock = self.dir / "lock.json"
        self.audit = self.dir / "audit.jsonl"

    def run_cli(self, *argv) -> tuple[int, str, str]:
        return capture_main(
            "--policy", str(self.policy),
            "--lock-store", str(self.lock),
            "--audit-log", str(self.audit),
            "--heartbeat", str(self.dir / "heartbeat"),
            *argv,
        )

    def assertWroteNothing(self):
        for path in (self.lock, self.audit):
            self.assertFalse(path.exists(), f"a read-only command wrote {path.name}")


BLOCKING_NOW = dict(
    POLICY,
    windows=[{
        "name": "always", "mode": "block_all", "days": ["everyday"],
        "start": "00:00", "end": "24:00",
    }],
)


@contextlib.contextmanager
def _watching_for_shell_calls():
    """Record every shell-out, with nft pretended present.

    On a Mac `nft` does not exist, so every path that would shell out instead
    fails closed long before trying -- which made the first version of the
    test below pass without testing anything. Pretending nft is installed is
    what gives the recording something to record.
    """
    calls: list[list[str]] = []
    original_run, original_available = proc.run, nft.Nft.is_available

    def record(args, **kwargs):
        calls.append(args)
        return subprocess.CompletedProcess(args, 0, stdout="", stderr="")

    proc.run = record
    nft.Nft.is_available = lambda self: True
    try:
        yield calls
    finally:
        proc.run = original_run
        nft.Nft.is_available = original_available


class RulesIsAHonestPreview(CommandLine):
    def test_it_prints_a_ruleset_and_writes_nothing(self):
        code, out, _ = self.run_cli("rules")
        self.assertEqual(code, 0)
        self.assertIn("table inet tidegate", out)
        self.assertWroteNothing()

    def test_it_cannot_reach_nft_while_commit_can(self):
        # Both halves in one test on purpose. "rules made no shell calls" is
        # worth nothing unless something in the same conditions does make
        # them -- otherwise the recording may simply be broken, which is
        # exactly how this test first passed while blind.
        #
        # What protects `rules` is structural, not the dry_run flag: it calls
        # enforcer.desired(), which is pure, and never enforcer.apply(). Flip
        # dry_run alone and nothing happens; make it apply and six tests in
        # this file fail. So read this as pinning "rules does not apply",
        # with the commit half proving the recording can see it when it does.
        self.policy.write_text(json.dumps(BLOCKING_NOW))
        with _watching_for_shell_calls() as calls:
            self.run_cli("rules")
            self.run_cli("rules", "--mode", "block_all")
            self.assertEqual(calls, [], f"rules shelled out: {calls}")

            self.run_cli("apply", "--commit")
            self.assertTrue(
                any(call[:1] == ["nft"] for call in calls),
                f"the recording is blind: commit shelled out to nothing. {calls}",
            )

    def test_block_all_drops_every_client(self):
        _, out, err = self.run_cli("rules", "--mode", "block_all")
        self.assertIn("ether saddr", out)
        self.assertIn("11:22:33:44:55:66", out)
        self.assertIn("192.168.1.120", out)
        self.assertIn("laptop", err)
        self.assertIn("phone", err)

    def test_allow_drops_nobody(self):
        _, out, err = self.run_cli("rules", "--mode", "allow")
        self.assertNotIn("drop", out)
        self.assertIn("nobody", err)

    def test_soft_mode_says_plainly_that_it_is_not_in_these_rules(self):
        # Soft mode is the DNS sinkhole, which nftables never sees. Printing a
        # ruleset for it without saying so would present a domain list as
        # enforcement -- the one thing this project must not do.
        _, out, err = self.run_cli("rules", "--mode", "soft")
        self.assertNotIn("drop", out)
        self.assertIn("NOT in these rules", err)
        self.assertIn("DNS-over-HTTPS", err)

    def test_the_preview_matches_what_apply_would_load(self):
        # The guard against the preview drifting from reality: both must come
        # from the same derivation, not two that happen to agree today.
        #
        # With a policy that blocks nothing right now, every derivation --
        # right or wrong -- prints the same empty ruleset, and this test
        # passes while checking nothing. It did. So: block for real, and
        # assert the drops are there before comparing.
        self.policy.write_text(json.dumps(BLOCKING_NOW))
        _, preview, _ = self.run_cli("rules")
        _, applied, _ = self.run_cli("apply")
        self.assertIn("drop", preview)
        self.assertIn("11:22:33:44:55:66", preview)
        self.assertEqual(preview.strip(), applied.strip())

    def test_an_unknown_mode_is_refused(self):
        with self.assertRaises(SystemExit) as raised:
            self.run_cli("rules", "--mode", "mostly")
        self.assertEqual(raised.exception.code, 2)


class ApplyWithoutCommitChangesNothing(CommandLine):
    def test_it_prints_and_writes_nothing(self):
        code, out, _ = self.run_cli("apply")
        self.assertEqual(code, 0)
        self.assertIn("table inet tidegate", out)
        self.assertWroteNothing()



class ClearSaysWhenTheSchedulerWillUndoIt(CommandLine):
    """A running scheduler puts a cleared table back on its next tick and
    records that as tampering. `clear` used to print "enforcement removed"
    regardless, which was true for about thirty seconds."""

    def heartbeat(self, seconds_ago):
        from datetime import datetime, timedelta, timezone
        from tidegate import heartbeat
        heartbeat.beat(self.dir / "heartbeat",
                       datetime.now(timezone.utc) - timedelta(seconds=seconds_ago))

    def test_a_recent_heartbeat_gets_a_warning(self):
        self.heartbeat(10)
        with _watching_for_shell_calls():
            code, _out, err = self.run_cli("clear", "--commit")
        self.assertEqual(code, 0)
        self.assertIn("will put the rules back", err)
        self.assertIn("systemctl disable --now tidegate", err)

    def test_an_old_heartbeat_gets_none(self):
        # A service stopped ten minutes ago is not running.
        self.heartbeat(600)
        with _watching_for_shell_calls():
            _code, _out, err = self.run_cli("clear", "--commit")
        self.assertNotIn("will put the rules back", err)


class ADamagedPolicyNeverMeansNoEnforcement(unittest.TestCase):
    """nftables does not survive a reboot, so a daemon that refuses to start
    on a damaged policy enforces nothing after the next power blip. Found by
    an adversarial review: one flipped bit in policy.json did exactly that."""

    def setUp(self):
        from tidegate import __main__ as cli
        self.cli = cli
        self._dir = tempfile.TemporaryDirectory()
        self.policy = Path(self._dir.name) / "policy.json"
        self.policy.write_text(json.dumps(POLICY))
        self.ledger = Path(self._dir.name) / "audit.jsonl"

    def tearDown(self):
        self._dir.cleanup()

    def flip_a_bit(self):
        data = bytearray(self.policy.read_bytes())
        at = data.index(b"MacBook")
        data[at] ^= 0x80                        # 'M' becomes an invalid UTF-8 byte
        self.policy.write_bytes(bytes(data))

    def test_a_damaged_policy_is_a_clear_error_not_a_traceback(self):
        from tidegate.errors import PolicyError
        from tidegate.policy import load
        self.flip_a_bit()
        with self.assertRaises(PolicyError) as raised:
            load(self.policy)
        self.assertIn("not valid UTF-8", str(raised.exception))

    def test_a_good_load_keeps_a_last_good_copy(self):
        from tidegate.policy import last_good_path
        self.cli._load_for_run(self.policy, self.ledger)
        last_good = last_good_path(self.policy)
        self.assertEqual(last_good.read_bytes(), self.policy.read_bytes())

    def test_a_damaged_policy_falls_back_to_the_last_good_one(self):
        self.cli._load_for_run(self.policy, self.ledger)          # a clean start, earlier
        self.flip_a_bit()                            # then the SD card
        with self.assertLogs(level="ERROR") as logs:
            policy = self.cli._load_for_run(self.policy, self.ledger)
        self.assertIn("laptop", policy.clients)
        self.assertIn("POLICY UNUSABLE", "\n".join(logs.output))

    def test_deep_nesting_is_a_policy_error_not_a_recursion_error(self):
        from tidegate.errors import PolicyError
        from tidegate.policy import load
        self.policy.write_text("[" * 100_000 + "]" * 100_000)
        with self.assertRaises(PolicyError):
            load(self.policy)

    def test_the_note_is_honest_when_the_last_good_copy_is_refused_too(self):
        # A newer, stricter version can refuse both files — they are the same
        # text. Saying "the last good copy is still enforced" would be false.
        from tidegate.policy import last_good_path
        broken = {**POLICY, "unknown_key": 1}
        self.policy.write_text(json.dumps(broken))
        last_good_path(self.policy).write_text(json.dumps(broken))
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.cli._explain_fallback(self.policy)
        self.assertIn("NOTHING is enforced", err.getvalue())
        self.assertNotIn("keeps enforcing the last policy", err.getvalue())

    def test_the_note_names_the_fallback_when_it_loads(self):
        from tidegate.policy import last_good_path
        self.cli._load_for_run(self.policy, self.ledger)
        self.flip_a_bit()
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.cli._explain_fallback(self.policy)
        self.assertIn("keeps enforcing the last policy", err.getvalue())
        self.assertIn(str(last_good_path(self.policy)), err.getvalue())

    def test_with_no_last_good_copy_it_still_refuses(self):
        # First boot with a damaged file: nothing trustworthy to fall back
        # on, and guessing would be worse than a loud refusal.
        from tidegate.errors import PolicyError
        self.flip_a_bit()
        with self.assertRaises(PolicyError):
            self.cli._load_for_run(self.policy, self.ledger)


class ValidateWarnsAboutOneFamilyClients(CommandLine):
    def test_an_ipv4_only_client_is_called_out(self):
        self.policy.write_text(json.dumps(dict(
            POLICY, clients={"tv": {"label": "TV", "ip": "192.168.1.50"}})))
        code, _out, err = self.run_cli("validate")
        self.assertEqual(code, 0)
        self.assertIn("tv has no mac, so on the box its IPv6 traffic is not blocked", err)


class NothingIsSpentWithoutCommit(CommandLine):
    """The README promises nothing changes without --commit; the box's unlock
    used to act immediately, so trying `unlock emergency` to see what it does
    spent one of a lifetime's allowance."""

    def test_a_dry_emergency_spends_nothing_and_says_so(self):
        code, out, _err = self.run_cli("unlock", "emergency")
        self.assertEqual(code, 0)
        self.assertIn("dry run", out)
        self.assertFalse(self.lock.exists(), "the lock state was written")
        self.assertFalse(self.audit.exists(), "the ledger was written")

    def test_a_dry_run_still_shows_a_refusal(self):
        # Confirming with nothing pending is refused with or without
        # --commit: the dry run is the real check, minus the saving.
        code, _out, err = self.run_cli("unlock", "confirm")
        self.assertEqual(code, 2)
        self.assertIn("error:", err)

    def test_commit_does_it(self):
        code, _out, _err = self.run_cli("unlock", "emergency", "--commit")
        self.assertEqual(code, 0)
        from tidegate.lock import LockStore
        self.assertEqual(LockStore(self.lock).load().emergencies_used, 1)

    def test_clear_without_commit_removes_nothing(self):
        with _watching_for_shell_calls() as calls:
            code, out, _err = self.run_cli("clear")
        self.assertEqual(code, 0)
        self.assertIn("dry run", out)
        self.assertEqual(calls, [], "a dry clear reached nft")


class CommittedChangesUseTheInstalledPolicy(unittest.TestCase):
    """`unlock request --commit --policy weak.json` took its delay, length and
    emergency allowance from weak.json: an instant year-long unlock, recorded
    as an ordinary one. Found by the second adversarial review."""

    def run_main(self, *argv):
        code, _out, err = capture_main(*argv)
        return code, err

    def test_a_foreign_policy_cannot_commit_to_the_installed_lock(self):
        for command in (["unlock", "request", "--commit"], ["unlock", "emergency", "--commit"],
                        ["clear", "--commit"], ["apply", "--commit"]):
            with self.subTest(command=command):
                code, err = self.run_main("--policy", str(EXAMPLE_POLICY), *command)
                self.assertEqual(code, 2)
                self.assertIn("only the installed policy", err)

    def test_a_symlink_to_the_installed_lock_is_the_installed_lock(self):
        from tidegate import lock as lock_module
        with tempfile.TemporaryDirectory() as tmp:
            link = Path(tmp) / "lock.json"
            link.symlink_to(lock_module.DEFAULT_STORE_PATH)
            code, err = self.run_main("--policy", str(EXAMPLE_POLICY), "--lock-store", str(link),
                                      "unlock", "emergency", "--commit")
        self.assertIn("only the installed policy", err)

    def test_a_dry_run_or_a_test_setup_is_unaffected(self):
        code, err = self.run_main("--policy", str(EXAMPLE_POLICY), "unlock", "emergency")
        self.assertNotIn("only the installed policy", err)
        with tempfile.TemporaryDirectory() as tmp:
            code, err = self.run_main("--policy", str(EXAMPLE_POLICY),
                                      "--lock-store", f"{tmp}/lock.json", "--audit-log", f"{tmp}/a.jsonl",
                                      "unlock", "emergency", "--commit")
        self.assertEqual(code, 0, err)


class BlockingAsksTheScheduleNotJustTheTable(unittest.TestCase):
    """`nft delete table`, then uninstall: the gate looked only at the table,
    which the deletion had just emptied. Found by the second adversarial
    review; the attack itself is in ops/verify-install.sh."""

    def blocking(self, policy: dict) -> int:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "policy.json"
            path.write_text(json.dumps(policy))
            code, _out, _err = capture_main("--policy", str(path), "--lock-store", f"{tmp}/lock.json",
                                            "--audit-log", f"{tmp}/audit.jsonl", "blocking")
            return code

    def test_a_window_in_force_is_a_block_with_no_table_loaded(self):
        all_day = {**POLICY, "windows": [{"name": "w", "mode": "block_all", "days": ["everyday"],
                                          "start": "00:00", "end": "24:00"}]}
        self.assertEqual(self.blocking(all_day), 0)

    def test_no_window_in_force_is_no_block(self):
        self.assertEqual(self.blocking({**POLICY, "windows": []}), 1)


#: Blocks every client around the clock, for tests that must not depend on
#: when they run.
ALL_DAY = {**POLICY, "windows": [{"name": "w", "mode": "block_all", "days": ["everyday"],
                                  "start": "00:00", "end": "24:00"}]}


class TheInstalledStateCannotBeReachedSideways(unittest.TestCase):
    """Ways round "a committed change takes the installed policy", found by
    the third adversarial review. Paths are patched to a scratch directory
    standing in for /etc/tidegate, so the real refusal logic runs."""

    def setUp(self):
        from tidegate import __main__ as cli, audit, lock as lock_module
        self._dir = tempfile.TemporaryDirectory()
        root = Path(self._dir.name)
        self.policy = root / "policy.json"
        self.policy.write_text(json.dumps(POLICY))
        patches = [
            mock.patch.object(cli, "DEFAULT_POLICY_PATH", self.policy),
            mock.patch.object(lock_module, "DEFAULT_STORE_PATH", root / "lock.json"),
            mock.patch.object(audit, "DEFAULT_PATH", root / "audit.jsonl"),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        self.root = root

    def tearDown(self):
        self._dir.cleanup()

    def run_main(self, *argv):
        code, _out, err = capture_main("--policy", str(self.policy),
                                       "--lock-store", str(self.root / "lock.json"),
                                       "--audit-log", str(self.root / "audit.jsonl"), *argv)
        return code, err

    def test_the_ledger_must_be_the_installed_ledger(self):
        code, _out, err = capture_main("--policy", str(self.policy),
                                       "--lock-store", str(self.root / "lock.json"),
                                       "--audit-log", "/dev/null", "unlock", "emergency", "--commit")
        self.assertEqual(code, 2)
        self.assertIn("installed ledger", err)

    def test_a_policy_edited_under_the_scheduler_is_refused(self):
        from tidegate.policy import last_good_path
        last_good_path(self.policy).write_text(self.policy.read_text())
        self.policy.write_text(json.dumps({**POLICY, "lock": {"unlock_delay_minutes": 0}}))
        code, err = self.run_main("unlock", "request", "--commit")
        self.assertEqual(code, 2)
        self.assertIn("differs from the policy the scheduler is enforcing", err)

    def test_an_unedited_policy_still_commits(self):
        from tidegate.policy import last_good_path
        # Blocked all day, so the request has a wait to serve whenever this runs.
        self.policy.write_text(json.dumps(ALL_DAY))
        last_good_path(self.policy).write_text(self.policy.read_text())
        code, err = self.run_main("unlock", "request", "--commit")
        self.assertEqual(code, 0, err)

    def test_a_request_with_nothing_blocked_is_refused(self):
        # Its wait would be served before the block it then lifts.
        from tidegate.policy import last_good_path
        self.policy.write_text(json.dumps({**POLICY, "windows": []}))
        last_good_path(self.policy).write_text(self.policy.read_text())
        code, err = self.run_main("unlock", "request", "--commit")
        self.assertEqual(code, 2)
        self.assertIn("nothing this unlock would lift is blocked", err)

    def test_blocking_reads_the_last_good_copy_when_the_policy_is_damaged(self):
        from tidegate.policy import last_good_path
        all_day = {**POLICY, "windows": [{"name": "w", "mode": "block_all", "days": ["everyday"],
                                          "start": "00:00", "end": "24:00"}]}
        last_good_path(self.policy).write_text(json.dumps(all_day))
        self.policy.write_bytes(b"\xff not json")
        code, _err = self.run_main("blocking")
        self.assertEqual(code, 0, "a damaged policy read as 'no block' while last-good blocks")

    def test_serve_with_another_policy_cannot_reach_the_installed_lock(self):
        # Its buttons built a real lock from weak.json's settings: two POSTs
        # gave a year-long unlock, recorded as ordinary.
        weak = self.root / "weak.json"
        weak.write_text(json.dumps({**POLICY, "lock": {"unlock_delay_minutes": 0}}))
        # A stub server, so a missing refusal fails this test instead of
        # serving forever: the real one hung a mutation run for seven hours.
        with mock.patch("tidegate.ui.make_server") as make_server:
            code, _out, err = capture_main("--policy", str(weak),
                                           "--lock-store", str(self.root / "lock.json"),
                                           "--audit-log", str(self.root / "audit.jsonl"),
                                           "serve", "--port", "0")
        self.assertEqual(code, 2)
        self.assertIn("only the installed policy", err)
        make_server.assert_not_called()

    def test_a_symlink_to_the_installed_store_is_the_installed_store(self):
        from tidegate import files
        link = self.root / "elsewhere"
        link.symlink_to(self.root)
        self.assertTrue(files.same_file(link / "lock.json", self.root / "lock.json"))


class ALooserPolicyLoadedByHandIsRecorded(unittest.TestCase):
    """The installer gates a change during a block; editing the file and
    restarting the service by hand passed no gate and left no trace."""

    def test_the_scheduler_records_each_loosening_when_it_loads(self):
        from tidegate import __main__ as cli, audit
        from tidegate.policy import last_good_path
        with tempfile.TemporaryDirectory() as tmp:
            policy = Path(tmp) / "policy.json"
            ledger = Path(tmp) / "audit.jsonl"
            last_good_path(policy).write_text(json.dumps(POLICY))
            policy.write_text(json.dumps({**POLICY, "lock": {"unlock_delay_minutes": 0}}))
            with self.assertLogs(level="WARNING") as logged:
                cli._load_for_run(policy, ledger)
            self.assertIn("POLICY LOOSENED", "\n".join(logged.output))
            self.assertEqual(audit.AuditLog(ledger).count(audit.POLICY_LOOSENED), 1)

    def test_a_tightening_records_nothing(self):
        from tidegate import __main__ as cli, audit
        from tidegate.policy import last_good_path
        with tempfile.TemporaryDirectory() as tmp:
            policy = Path(tmp) / "policy.json"
            ledger = Path(tmp) / "audit.jsonl"
            last_good_path(policy).write_text(json.dumps(POLICY))
            policy.write_text(json.dumps({**POLICY, "lock": {"unlock_delay_minutes": 99}}))
            cli._load_for_run(policy, ledger)
            self.assertEqual(audit.AuditLog(ledger).count(audit.POLICY_LOOSENED), 0)



class ForcedChangesAreRecorded(unittest.TestCase):
    """install.sh and uninstall.sh record a change forced through a block
    with this one command, so the ledger has one writer."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.ledger = self.root / "audit.jsonl"

    def test_a_dry_run_records_nothing(self):
        code, out, _err = capture_main("--audit-log", str(self.ledger), "record-forced", "install")
        self.assertEqual(code, 0)
        self.assertIn("dry run", out)
        self.assertFalse(self.ledger.exists())

    def test_it_is_recorded_even_past_a_missing_policy(self):
        # An uninstall can be forced past a damaged or missing policy; the
        # installed-policy rule must not cost the one line saying it happened.
        missing = self.root / "no-such-policy.json"
        code, _out, err = capture_main("--policy", str(missing), "--audit-log", str(self.ledger),
                                       "record-forced", "uninstall", "--commit")
        self.assertEqual(code, 0, err)
        entry = audit.AuditLog(self.ledger).last(audit.ENFORCEMENT_CLEARED)
        self.assertIsNotNone(entry)
        self.assertEqual((entry.detail.get("forced"), entry.detail.get("by")), (True, "uninstall"))



class VersionIsPrintable(unittest.TestCase):
    def test_version_names_the_release(self):
        import tidegate
        out = io.StringIO()
        with contextlib.redirect_stdout(out), self.assertRaises(SystemExit) as done:
            main(["--version"])
        self.assertEqual(done.exception.code, 0)
        self.assertEqual(out.getvalue().strip(), f"tidegate {tidegate.__version__}")



class BlockingUnknownDevices(CommandLine):
    """--block-unknown-devices is opt-in and needs the LAN named: guessing
    the interface wrong is how a household gets cut off."""

    def test_the_preview_shows_the_drop(self):
        _, out, _ = self.run_cli("rules", "--mode", "block_all",
                                 "--block-unknown-devices", "--lan-interface", "br-lan")
        self.assertIn('iifname "br-lan" oifname != "br-lan" ct direction original drop', out)

    def test_without_a_lan_interface_it_says_so_and_adds_nothing(self):
        with self.assertLogs(level="ERROR") as logged:
            _, out, _ = self.run_cli("rules", "--mode", "block_all", "--block-unknown-devices")
        self.assertNotIn("iifname", out)
        self.assertIn("--lan-interface", logged.output[0])

    def test_an_unsafe_interface_name_is_refused_before_nft(self):
        with self.assertLogs(level="ERROR"):
            _, out, _ = self.run_cli("rules", "--mode", "block_all", "--block-unknown-devices",
                                     "--lan-interface", 'br-lan" accept #')
        self.assertNotIn("iifname", out)


class TheStatusPageAddress(unittest.TestCase):
    """B4: `--host auto` (the default) finds the LAN address when there is
    exactly one answer, and says so out loud when it binds every interface."""

    def resolve(self, found, host="auto"):
        from tidegate import __main__ as cli
        with mock.patch.object(cli.lan, "address", return_value=found):
            return cli._resolve_host(host, lan_interface=None)

    def test_the_lan_address_when_it_is_known(self):
        with self.assertLogs(level="INFO"):
            self.assertEqual(self.resolve("192.168.4.1"), "192.168.4.1")

    def test_every_interface_otherwise_and_never_silently(self):
        with self.assertLogs(level="WARNING") as logged:
            self.assertEqual(self.resolve(None), "0.0.0.0")
        self.assertIn("every interface", logged.output[0])

    def test_an_explicit_host_is_left_alone(self):
        self.assertEqual(self.resolve("192.168.4.1", host="10.0.0.1"), "10.0.0.1")


if __name__ == "__main__":
    unittest.main()
