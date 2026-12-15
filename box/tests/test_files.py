# Tests for the two file-level guarantees the commitment layer rests on:
# a write nobody can see half of, and a file nobody but root can change.
#
# Counterpart: macos/Tests/TidegateCoreTests/HardeningTests.swift, which
# tests the same trust rule on the Swift side. Neither can import the other,
# so this comment is the link between them.

import os
import stat
import threading
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import mock

from tidegate import files


class TrustRule(unittest.TestCase):
    """The rule itself. Cases like 'root-owned but world-writable' need root
    to create, so they are tested here rather than against real files."""

    def verdict(self, *, uid=0, mode=0o644, is_dir=False):
        return files.trust_verdict("/example", uid=uid, mode=mode, is_dir=is_dir)

    def test_root_owned_and_root_writable_only_is_fine(self):
        self.assertIsNone(self.verdict(mode=0o644))
        self.assertIsNone(self.verdict(mode=0o600))
        self.assertIsNone(self.verdict(mode=0o755, is_dir=True))

    def test_another_owner_is_reported_before_the_mode(self):
        # An owner can change the mode whenever they like, so a 0644 file
        # owned by the user is not protected by being 0644.
        self.assertEqual(
            self.verdict(uid=1000, mode=0o644), "/example is owned by uid 1000, not root"
        )

    def test_group_and_world_writable_are_both_caught(self):
        self.assertIn("its group can write it", self.verdict(mode=0o664))
        self.assertIn("anyone can write it", self.verdict(mode=0o666))

    def test_sticky_excuses_a_directory_but_not_a_file(self):
        self.assertIsNone(self.verdict(mode=0o1777, is_dir=True))
        self.assertIsNotNone(self.verdict(mode=0o1777, is_dir=False))
        self.assertIsNotNone(self.verdict(mode=0o777, is_dir=True))


class TrustOfRealPaths(unittest.TestCase):
    def test_a_file_we_own_is_not_trusted(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "lock.json"
            path.write_text("{}")
            problems = files.trust_problems(path)
            self.assertTrue(problems)
            self.assertIn(str(path.resolve()), problems[0])

    def test_the_directories_above_are_checked_too(self):
        # Whoever can write the directory can replace the file in it, so
        # checking only the file would miss the easier attack.
        with TemporaryDirectory() as directory:
            path = Path(directory) / "lock.json"
            path.write_text("{}")
            reported = " ".join(files.trust_problems(path))
            self.assertIn(str(Path(directory).resolve()), reported)

    def test_a_missing_file_is_judged_by_its_directory(self):
        with TemporaryDirectory() as directory:
            missing = Path(directory) / "not-yet"
            problems = files.trust_problems(missing)
            self.assertTrue(problems, "a plantable path in a directory we own")
            self.assertNotIn(str(missing.resolve()), problems[0])


class AtomicWrite(unittest.TestCase):
    def test_the_contents_arrive(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "state.json"
            files.write_atomic(path, '{"a": 1}')
            self.assertEqual(path.read_text(), '{"a": 1}')

    def test_the_mode_is_set_not_inherited_from_the_umask(self):
        # The lock store holds the unlock deadline; a world-readable default
        # is not the problem, a world-WRITABLE one is, and leaving it to the
        # umask means it depends on who ran the daemon.
        with TemporaryDirectory() as directory:
            path = Path(directory) / "lock.json"
            files.write_atomic(path, "{}")
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            files.write_atomic(path, "{}", mode=0o644)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o644)

    def test_rewriting_an_existing_file_resets_its_mode(self):
        # Otherwise a file loosened once stays loose through every later write.
        with TemporaryDirectory() as directory:
            path = Path(directory) / "lock.json"
            path.write_text("{}")
            os.chmod(path, 0o666)
            files.write_atomic(path, "{}")
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

    def test_no_temp_file_is_left_behind(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "lock.json"
            files.write_atomic(path, "{}")
            self.assertEqual([p.name for p in Path(directory).iterdir()], ["lock.json"])

    def test_the_temp_name_is_per_process(self):
        # A fixed temp name let the scheduler and a CLI unlock write the same
        # path at once, and one would rename the other's half-written state.
        with TemporaryDirectory() as directory:
            path = Path(directory) / "lock.json"
            planted = path.with_name(f".{path.name}.{os.getpid() + 1}.tmp")
            planted.write_text("someone else's write in progress")
            files.write_atomic(path, "{}")
            self.assertEqual(path.read_text(), "{}")
            self.assertTrue(planted.exists(), "we must not touch another writer's temp")

    def test_a_symlink_at_the_temp_name_cannot_redirect_the_write(self):
        # O_EXCL|O_NOFOLLOW. Without them, a symlink planted at our temp name
        # makes root write through it to wherever it points. The random part
        # of the name is pinned so the plant lands on it.
        with TemporaryDirectory() as directory:
            path = Path(directory) / "lock.json"
            elsewhere = Path(directory) / "elsewhere"
            elsewhere.write_text("untouched")
            temp = path.with_name(f".{path.name}.{os.getpid()}.fixed.tmp")
            temp.symlink_to(elsewhere)
            with mock.patch.object(files.secrets, "token_hex", return_value="fixed"), \
                    self.assertRaises(OSError):
                files.write_atomic(path, "redirected")
            self.assertEqual(elsewhere.read_text(), "untouched")
            self.assertFalse(path.exists())

    def test_a_temp_name_it_did_not_create_is_never_removed(self):
        # The name was taken, so the file there is another writer's. Removing
        # it in cleanup made that writer's rename fail and lose its state.
        with TemporaryDirectory() as directory:
            path = Path(directory) / "lock.json"
            theirs = path.with_name(f".{path.name}.{os.getpid()}.fixed.tmp")
            theirs.write_text("another thread's write in progress")
            with mock.patch.object(files.secrets, "token_hex", return_value="fixed"), \
                    self.assertRaises(FileExistsError):
                files.write_atomic(path, "{}")
            self.assertTrue(theirs.exists(), "removed another writer's temp file")

    def test_threads_of_one_process_do_not_collide(self):
        # The status page writes from its own threads while the scheduler
        # ticks: same pid, so a pid-only temp name was shared, and one write
        # failed on O_EXCL and removed the other's temp file.
        with TemporaryDirectory() as directory:
            path = Path(directory) / "lock.json"
            failures = []

            def write_many(number):
                for _ in range(50):
                    try:
                        files.write_atomic(path, f'{{"writer": {number}}}')
                    except OSError as exc:
                        failures.append(exc)

            threads = [threading.Thread(target=write_many, args=(n,)) for n in range(8)]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join()
            self.assertEqual(failures, [])
            self.assertEqual([p.name for p in Path(directory).iterdir()], ["lock.json"])


if __name__ == "__main__":
    unittest.main()
