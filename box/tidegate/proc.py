# proc — where this package runs external commands. (The one exception is
# a development-only sysctl in lock.py, which must never raise.)
#
# Both the firewall (nft) and the resolver reload (dnsmasq) need to shell out.
# Keeping the primitive here means one place to audit for shell safety and one
# implementation of the timeout and error handling, instead of two that drift.

from __future__ import annotations

import shutil
import subprocess

from .errors import EnforcementError

#: Long enough for a slow box, short enough that a hung command is noticed.
DEFAULT_TIMEOUT_SECONDS = 15


def exists(binary: str) -> bool:
    return shutil.which(binary) is not None


def run(
    args: list[str],
    *,
    stdin: str | None = None,
    check: bool = True,
    timeout: int = DEFAULT_TIMEOUT_SECONDS,
) -> subprocess.CompletedProcess[str]:
    """Run a command and capture its output.

    No shell: the argument list goes straight to execve, so a value taken from
    the policy file can never be interpreted as shell syntax.
    """
    try:
        result = subprocess.run(
            args,
            input=stdin,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except FileNotFoundError as exc:
        raise EnforcementError(f"{args[0]!r} not found: {exc}") from exc
    except subprocess.TimeoutExpired as exc:
        raise EnforcementError(f"{args[0]} timed out after {timeout}s") from exc
    # Any other OSError too: fork fails with EAGAIN or ENOMEM on a box out of
    # threads or memory, and callers only know to fail closed on ours.
    except OSError as exc:
        raise EnforcementError(f"could not start {args[0]}: {exc}") from exc

    if check and result.returncode != 0:
        raise EnforcementError(f"{' '.join(args)} failed: {describe(result)}")
    return result


def output(args: list[str]) -> str | None:
    """stdout of a command that succeeded; None if it is missing, failed or
    hung. Only for questions "unknown" can answer: enforcement calls run()
    instead, so the same failure raises and fails closed."""
    try:
        result = run(args, check=False)
    except EnforcementError:
        return None
    return result.stdout if result.returncode == 0 else None


def describe(result: subprocess.CompletedProcess[str]) -> str:
    """The most useful line of output a failed command produced."""
    return result.stderr.strip() or result.stdout.strip() or "no output"
