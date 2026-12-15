# doctor tests.
#
# doctor answers "is enforcement actually happening", so these tests are
# mostly about it *failing* when it should. A health check that always passes
# is worse than none.

import inspect
import logging
import subprocess
import tempfile
import unittest
from unittest import mock
from datetime import datetime, timedelta, timezone
from pathlib import Path

from tidegate import audit, doctor, heartbeat
from tidegate.doctor import Outcome
from tidegate.errors import EnforcementError
from tidegate.lock import Instant, Lock, LockStore
from tidegate.policy import LockSettings, parse

MONDAY_10AM = datetime(2026, 12, 7, 10, 0, tzinfo=timezone.utc)

POLICY = parse(
    {
        "version": 1,
        "timezone": "UTC",
        "clients": {
            "phone": {"label": "iPhone", "mac": "aa:bb:cc:dd:ee:ff"},
            "laptop": {"label": "MacBook", "mac": "11:22:33:44:55:66"},
        },
        "windows": [
            {
                "name": "deep work",
                "mode": "block_all",
                "days": ["mon"],
                "start": "09:00",
                "end": "12:00",
            }
        ],
    }
)


class FakeNft:
    """Stands in for nftables: `available` toggles the SKIP paths, `live` is
    what the box reports as loaded, `reject` fails the syntax check."""

    def __init__(self, *, available=True, live="", reject=False):
        self.available = available
        self.live = live
        self.reject = reject

    def is_available(self):
        return self.available

    def check(self, ruleset):
        if self.reject:
            raise EnforcementError("syntax error at line 4")

    def current_ruleset(self):
        return self.live

    #: Everything loaded, including tables that are not ours. Separate from
    #: `live` on purpose: the DNS-interception rules belong to the router, so
    #: a check that looked for them in OUR table would never find them.
    #: None means "could not look"; "" means "looked, nothing loaded". The
    #: default is None so a test must say which it means.
    router_ruleset = None

    def full_ruleset(self):
        return self.router_ruleset


def setUpModule():
    logging.getLogger("tidegate.lock").setLevel(logging.CRITICAL)


def tearDownModule():
    logging.getLogger("tidegate.lock").setLevel(logging.NOTSET)


class SyntaxCheck(unittest.TestCase):
    def test_passes_when_nft_accepts_the_rules(self):
        check = doctor.check_ruleset_syntax(POLICY, FakeNft())
        self.assertIs(check.outcome, Outcome.PASS)

    def test_fails_when_nft_rejects_them(self):
        check = doctor.check_ruleset_syntax(POLICY, FakeNft(reject=True))
        self.assertIs(check.outcome, Outcome.FAIL)
        self.assertIn("line 4", check.detail)

    def test_skips_where_nft_is_absent(self):
        # On a Mac this must say "can't tell", never "fine".
        check = doctor.check_ruleset_syntax(POLICY, FakeNft(available=False))
        self.assertIs(check.outcome, Outcome.SKIP)


class RulesLoaded(unittest.TestCase):
    """The check that catches "we thought we applied but didn't"."""

    def test_no_table_while_nothing_should_be_blocked_is_fine(self):
        check = doctor.check_rules_loaded(POLICY, FakeNft(live=""), frozenset())
        self.assertIs(check.outcome, Outcome.PASS)

    def test_no_table_while_something_should_be_blocked_fails(self):
        check = doctor.check_rules_loaded(
            POLICY, FakeNft(live=""), frozenset({"laptop"})
        )
        self.assertIs(check.outcome, Outcome.FAIL)
        self.assertIn("not loaded", check.detail)

    def test_passes_when_the_live_rules_contain_the_expected_address(self):
        live = "table inet tidegate { chain forward { ether saddr { 11:22:33:44:55:66 } drop } }"
        check = doctor.check_rules_loaded(POLICY, FakeNft(live=live), frozenset({"laptop"}))
        self.assertIs(check.outcome, Outcome.PASS)

    def test_fails_when_a_client_is_missing_from_the_live_rules(self):
        # The silent-failure case: a table is loaded, so a naive check would
        # pass, but this device isn't in it.
        live = "table inet tidegate { chain forward { ether saddr { 11:22:33:44:55:66 } drop } }"
        check = doctor.check_rules_loaded(
            POLICY, FakeNft(live=live), frozenset({"laptop", "phone"})
        )
        self.assertIs(check.outcome, Outcome.FAIL)
        self.assertIn("aa:bb:cc:dd:ee:ff", check.detail)

    def test_warns_when_the_live_rules_block_more_than_asked(self):
        live = "table inet tidegate { ether saddr { 11:22:33:44:55:66, aa:bb:cc:dd:ee:ff } drop }"
        check = doctor.check_rules_loaded(POLICY, FakeNft(live=live), frozenset({"laptop"}))
        self.assertIs(check.outcome, Outcome.WARN)


class RulesLoadedWithUnknownDevices(unittest.TestCase):
    """`run --block-unknown-devices` accepts listed clients an unlock has
    freed. doctor cannot see run's flags, so it reads the rule's comment
    rather than calling those addresses stale."""

    def test_a_freed_client_accepted_ahead_of_the_drop_is_expected(self):
        live = (
            "table inet tidegate { chain forward {\n"
            "  ether saddr { 11:22:33:44:55:66 } drop\n"
            "  ether saddr { aa:bb:cc:dd:ee:ff } accept\n"
            '  iifname "br-lan" oifname != "br-lan" ct direction original drop '
            'comment "tidegate: devices the policy does not list"\n} }'
        )
        check = doctor.check_rules_loaded(POLICY, FakeNft(live=live), frozenset({"laptop"}))
        self.assertIs(check.outcome, Outcome.PASS, check.detail)


class LedgerAgreement(unittest.TestCase):
    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        root = Path(self._dir.name)
        self.log = audit.AuditLog(root / "audit.jsonl")
        self.store = LockStore(root / "lock.json")
        self.lock = Lock(
            LockSettings(emergency_allowance=3), self.store, self.log
        )
        self.store_path = root / "lock.json"

    def tearDown(self):
        self._dir.cleanup()

    def test_agrees_when_nothing_has_happened(self):
        check = doctor.check_ledger_agrees(self.lock, self.log)
        self.assertIs(check.outcome, Outcome.PASS)

    def test_agrees_after_normal_use(self):
        self.lock.emergency(Instant.at(MONDAY_10AM, 100.0))
        self.assertIs(
            doctor.check_ledger_agrees(self.lock, self.log).outcome, Outcome.PASS
        )

    def test_detects_a_deleted_lock_store(self):
        # The bypass this whole mechanism exists for: deleting lock.json
        # refills the lifetime allowance.
        self.lock.emergency(Instant.at(MONDAY_10AM, 100.0))
        self.store_path.unlink()
        check = doctor.check_ledger_agrees(self.lock, self.log)
        self.assertIs(check.outcome, Outcome.FAIL)
        self.assertIn("has been reset", check.detail)

    def test_a_store_ahead_of_the_log_only_warns(self):
        # Innocent: the log was started after the store already had history.
        self.store.save(
            type(self.store.load())(emergencies_used=2)
        )
        check = doctor.check_ledger_agrees(self.lock, self.log)
        self.assertIs(check.outcome, Outcome.WARN)


class RulesRemovedBehindOurBack(unittest.TestCase):
    """A flush is cheap but it must not be free.

    One `nft delete table inet tidegate` buys internet until the next tick.
    The daemon restores the rules, so afterwards nothing looks wrong — which
    is exactly why the count has to be visible somewhere.
    """

    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.log = audit.AuditLog(Path(self._dir.name) / "audit.jsonl")

    def tearDown(self):
        self._dir.cleanup()

    def test_nothing_on_record_passes(self):
        check = doctor.check_no_tampering(self.log)
        self.assertIs(check.outcome, Outcome.PASS)
        self.assertIn("never", check.detail)

    def test_a_restore_is_warned_about_not_failed(self):
        # WARN, not FAIL: by the time this is read the rules are back, so
        # enforcement is working. A red line here would be wrong, and would
        # train the owner to ignore red lines.
        self.log.record(
            audit.ENFORCEMENT_RESTORED,
            datetime(2026, 12, 8, 9, 0, tzinfo=timezone.utc),
            blocked=["laptop"],
        )
        check = doctor.check_no_tampering(self.log)
        self.assertIs(check.outcome, Outcome.WARN)
        self.assertIn("1 time", check.detail)

    def test_every_restore_is_counted(self):
        for hour in (9, 10, 11):
            self.log.record(
                audit.ENFORCEMENT_RESTORED,
                datetime(2026, 12, 8, hour, 0, tzinfo=timezone.utc),
                blocked=["laptop"],
            )
        check = doctor.check_no_tampering(self.log)
        self.assertIn("3 time", check.detail)

    def test_the_check_is_actually_wired_into_the_report(self):
        # A check nothing calls is a check that does not exist. Structural
        # rather than behavioural because run_all needs a live nft and a lock;
        # what can go wrong here is someone adding a check and forgetting the
        # one line that runs it.
        source = inspect.getsource(doctor.run_all)
        self.assertIn("check_no_tampering(log)", source)


class ForcedClears(unittest.TestCase):
    """`clear --force` is the sanctioned bypass, so it must not be silent."""

    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.log = audit.AuditLog(Path(self._dir.name) / "audit.jsonl")

    def tearDown(self):
        self._dir.cleanup()

    def cleared(self, at, *, forced, blocking=("laptop",)):
        self.log.record(
            audit.ENFORCEMENT_CLEARED, at,
            forced=forced, was_blocking=list(blocking),
        )

    def changed(self, at):
        self.log.record(audit.ENFORCEMENT_CHANGED, at, blocked=["laptop"])

    def test_an_empty_ledger_passes(self):
        check = doctor.check_not_force_cleared(self.log)
        self.assertIs(check.outcome, Outcome.PASS)

    def test_a_forced_clear_with_no_re_arm_fails(self):
        self.changed(MONDAY_10AM)
        self.cleared(MONDAY_10AM + timedelta(minutes=5), forced=True)
        check = doctor.check_not_force_cleared(self.log)
        self.assertIs(check.outcome, Outcome.FAIL)
        self.assertIn("laptop", check.detail)
        self.assertTrue(check.remedy)

    def test_re_arming_afterwards_clears_the_failure(self):
        # The point of ordering the test this way: a bypass months ago that was
        # put right should not keep doctor red forever.
        self.cleared(MONDAY_10AM, forced=True)
        self.changed(MONDAY_10AM + timedelta(minutes=5))
        check = doctor.check_not_force_cleared(self.log)
        self.assertIs(check.outcome, Outcome.PASS)
        self.assertIn("1 forced clear", check.detail)

    def test_an_unforced_clear_is_not_a_failure(self):
        # Clearing outside a block bypasses nothing.
        self.cleared(MONDAY_10AM, forced=False, blocking=())
        check = doctor.check_not_force_cleared(self.log)
        self.assertIs(check.outcome, Outcome.PASS)
        self.assertEqual(check.detail, "none on record")

    def test_file_order_decides_not_timestamps(self):
        # A clock change must not let a later forced clear hide behind an
        # earlier-looking timestamp. The log is append-only, so file order is
        # the truth.
        self.changed(MONDAY_10AM + timedelta(hours=3))
        self.cleared(MONDAY_10AM, forced=True)
        self.assertIs(
            doctor.check_not_force_cleared(self.log).outcome, Outcome.FAIL
        )


class SchedulerFreshness(unittest.TestCase):
    """Read from the scheduler's own heartbeat, which only `run` writes."""

    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        root = Path(self._dir.name)
        self.beat = root / "heartbeat"
        self.lock = Lock(LockSettings(), LockStore(root / "lock.json"))

    def tearDown(self):
        self._dir.cleanup()

    def test_warns_when_it_has_never_run(self):
        check = doctor.check_scheduler_recent(self.beat, MONDAY_10AM)
        self.assertIs(check.outcome, Outcome.WARN)

    def test_passes_just_after_a_tick(self):
        heartbeat.beat(self.beat, MONDAY_10AM)
        check = doctor.check_scheduler_recent(self.beat, MONDAY_10AM)
        self.assertIs(check.outcome, Outcome.PASS)

    def test_fails_when_it_has_gone_quiet(self):
        # Rules persist when the scheduler dies, so the network stays blocked
        # but schedules stop advancing. That's frozen, not working.
        heartbeat.beat(self.beat, MONDAY_10AM)
        check = doctor.check_scheduler_recent(self.beat, MONDAY_10AM + timedelta(hours=2))
        self.assertIs(check.outcome, Outcome.FAIL)
        self.assertIn("minute(s) ago", check.detail)

    def test_a_lock_transition_is_not_the_scheduler_running(self):
        # The bug this replaced: every transition stamps the lock's
        # last_seen_at, which doctor read as "scheduler ran". A dead
        # scheduler plus one `unlock request` at the shell looked healthy.
        heartbeat.beat(self.beat, MONDAY_10AM)
        later = MONDAY_10AM + timedelta(hours=2)
        self.lock.tick(Instant.at(later, 7300.0))
        self.lock.request(Instant.at(later, 7301.0))
        check = doctor.check_scheduler_recent(self.beat, later)
        self.assertIs(check.outcome, Outcome.FAIL)

class CommitmentConfigured(unittest.TestCase):
    def test_warns_on_a_zero_delay(self):
        policy = parse(
            {
                "version": 1,
                "clients": {"a": {"mac": "aa:bb:cc:dd:ee:ff"}},
                "windows": [],
                "lock": {"unlock_delay_minutes": 0},
            }
        )
        self.assertIs(
            doctor.check_commitment_configured(policy).outcome, Outcome.WARN
        )

    def test_passes_with_a_real_delay(self):
        self.assertIs(
            doctor.check_commitment_configured(POLICY).outcome, Outcome.PASS
        )


class Aggregation(unittest.TestCase):
    def test_worst_reports_the_most_severe(self):
        def check(outcome):
            return doctor.Check("x", outcome, "")

        self.assertIs(doctor.worst([check(Outcome.PASS)]), Outcome.PASS)
        self.assertIs(
            doctor.worst([check(Outcome.PASS), check(Outcome.WARN)]), Outcome.WARN
        )
        self.assertIs(
            doctor.worst([check(Outcome.WARN), check(Outcome.FAIL)]), Outcome.FAIL
        )

    def test_skip_alone_is_not_a_failure(self):
        self.assertIs(doctor.worst([doctor.Check("x", Outcome.SKIP, "")]), Outcome.PASS)

    def test_run_all_returns_every_check(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = audit.AuditLog(root / "audit.jsonl")
            lock = Lock(POLICY.lock, LockStore(root / "lock.json"), log)
            checks = doctor.run_all(
                POLICY, nft=FakeNft(), heartbeat_path=root / "heartbeat",
                lock=lock, log=log, now=MONDAY_10AM,
            )
        names = [check.name for check in checks]
        self.assertIn("ruleset syntax", names)
        self.assertIn("rules loaded", names)
        self.assertIn("emergency ledger", names)
        self.assertIn("scheduler running", names)
        # A check that drops out of run_all stops being run and nothing says
        # so, which is how a silent hole gets in.
        self.assertIn("only root can change what we obey", names)


class FileTrust(unittest.TestCase):
    """Whether anyone but root can edit what the daemon obeys.

    The box's premise is that the owner has no root here. A writable lock
    store makes that premise empty: the deadline is in that file.
    """

    def test_a_path_we_own_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            store = Path(directory) / "lock.json"
            store.write_text("{}")
            check = doctor.check_file_trust([store])
        self.assertIs(check.outcome, doctor.Outcome.FAIL)
        self.assertIn("not root", check.detail)

    def test_a_root_owned_path_passes(self):
        # /etc exists and is root's on every machine this could run on.
        check = doctor.check_file_trust([Path("/etc")])
        self.assertIs(check.outcome, doctor.Outcome.PASS)

    def test_several_problems_are_counted_not_listed(self):
        # One line plus a count: a user-owned store drags in every directory
        # above it, and six identical lines would bury the next check.
        with tempfile.TemporaryDirectory() as directory:
            store = Path(directory) / "lock.json"
            store.write_text("{}")
            check = doctor.check_file_trust([store])
        self.assertIn("and ", check.detail)
        self.assertEqual(check.detail.count("\n"), 0)

    def test_run_all_checks_the_paths_in_use_not_the_defaults(self):
        # The file we actually read is the one that has to be root's. Pointing
        # --lock-store at a writable path and having doctor check
        # /var/lib/tidegate instead would report health about a file nothing
        # is using.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = audit.AuditLog(root / "audit.jsonl")
            lock = Lock(POLICY.lock, LockStore(root / "lock.json"), log)
            lock.store.save(lock.state())
            checks = doctor.run_all(
                POLICY, nft=FakeNft(), heartbeat_path=root / "heartbeat",
                lock=lock, log=log, now=MONDAY_10AM,
            )
        check = next(c for c in checks if c.name == "only root can change what we obey")
        self.assertIs(check.outcome, doctor.Outcome.FAIL)
        self.assertIn(directory.split("/")[-1], check.detail)



class PlaintextDnsIsForcedThroughUs(unittest.TestCase):
    """Soft mode does nothing for a client that just points at 8.8.8.8.

    The rules that close that live in the router's own config, because
    tidegate rewrites its own table on every apply. So the operator is told
    to add them by hand -- and nothing used to check that they had.
    """

    REDIRECTS = (
        "table ip nat {\n chain prerouting {\n"
        "  udp dport 53 redirect to :53\n }\n}\n"
        "table inet router {\n chain forward {\n"
        "  tcp dport 853 drop\n }\n}\n"
    )

    def soft_policy(self):
        return parse({
            "version": 1, "timezone": "UTC",
            "clients": {"phone": {"mac": "aa:bb:cc:dd:ee:ff"}},
            "windows": [{"name": "evening", "mode": "soft", "days": ["everyday"],
                         "start": "21:00", "end": "23:00"}],
            "blocked_domains": ["reddit.com"],
        })

    def hard_policy(self):
        return parse({
            "version": 1, "timezone": "UTC",
            "clients": {"phone": {"mac": "aa:bb:cc:dd:ee:ff"}},
            "windows": [{"name": "work", "mode": "block_all", "days": ["everyday"],
                         "start": "09:00", "end": "12:00"}],
        })

    def test_a_policy_without_soft_mode_is_skipped_not_warned(self):
        # Nagging about an irrelevant setting is how checks get ignored.
        nft = FakeNft()
        check = doctor.check_dns_interception(self.hard_policy(), nft)
        self.assertIs(check.outcome, Outcome.SKIP)

    def test_missing_rules_warn_rather_than_fail(self):
        # WARN: soft mode is convenience by design, and a box may choose not
        # to intercept DNS at all. A FAIL would be a lie about severity.
        nft = FakeNft()
        nft.router_ruleset = "table inet tidegate {\n chain forward {\n }\n}\n"
        check = doctor.check_dns_interception(self.soft_policy(), nft)
        self.assertIs(check.outcome, Outcome.WARN)
        self.assertIn("port 53", check.detail)
        self.assertIn("853", check.detail)
        self.assertIn("firewall-dns-notes", check.remedy)

    def test_the_prescribed_rules_pass(self):
        nft = FakeNft()
        nft.router_ruleset = self.REDIRECTS
        check = doctor.check_dns_interception(self.soft_policy(), nft)
        self.assertIs(check.outcome, Outcome.PASS)

    def test_only_half_the_rules_still_warns(self):
        nft = FakeNft()
        nft.router_ruleset = "chain prerouting {\n udp dport 53 redirect to :53\n}\n"
        check = doctor.check_dns_interception(self.soft_policy(), nft)
        self.assertIs(check.outcome, Outcome.WARN)
        self.assertIn("853", check.detail)
        self.assertNotIn("no redirect", check.detail)

    def test_an_unreadable_ruleset_is_skipped_not_passed(self):
        # Needs root. Reporting PASS because we could not look would be the
        # worst of the available answers.
        nft = FakeNft()
        nft.router_ruleset = None
        check = doctor.check_dns_interception(self.soft_policy(), nft)
        self.assertIs(check.outcome, Outcome.SKIP)

    def test_an_empty_ruleset_warns_rather_than_skipping(self):
        # "Nothing is loaded" is not "I could not look" -- it is the case
        # where the warning is most true. Conflating the two hid it exactly
        # when it mattered, which is how this test came to exist.
        nft = FakeNft()
        nft.router_ruleset = ""
        check = doctor.check_dns_interception(self.soft_policy(), nft)
        self.assertIs(check.outcome, Outcome.WARN)

    def test_the_check_is_wired_into_the_report(self):
        source = inspect.getsource(doctor.run_all)
        self.assertIn("check_dns_interception(policy, nft)", source)


class TheLedgerSurvivesAReboot(unittest.TestCase):
    """On OpenWrt /var is RAM. A ledger there refilled the emergency allowance
    at every reboot — measured: two left before, three after."""

    MOUNTS = (
        "/dev/root / squashfs ro 0 0\n"
        "overlayfs:/overlay / overlay rw 0 0\n"
        "tmpfs /tmp tmpfs rw,nosuid,nodev 0 0\n"
    )

    def check(self, ledger):
        with tempfile.TemporaryDirectory() as directory:
            mounts = Path(directory) / "mounts"
            mounts.write_text(self.MOUNTS)
            # str, not resolve(): the test host's own symlinks (macOS's /tmp
            # is /private/tmp) are not the box's. Real resolution is checked
            # on OpenWrt itself.
            return doctor.check_ledger_survives_reboot(Path(ledger), mounts=mounts, resolve=str)

    def test_a_ledger_in_tmp_fails(self):
        check = self.check("/tmp/lib/tidegate/audit.jsonl")
        self.assertIs(check.outcome, Outcome.FAIL)
        self.assertIn("refills the emergency allowance", check.detail)

    def test_a_ledger_on_the_overlay_passes(self):
        check = self.check("/etc/tidegate/audit.jsonl")
        self.assertIs(check.outcome, Outcome.PASS)

    def test_the_longest_mount_point_wins(self):
        # /tmp is inside /, which is persistent; the answer must come from
        # /tmp, the more specific mount.
        self.assertIs(self.check("/tmp/x").outcome, Outcome.FAIL)

    def test_no_proc_mounts_is_a_skip_not_a_pass(self):
        check = doctor.check_ledger_survives_reboot(
            Path("/etc/tidegate/audit.jsonl"), mounts=Path("/nonexistent/mounts"))
        self.assertIs(check.outcome, Outcome.SKIP)

    def test_it_is_wired_into_the_report(self):
        self.assertIn("check_ledger_survives_reboot(log.path)", inspect.getsource(doctor.run_all))


class TheClockHasBeenSynchronised(unittest.TestCase):
    """No battery-backed clock on a router or a Pi: after a power-cycle the
    time is stale until NTP answers, and the schedule follows that time."""

    def test_openwrt_after_ntp_reported_in(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "synced"
            marker.write_text("2026-12-10T22:00:00Z")
            check = doctor.check_clock_synchronised(openwrt=True, marker=marker)
        self.assertIs(check.outcome, Outcome.PASS)

    def test_openwrt_before_ntp_warns(self):
        check = doctor.check_clock_synchronised(openwrt=True, marker=Path("/nonexistent/x"))
        self.assertIs(check.outcome, Outcome.WARN)
        self.assertIn("no battery", check.remedy)

    def test_systemd_synchronised_passes_and_unsynchronised_warns(self):
        yes = doctor.check_clock_synchronised(openwrt=False, timedatectl=lambda: "yes")
        no = doctor.check_clock_synchronised(openwrt=False, timedatectl=lambda: "no")
        self.assertIs(yes.outcome, Outcome.PASS)
        self.assertIs(no.outcome, Outcome.WARN)

    def test_neither_is_a_skip_not_a_pass(self):
        check = doctor.check_clock_synchronised(openwrt=False, timedatectl=lambda: None)
        self.assertIs(check.outcome, Outcome.SKIP)

    def test_it_is_wired_into_the_report(self):
        self.assertIn("check_clock_synchronised()", inspect.getsource(doctor.run_all))


class EveryClientFullyMatched(unittest.TestCase):
    def policy(self, clients):
        from tidegate.policy import parse
        return parse({"version": 1, "clients": clients, "windows": []})

    def test_mac_clients_pass(self):
        check = doctor.check_every_client_fully_matched(
            self.policy({"a": {"mac": "aa:bb:cc:dd:ee:ff"}}))
        self.assertIs(check.outcome, Outcome.PASS)

    def test_an_ipv4_only_client_warns_and_names_the_family(self):
        check = doctor.check_every_client_fully_matched(
            self.policy({"tv": {"label": "TV", "ip": "192.168.1.50"}}))
        self.assertIs(check.outcome, Outcome.WARN)
        self.assertIn("TV (IPv6 passes)", check.detail)

    def test_it_is_wired_into_the_report(self):
        self.assertIn("check_every_client_fully_matched(policy)", inspect.getsource(doctor.run_all))


class AMovedDeviceIsGivenAdviceThatWorks(unittest.TestCase):
    """The remedy used to be 'static DHCP lease plus ip'. A static lease is
    keyed on the MAC, so a device with a new MAC gets a pool address and
    matches neither selector: the advice could not fix what it diagnosed."""

    def test_the_remedy_does_not_promise_a_static_lease_catches_it(self):
        nobody_here = subprocess.CompletedProcess([], 0, stdout="", stderr="")
        with mock.patch.object(doctor.proc, "exists", return_value=True), \
             mock.patch.object(doctor.proc, "run", return_value=nobody_here):
            check = doctor.check_clients_visible(POLICY)
        self.assertIs(check.outcome, Outcome.WARN)
        self.assertNotIn("give it a static DHCP lease", check.remedy)
        self.assertIn("Private Wi-Fi Address", check.remedy)


class DevicesNotInThePolicyPass(unittest.TestCase):
    """The forward chain accepts anything it does not name, so a stranger --
    or a phone that picked a new random MAC -- is never blocked."""

    NEIGHBOURS = (
        "192.168.8.20 dev br-lan lladdr aa:bb:cc:dd:ee:ff REACHABLE\n"
        "192.168.8.31 dev br-lan lladdr 3a:11:22:33:44:55 STALE\n"
        "192.168.8.40 dev br-lan lladdr 00:1b:63:00:00:01 REACHABLE\n"
        "192.168.8.99 dev br-lan  FAILED\n"
        "192.168.1.254 dev eth0 lladdr 00:90:4c:00:00:fe REACHABLE\n"
    )
    ROUTE = "default via 192.168.1.254 dev eth0 proto dhcp src 192.168.1.10\n"

    def ip(self, neighbours):
        answers = {("neigh", "show"): neighbours, ("route", "show", "default"): self.ROUTE}
        return lambda args: answers[tuple(args)]

    def test_strangers_on_the_lan_are_named(self):
        check = doctor.check_unlisted_devices(POLICY, run_ip=self.ip(self.NEIGHBOURS))
        self.assertIs(check.outcome, Outcome.WARN)
        self.assertIn("00:1b:63:00:00:01", check.detail)
        self.assertIn("3a:11:22:33:44:55 (random)", check.detail)
        self.assertIn("never blocked", check.detail)

    def test_the_upstream_router_is_not_a_stranger(self):
        check = doctor.check_unlisted_devices(POLICY, run_ip=self.ip(self.NEIGHBOURS))
        self.assertNotIn("00:90:4c:00:00:fe", check.detail)

    def test_only_listed_devices_pass_but_still_say_what_would_not(self):
        only_ours = "192.168.8.20 dev br-lan lladdr aa:bb:cc:dd:ee:ff REACHABLE\n"
        check = doctor.check_unlisted_devices(POLICY, run_ip=self.ip(only_ours))
        self.assertIs(check.outcome, Outcome.PASS)
        self.assertIn("new", check.detail)

    def test_no_ip_command_is_a_skip(self):
        check = doctor.check_unlisted_devices(POLICY, run_ip=lambda args: None)
        self.assertIs(check.outcome, Outcome.SKIP)

    def test_it_is_wired_into_the_report(self):
        self.assertIn("check_unlisted_devices(policy)", inspect.getsource(doctor.run_all))


class FlowOffloadingSkipsTheForwardHook(unittest.TestCase):
    """With OpenWrt's flow offloading on, an established connection is moved
    to a flowtable and its packets skip the forward hook -- ours included --
    so a block only stops connections opened after it starts."""

    def nft(self, ruleset):
        nft = FakeNft()
        nft.router_ruleset = ruleset
        return nft

    def test_a_flowtable_in_the_ruleset_warns(self):
        live = ("table inet fw4 {\n\tflowtable ft {\n\t\thook ingress priority filter\n"
                "\t\tdevices = { eth0, br-lan }\n\t}\n}\n")
        check = doctor.check_flow_offloading(self.nft(live))
        self.assertIs(check.outcome, Outcome.WARN)
        self.assertIn("flow_offloading", check.remedy)

    def test_no_flowtable_passes(self):
        check = doctor.check_flow_offloading(self.nft("table inet fw4 {\n}\n"))
        self.assertIs(check.outcome, Outcome.PASS)

    def test_an_unreadable_ruleset_is_a_skip_not_a_pass(self):
        self.assertIs(doctor.check_flow_offloading(self.nft(None)).outcome, Outcome.SKIP)
        self.assertIs(doctor.check_flow_offloading(FakeNft(available=False)).outcome,
                      Outcome.SKIP)

    def test_it_is_wired_into_the_report(self):
        self.assertIn("check_flow_offloading(nft)", inspect.getsource(doctor.run_all))


if __name__ == "__main__":
    unittest.main()
