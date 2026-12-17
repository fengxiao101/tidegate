"""Every relative link in the docs points at a file that exists, and every
#anchor at a heading that exists. A rename once left two install commands
pointing at a folder that was gone; links are the part of that a script can
check. External links are not fetched.

    python3 docs/check-links.py
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
LINK = re.compile(r"\]\(([^)\s]+)\)")
SKIP = ("http://", "https://", "mailto:")


def slug(heading: str) -> str:
    """GitHub's anchor for a heading: lower case, punctuation dropped,
    spaces as hyphens."""
    return re.sub(r"[^\w\- ]", "", heading.strip().lower()).replace(" ", "-")


def anchors(markdown: pathlib.Path) -> set[str]:
    text = re.sub(r"```.*?```", "", markdown.read_text(), flags=re.S)
    return {slug(m.group(1)) for m in re.finditer(r"^#+\s+(.*)$", text, re.M)}


def problems() -> list[str]:
    found = []
    for doc in sorted(ROOT.rglob("*.md")):
        if any(part.startswith(".") and part != ".github" for part in doc.relative_to(ROOT).parts):
            continue
        text = re.sub(r"```.*?```", "", doc.read_text(), flags=re.S)
        for target in LINK.findall(text):
            if target.startswith(SKIP):
                continue
            path_part, _, anchor = target.partition("#")
            # A query is GitHub's, not the file's: "?raw=true" downloads it.
            path_part = path_part.partition("?")[0]
            where = (doc.parent / path_part).resolve() if path_part else doc
            name = doc.relative_to(ROOT)
            if not where.exists():
                found.append(f"{name}: {target} — no such file")
            elif anchor and where.suffix == ".md" and anchor not in anchors(where):
                found.append(f"{name}: {target} — no such heading")
    return found


if __name__ == "__main__":
    bad = problems()
    print("\n".join(bad) if bad else "every relative link resolves")
    sys.exit(1 if bad else 0)
