# nft — talks to the nftables binary.
#
# Rule generation lives in ruleset.py and is pure; this module only loads,
# checks and reads back. Subprocess handling is in proc.py.
#
# MANUAL RECOVERY, if this box ever strands you offline:
#     sudo nft delete table inet tidegate
# That removes every rule we installed and restores normal routing.

from __future__ import annotations

from . import proc
from .errors import EnforcementError
from .ruleset import FAMILY, TABLE


class Nft:
    """Thin wrapper around the `nft` binary.

    In dry-run mode nothing is executed, so the whole package can be exercised
    on a machine with no nftables (a Mac, for instance).
    """

    def __init__(self, *, binary: str = "nft", dry_run: bool = False) -> None:
        self.binary = binary
        self.dry_run = dry_run

    # --- availability --------------------------------------------------------

    def is_available(self) -> bool:
        return proc.exists(self.binary)

    def require_available(self) -> None:
        if self.dry_run or self.is_available():
            return
        raise EnforcementError(
            f"{self.binary!r} not found on PATH. nftables is Linux-only — on a Mac, "
            "use --dry-run to inspect the rules instead."
        )

    # --- operations ----------------------------------------------------------

    def check(self, ruleset: str) -> None:
        """Parse a ruleset without loading it (`nft -c`).

        Called before every apply. Without it, a bug in rule generation shows
        up as an apply failure, which trips fail-closed and blocks everything —
        a confusing way to learn you had a typo in your policy.
        """
        self.require_available()
        if self.dry_run:
            return
        result = proc.run([self.binary, "-c", "-f", "-"], stdin=ruleset, check=False)
        if result.returncode != 0:
            raise EnforcementError(
                f"generated ruleset is not valid nftables syntax: {proc.describe(result)}"
            )

    def apply(self, ruleset: str) -> None:
        """Load a complete ruleset. nft reads the input as one transaction, so
        this either fully succeeds or changes nothing."""
        self.require_available()
        if self.dry_run:
            return
        proc.run([self.binary, "-f", "-"], stdin=ruleset)

    def delete_table(self) -> None:
        """Remove our table. Succeeds quietly if it isn't loaded."""
        self.require_available()
        if self.dry_run:
            return
        result = proc.run(
            [self.binary, "delete", "table", FAMILY, TABLE], check=False
        )
        # Not loaded is the desired end state, so don't treat it as an error.
        if result.returncode != 0 and "No such file or directory" not in result.stderr:
            raise EnforcementError(f"could not delete table: {proc.describe(result)}")

    def full_ruleset(self) -> str | None:
        """Everything loaded, not just our table. Root only.

        Our table is rewritten on every apply, so the rules that force clients
        to use our resolver cannot live in it — they belong to the router
        (ops/firewall-dns-notes.md). Reading the whole ruleset is how we can
        tell whether the operator actually added them.

        None means "could not look"; "" means "looked, and nothing is loaded".
        Collapsing those two into "" hid the warning in the one case where it
        was most true — a box with no firewall rules at all.
        """
        self.require_available()
        if self.dry_run:
            return None
        result = proc.run([self.binary, "list", "ruleset"], check=False)
        return result.stdout if result.returncode == 0 else None

    def table_is_loaded(self) -> bool:
        """Is our table in the kernel right now?

        True in a dry run: nothing was loaded, so reporting it missing would
        be noise rather than news. A caller watching for tampering must not
        cry wolf on every tick of a machine that is only previewing.
        """
        if self.dry_run:
            return True
        return self.current_ruleset().strip() != ""

    def current_ruleset(self) -> str:
        """Our table's rules as nft reports them. Empty if not loaded."""
        self.require_available()
        if self.dry_run:
            return ""
        result = proc.run(
            [self.binary, "list", "table", FAMILY, TABLE], check=False
        )
        return result.stdout if result.returncode == 0 else ""
