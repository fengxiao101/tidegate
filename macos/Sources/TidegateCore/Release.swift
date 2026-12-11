// Release — the version both layers ship as. The box carries the same number
// in box/tidegate/__init__.py; box/tests/test_conformance.py fails if the two
// disagree, so a release cannot name two versions.
public enum Release {
    public static let version = "0.1.0"
}
