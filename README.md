# Tidegate

[![checks](https://github.com/fengxiao101/tidegate/actions/workflows/checks.yml/badge.svg)](https://github.com/fengxiao101/tidegate/actions/workflows/checks.yml)
[![release](https://img.shields.io/github/v/release/fengxiao101/tidegate)](https://github.com/fengxiao101/tidegate/releases)
[![license: all rights reserved](https://img.shields.io/badge/license-all%20rights%20reserved-lightgrey)](LICENSE)

**Internet only when you need it. A Mac that is closed to the internet the
rest of the time.**

## Demo

https://github.com/user-attachments/assets/06166c07-c4e2-43d4-a5bc-88ec7e819844

1. **One click turns it on.** Browsing works as before.
2. **A hidden program is planted.** Every 15 seconds it tries to reach its
   server, the way malware checks in.
3. **You step away and the gate closes.** Apps you use keep syncing; the
   program you never opened gets nothing.
4. **You come back** to a menu that names what was stopped, and a daily
   report that explains it.

Recorded with the real app on macOS in a test VM; only the diagram of the
gate closing is drawn. The hidden program is a harmless stand-in that only
tries to reach a website.

> **Developer preview (v0.1). Do not rely on it yet.** It has been tested
> in a macOS VM, not yet on a physical Mac or over days of use. Every known
> gap is listed in [docs/09](docs/09-open-gaps.md).

## What it does

A Mac is online day and night, and any program on it can reach the
internet, malware included. Tidegate keeps it closed and opens it only for
what you are doing:

- **On:** nothing on the internet can connect in. While you are at the Mac,
  the internet works as usual. While you are away, only what you use gets
  through: your apps, work you started, and macOS's own services. A program
  you never opened gets nothing.
- **Off:** normal internet.

**The goal is that you never notice it:** same speed, no dropped calls, no
pop-ups.

<table>
<tr>
<td width="33%"><img src="docs/images/menu-protected.png" alt="The Tidegate menu while you are away: a green Protected card with its switch on, two programs under Stopped recently with who made them, and a Today's report button"></td>
<td width="33%"><img src="docs/images/menu-first-week.png" alt="The Tidegate menu in its first week: a blue Learning card, what it would have stopped, and Start Protecting Now"></td>
<td width="33%"><img src="docs/images/check-tidegate.png" alt="The Check Tidegate window: plain-language checks with OK, note and problem marks"></td>
</tr>
<tr>
<td>While you are away, unknown programs are refused, and each one is listed.</td>
<td>The first week only watches, so you can allow what you need before anything is blocked.</td>
<td>Check Tidegate says in plain words whether it is working.</td>
</tr>
</table>

<img src="docs/images/daily-report.png" alt="The daily report: the day and what it comes to, four number tiles, what to check with an icon per fact, a bar chart of who went online, and a folded AI summary">

The daily report, one click from the menu. Its folded summary is written on
the Mac by Apple's on-device model and labelled as AI. The pictures in this
section are drawn by the app's own interface code from sample data.

## Why it matters

- **Attacks are rising.** Infostealers, malware that takes saved passwords
  and logins, infected 7.4 million devices in the first half of 2026, up 27%
  on the period before ([Flashpoint][flashpoint]). Macs are a target too:
  new Mac backdoor variants rose 67% through 2025 ([Moonlock][moonlock]),
  and infostealer campaigns are aimed at them ([Microsoft][ms-feb]).
- **After the break-in, malware needs the internet.** Getting in and
  stealing take a moment. Then a hidden program stays behind and checks in
  with the attacker's server on a timer, for weeks ([Microsoft][ms-may]).
  Every check-in is a connection from a program the owner never opened, and
  macOS's firewall has no setting for connections going out
  ([Apple][apple-fw]).
- **Attackers work when nobody is watching.** 88% of ransomware payloads
  were set off outside business hours, and 79% of data theft happened then
  too ([Sophos][sophos]). Intruders went unnoticed for a median of 14 days
  ([M-Trends 2026][mtrends]).

| The attacker counts on | With Tidegate on |
|---|---|
| A computer online at night, at lunch, behind a locked screen | While you are away, a program you never opened cannot check in, take orders or send data out |
| Reaching the computer from outside | Nothing on the internet can connect in; on Wi-Fi you have not marked as trusted, other devices on it are kept out too |
| Time to go unnoticed | Each day's report lists which programs went online and flags unknown ones that tried |
| The hours you are at the computer | **Strict**, an option, closes the gate while you work too, at the cost of a short pause when an app reaches a new server |

### What it does not do

Tidegate narrows the door. It is not antivirus.

- **Without Strict, the gate is open while you are at the Mac**, to every
  program. Malware that waits for you can get out then.
- **Malware you run yourself acts in that moment.** If you are tricked into
  running something, it can steal before Tidegate has any say. What
  Tidegate takes away is the hidden program that stays behind.
- **Malware inside something you trust gets that trust**: a trojaned app you
  opened, or code injected into one of your apps.
- **Anything with administrator (root) access** can switch Tidegate off.
- It does not judge websites, emails or scams.

[flashpoint]: https://flashpoint.io/resources/report/flashpoint-global-threat-intelligence-report-midyear-2026/information-stealing-malware-threats/
[ms-feb]: https://www.microsoft.com/en-us/security/blog/2026/02/02/infostealers-without-borders-macos-python-stealers-and-platform-abuse/
[ms-may]: https://www.microsoft.com/en-us/security/blog/2026/05/06/clickfix-campaign-uses-fake-macos-utilities-lures-deliver-infostealers/
[moonlock]: https://moonlock.com/mid-2026-macos-threat-report
[apple-fw]: https://support.apple.com/guide/mac-help/block-connections-to-your-mac-with-a-firewall-mh34041/mac
[sophos]: https://www.sophos.com/en-us/press/press-releases/sophos-active-adversary-report-2026-identity-attacks-dominate-as-threat-groups-proliferate
[mtrends]: https://cloud.google.com/blog/topics/threat-intelligence/m-trends-2026

## How it works

Tidegate is built on `pf`, the packet filter inside macOS, so it needs no
kernel extension and no special permission from Apple. The full design and
threat model are in [docs/08](docs/08-on-demand-gate.md).

<img src="docs/images/how-the-gate-decides.svg" alt="How Tidegate decides each new connection: while you use the Mac it is open; otherwise pf drops the first try, Tidegate finds the program, and opens that one connection only for the app in front of you in Strict, work you started, apps you use, or macOS's own services. Everything else is refused and listed. Inbound is always refused.">

- **While you are here,** the gate is open. It opens on your first key
  press, before your click lands.
- **While you are away** (screen locked, display asleep, or no input and no
  video, call or music), `pf` drops each new connection's first packet and
  Tidegate traces it to the program that sent it. If that program is
  allowed, only the server it asked for is opened, and the retry gets
  through; otherwise it is refused and listed.
- **Strict** treats your time at the Mac like time away, except that the
  signed app in front of you gets what it asks for.
- **Nothing is blocked silently.** After the first week, "Stopped recently"
  lists every program turned away, with an Allow button for signed ones.

<img src="docs/images/what-runs-where.svg" alt="What runs where: the menu bar app runs as you and talks over signed XPC to the Tidegate service, which runs as root, keeps its settings and records in /var/db/tidegate, loads rules into macOS's packet filter and reads pf's log of each new connection.">

The menu bar app runs as you and cannot change the rules itself; it asks
the Tidegate service, which runs as root. The service takes requests only
from the installed Tidegate app and the person at the screen, and turning
protection down needs an administrator account.

## Install

Do not make the first install on a Mac you depend on. Start with
[Installing safely](docs/03-installing-safely.md): it uses a disposable VM, a
timed trial that removes itself, and a recovery card to print first.

## Verified so far

Installed through the app's own setup on macOS 27 in a test VM, the
end-to-end proof shows the gate staying open for what you use, refusing
unknown programs while you are away and naming them, ending open
connections when a pause starts, and restoring its rules if something
replaces them. The latest run passed 53 of 54 checks (2026-12-19); the one
miss was a timing check that had passed 18 times before and now waits
longer. The test suite caught all 286 defects planted in the code on
purpose (CI, 2026-12-19). Not yet tried: a physical Mac on Wi-Fi, or days of running.
Details are in [Verification](docs/verification.md) and
[docs/09](docs/09-open-gaps.md).

## The engine underneath

Tidegate began as a self-control blocker: schedules, locked sessions, an
unlock that costs a wait, and a small Linux router box that enforces them
from outside the device. Those features remain in the engine, tested and
usable from the command line, but are hidden from the app.
[The engine](docs/11-the-engine.md) describes them, their threat model, how
the Python and Swift implementations are kept in step, and the bugs that
changed the design.

## For developers

| Path | Purpose |
|---|---|
| [`macos/`](macos/) | The menu bar app, the root service, the CLI, installers and tests |
| [`box/`](box/) | The Python router service, its Linux firewall rules, installers and tests |
| [`shared/conformance/`](shared/conformance/) | The behavior contract both implementations run |
| [`docs/`](docs/README.md) | Design, research, installation, verification and roadmap: start at the index |
| [`check-all.sh`](check-all.sh) | One entry point for every check |

```bash
./check-all.sh                  # tests, parity, parser fuzzing, docs, shell checks
./check-all.sh --containers     # also run real nftables and init-system proofs
./check-all.sh --mutations      # also introduce every registered defect
```

See [CONTRIBUTING.md](CONTRIBUTING.md), the [roadmap](docs/05-roadmap.md) and
the [changelog](CHANGELOG.md). Report a possible bypass privately as described
in [SECURITY.md](SECURITY.md).

## License

All rights reserved: see [LICENSE](LICENSE). The code is public to read and
review, not to use. Using, copying or redistributing it needs written
permission; ask in an issue. Versions published before 2026-12-15 were MIT.
Tidegate comes with no warranty, which matters more than usual for software
whose purpose is to interrupt network access.
