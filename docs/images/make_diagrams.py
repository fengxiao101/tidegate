"""Draws the README's two diagrams as plain SVG.

    python3 docs/images/make_diagrams.py docs/images

Kept as code so a rule change is one edit here, not a redrawing. What the
decision diagram says must match Gate.decide (macos/.../Gate.swift).
"""
import sys
from html import escape

FONT = "-apple-system, BlinkMacSystemFont, 'Segoe UI', Helvetica, Arial, sans-serif"
INK, MUTED, LINE = "#1d2530", "#5b6675", "#8a94a3"
FILL = {"plain": ("#f4f6f9", "#c9d1dc"), "go": ("#e6f5ec", "#3d9a63"),
        "stop": ("#fbe9e9", "#c24848"), "step": ("#eef3fb", "#5b84c4"), "note": ("#fff7e3", "#d6a531")}

class SVG:
    def __init__(self, w, h):
        self.w, self.h, self.parts = w, h, []
    def box(self, x, y, w, h, lines, kind="plain", title=None, size=15, align="middle"):
        fill, stroke = FILL[kind]
        self.parts.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="10" fill="{fill}" stroke="{stroke}" stroke-width="1.5"/>')
        rows = ([(title, True)] if title else []) + [(l, False) for l in lines]
        lh = size * 1.38
        top = y + h / 2 - (len(rows) - 1) * lh / 2 + size * 0.35
        tx = x + w / 2 if align == "middle" else x + 16
        for i, (text, bold) in enumerate(rows):
            weight = "600" if bold else "400"
            color = INK if bold or not title else MUTED if False else INK
            self.parts.append(f'<text x="{tx}" y="{top + i * lh:.1f}" text-anchor="{"middle" if align == "middle" else "start"}" '
                              f'font-size="{size}" font-weight="{weight}" fill="{color}">{escape(text)}</text>')
    def text(self, x, y, s, size=13, color=MUTED, anchor="middle", weight="400"):
        self.parts.append(f'<text x="{x}" y="{y}" text-anchor="{anchor}" font-size="{size}" font-weight="{weight}" fill="{color}">{escape(s)}</text>')
    def arrow(self, points, label=None, at=None, color=LINE):
        d = "M " + " L ".join(f"{x} {y}" for x, y in points)
        self.parts.append(f'<path d="{d}" fill="none" stroke="{color}" stroke-width="1.8" marker-end="url(#head)"/>')
        if label:
            lx, ly = at
            self.parts.append(f'<text x="{lx}" y="{ly}" text-anchor="middle" font-size="13" font-weight="600" fill="{MUTED}">{escape(label)}</text>')
    def save(self, path):
        head = (f'<svg xmlns="http://www.w3.org/2000/svg" width="{self.w}" height="{self.h}" viewBox="0 0 {self.w} {self.h}" font-family="{FONT}">'
                '<defs><marker id="head" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">'
                f'<path d="M 0 0 L 10 5 L 0 10 z" fill="{LINE}"/></marker></defs>'
                f'<rect width="{self.w}" height="{self.h}" rx="14" fill="#ffffff"/>')
        open(path, "w").write(head + "".join(self.parts) + "</svg>\n")

def decides(path):
    s = SVG(960, 640)
    s.text(480, 40, "How Tidegate decides each new connection", size=21, color=INK, weight="600")
    s.box(355, 66, 250, 50, ["A program on this Mac connects out"], "plain", size=15)
    s.arrow([(480, 116), (480, 150)])
    s.box(330, 150, 300, 58, ["Are you using the Mac,", "and is Strict off?"], "step", size=15)
    # yes: open
    s.arrow([(630, 179), (700, 179)], "yes", (665, 170))
    s.box(700, 146, 230, 66, ["Open. It connects at", "normal speed."], "go", size=15)
    # no: closed path
    s.arrow([(480, 208), (480, 252)])
    s.text(492, 236, "no: you are away, or Strict is on", size=13, anchor="start", weight="600")
    s.box(250, 252, 460, 56, ["pf drops the first try and logs it. Tidegate finds the program",
                              "that asked: its socket, its signature, who started it."], "plain", size=14)
    s.arrow([(480, 308), (480, 340)])
    s.box(230, 340, 500, 160, ["the app in front of you (Strict, and properly signed)",
                               "work you started while you were here",
                               "an app you have used, properly signed (or a helper",
                               "from a few well-known makers: Google, Microsoft, Zoom)",
                               "macOS's essentials, and macOS's own services to Apple"],
          "step", title="Is it one of these?", size=14)
    s.arrow([(480, 500), (480, 524), (230, 524), (230, 548)], "yes", (300, 516))
    s.box(70, 548, 320, 66, ["That one connection opens.", "The retry, about 1 s later, gets through."], "go", size=14)
    s.arrow([(480, 524), (730, 524), (730, 548)], "no", (660, 516))
    s.box(570, 548, 320, 66, ["Refused. Shown in Stopped recently", "and in the daily report."], "stop", size=14)
    # side notes
    s.box(30, 146, 270, 92, ["Nothing on the internet can", "connect in, ever. Inbound is", "refused before any of this."],
          "stop", size=13)
    s.box(745, 252, 190, 140, ["First week: watch", "only. Nothing is", "blocked; what would", "have been stopped", "is listed to allow."],
          "note", size=13)
    s.box(30, 252, 200, 140, ["A connection another", "program holds a copy", "of belongs to nobody,", "and is refused."],
          "note", size=13)
    s.save(path)

def architecture(path):
    s = SVG(960, 600)
    s.text(480, 40, "What runs where", size=21, color=INK, weight="600")
    s.box(30, 80, 250, 250, ["On / Off, and Strict", "Stopped recently: Allow, or keep blocked",
                             "Check Tidegate…", "Daily report and its notification",
                             "Tells the service: screen lock,", "calls, the app in front"],
          "plain", title="Menu bar app (runs as you)", size=13)
    s.arrow([(280, 170), (360, 170)])
    s.arrow([(360, 230), (280, 230)])
    s.text(320, 160, "requests", size=12)
    s.text(320, 250, "status", size=12)
    s.text(30, 550, "Menu and service talk over signed XPC: only the paired app is heard,", size=12, anchor="start")
    s.text(30, 567, "and anything that weakens protection needs an administrator.", size=12, anchor="start")
    s.box(360, 80, 270, 250, ["Presence: input, screen lock, attention",
                              "Who asked: socket scan, code signature,",
                              "parent processes, start time",
                              "Rules R1–R6 (Gate.swift)",
                              "Traffic record and the daily report",
                              "Fails closed if anything breaks"],
          "step", title="Tidegate service (root)", size=13)
    s.arrow([(495, 330), (495, 390)])
    s.text(560, 365, "rules, tables,", size=12)
    s.text(560, 380, "one-connection rules", size=12)
    s.box(360, 390, 270, 120, ["Drops what is not allowed,", "logs each new connection",
                               "to pflog, which the service reads"],
          "plain", title="macOS packet filter (pf)", size=13)
    s.arrow([(360, 470), (320, 470), (320, 360), (420, 360), (420, 330)])
    s.text(312, 474, "pflog", size=12, anchor="end")
    s.arrow([(630, 450), (700, 450)])
    s.box(700, 390, 230, 120, ["Apps you use reach their", "own servers; unknown", "programs reach nothing"],
          "go", title="The internet", size=13)
    s.box(660, 80, 270, 250, ["Root-owned settings and records:",
                              "gate.json  (on, Strict, trusted",
                              "networks: router + Wi-Fi security)",
                              "known-apps.json  (apps you use)",
                              "traffic/  (one file a day, 14 days)",
                              "audit.jsonl  (append-only ledger)"],
          "note", title="/var/db/tidegate", size=12, align="start")
    s.arrow([(630, 205), (660, 205)])
    s.save(path)

if __name__ == "__main__":
    out = sys.argv[1]
    decides(f"{out}/how-the-gate-decides.svg")
    architecture(f"{out}/what-runs-where.svg")
