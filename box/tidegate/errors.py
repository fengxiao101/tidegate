# Error types. Kept in one place so the CLI can catch TidegateError and
# print something useful instead of a traceback.


class TidegateError(Exception):
    """Base for every error this package raises deliberately."""


class PolicyError(TidegateError):
    """The policy file is malformed. Message always names the JSON path."""


class EnforcementError(TidegateError):
    """Rules could not be applied. The caller must treat this as loud and
    visible — a blocker that quietly stops blocking is worse than none."""
