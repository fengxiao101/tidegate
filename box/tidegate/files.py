# files — one way to write a file that a reader must never see half of, and
# one way to ask whether a file root reads can be edited by anyone else.
#
# Both the DNS blocklist and the lock state are read by someone else while we
# write them (dnsmasq, another CLI invocation). Two copies of this pattern is
# two chances to forget the rename.

from __future__ import annotations

import contextlib
import os
import secrets
import stat
from pathlib import Path


def write_atomic(path: Path, text: str, *, mode: int = 0o600) -> None:
    """Replace `path`'s contents in one step.

    Writes a sibling temp file then renames it. rename is atomic within a
    filesystem, so a reader sees either the old contents or the new ones, and a
    crash mid-write can't leave a file that parses but means something else.

    The temp name is unique to this call, and is created with O_EXCL. Both
    matter: a fixed name let the scheduler and a CLI unlock write the same
    temp file at once (one would rename the other's half-written state); a
    pid alone is shared by the status page's threads and the scheduler's;
    and O_EXCL means a symlink planted at that name cannot make root write
    somewhere else. Only a temp file this call created is ever removed.

    `mode` is set explicitly rather than left to the umask. The lock state is
    the commitment layer's whole deadline, so 0600 is the default; callers
    whose file another process must read (dnsmasq) pass 0644 and say why.
    """
    # 0o700 only applies when we create it: an existing directory keeps its
    # mode, which doctor's file-trust check reports on.
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    temp = path.with_name(f".{path.name}.{os.getpid()}.{secrets.token_hex(8)}.tmp")
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
    # Raises before anything exists to clean up: if the name is taken, the
    # file there is someone else's.
    descriptor = os.open(temp, flags, mode)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write(text)
            # On disk before the rename makes it the real file, or a power
            # cut can leave the new name pointing at an empty file. Cheap:
            # these files are small and written only when something changes.
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp, path)
    except BaseException:
        # A leftover temp file is litter in a root-owned directory, and the
        # lock state's sits there for every later doctor run to see.
        with contextlib.suppress(OSError):
            os.unlink(temp)
        raise
    # The rename carries the temp file's mode, but an existing destination's
    # mode is replaced too — so set it from one place.
    os.chmod(path, mode)


def trust_problems(path: Path | str) -> list[str]:
    """Reasons `path`, or a directory above it, is not root's alone.

    This box's premise is that the owner does NOT hold root here (docs/02).
    That only means something if the files root reads cannot be edited from
    the owner's own account — and the lock state holds the unlock deadline, so
    whoever can write it can end any wait instantly, with no record.

    An absent file is not itself a problem; the directory it would appear in
    is, because that is where a missing file gets planted.

    Counterpart: macos/Sources/TidegateCore/FileTrust.swift. The same rule
    on two platforms with no way to share the code, so each one's tests name
    the other.
    """
    found: list[str] = []
    current = Path(path).resolve()
    while True:
        problem = _trust_problem(current)
        if problem is not None:
            found.append(problem)
        if current.parent == current:  # reached "/"
            break
        current = current.parent
    return found


def _trust_problem(path: Path) -> str | None:
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    except OSError as exc:
        return f"{path} cannot be inspected ({exc.strerror}), so it cannot be trusted"
    return trust_verdict(
        str(path),
        uid=info.st_uid,
        mode=stat.S_IMODE(info.st_mode),
        is_dir=stat.S_ISDIR(info.st_mode),
    )


def trust_verdict(path: str, *, uid: int, mode: int, is_dir: bool) -> str | None:
    """The rule itself, separate from touching the filesystem so every case
    can be tested — including ones that need root to create."""
    if uid != 0:
        return f"{path} is owned by uid {uid}, not root"
    # A world-writable directory is acceptable with the sticky bit set (/tmp
    # is 1777): others may add their own files but cannot replace root's.
    # Without this, every path under /tmp would read as a hole and the real
    # ones would be lost in the noise.
    if is_dir and mode & stat.S_ISVTX:
        return None
    if mode & 0o022:
        who = "anyone" if mode & 0o002 else "its group"
        return f"{path} is mode {mode:o}, so {who} can write it"
    return None


def same_file(first: Path | str, second: Path | str) -> bool:
    """Whether two paths name the same file, existing or not: the device and
    inode of the nearest existing ancestor, plus the rest of the path. Sees
    through symlinks and bind mounts, where comparing spellings did not.
    Same rule on the Mac (CommandFlags.sameFile)."""
    return _identity(Path(first)) == _identity(Path(second))


def _identity(path: Path) -> tuple:
    head, tail = path.resolve(), []
    while True:
        try:
            info = head.stat()
            return (info.st_dev, info.st_ino, tuple(reversed(tail)))
        except OSError:
            if head.parent == head:
                return (None, None, (str(path.resolve()),))
            tail.append(head.name)
            head = head.parent
