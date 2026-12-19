// Release — the version both layers ship as. The box carries the same number
// in box/tidegate/__init__.py, and the app in macos/App/Info.plist;
// box/tests/test_conformance.py fails if they disagree, so a release cannot
// name two versions.
public enum Release {
    public static let version = "0.2.0"
}
