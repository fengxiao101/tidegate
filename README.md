# Tidegate

[![checks](https://github.com/fengxiao101/tidegate/actions/workflows/checks.yml/badge.svg)](https://github.com/fengxiao101/tidegate/actions/workflows/checks.yml)
[![release](https://img.shields.io/github/v/release/fengxiao101/tidegate)](https://github.com/fengxiao101/tidegate/releases)
[![license: all rights reserved](https://img.shields.io/badge/license-all%20rights%20reserved-lightgrey)](LICENSE)

**Internet only when you need it. A computer that is closed to the internet
the rest of the time.**

<a href="docs/media/tidegate-demo.mp4"><img src="docs/media/tidegate-demo-poster.png" alt="Watch the one-minute demo: Tidegate's menu, after its owner comes back, naming a hidden program it stopped while they were away"></a>

A computer is normally connected to the internet all day and all night,
whether or not anyone is using it. Any program on it can talk out, malware
included. Tidegate is a **gate**:

- **On:** nothing on the internet can connect in. While you are at the
  computer, you use the internet as normal. While you are away, only what
  needs it gets a connection: apps you use keeping themselves in sync, work
  you started, and the system's own essentials. A program you have never
  opened gets nothing.
- **Off:** completely normal internet.

**The bar is that you notice no difference.** Pages load at the same speed,
calls do not drop, messages still arrive, backups still run, and there are
no prompts.

**Built for Macs first.** The idea applies to any computer; versions for
other systems will follow.

## See it work

<img src="docs/media/tidegate-demo.gif" alt="A hidden program moves onto a Mac and keeps trying to reach its server. While the owner is away, Tidegate closes the internet to it, and its menu then lists the program as stopped">

**[Watch the one-minute video](docs/media/tidegate-demo.mp4)**
([download](docs/media/tidegate-demo.mp4?raw=true), MP4, 14 MB, no sound
needed). What happens in it:

1. Tidegate is turned on from its menu, and the Mac works as normal.
2. A hidden program moves in and tries to reach its server every 15
   seconds, the way malware checks in.
3. Its owner walks away. Tidegate closes the internet to programs nobody
   opened: apps they use keep syncing, the hidden program gets nothing.
4. Back at the Mac, the menu names what was stopped, and the daily report
   says what is worth a look.

Every screen in it is the real app on a real copy of macOS, in a test
virtual machine; the one diagram, of the gate closing, is drawn. The hidden
program is a harmless stand-in written for the demo: all it does is knock
on a website.

<table>
<tr>
<td width="33%"><img src="docs/images/menu-protected.png" alt="The Tidegate menu while you are away: a green Protected card with its switch on, two programs under Stopped recently with who made them, and a Today's report button"></td>
<td width="33%"><img src="docs/images/menu-first-week.png" alt="The Tidegate menu in its first week: a blue Learning card, what it would have stopped, and Start Protecting Now"></td>
<td width="33%"><img src="docs/images/check-tidegate.png" alt="The Check Tidegate window: plain-language checks with OK, note and problem marks"></td>
</tr>
<tr>
<td>The menu while you are away. Unknown programs get nothing, and each one is listed.</td>
<td>The first week only watches, so you can allow what you need before anything is blocked.</td>
<td>Check Tidegate says in plain words whether it is working.</td>
</tr>
</table>

<img src="docs/images/daily-report.png" alt="The daily report: the day and what it comes to, four number tiles, what to check with an icon per fact, a bar chart of who went online, and a folded AI summary">

The daily report, one click from the menu. The AI summary, folded at the
end, is written on the Mac by Apple's on-device model, and labelled as AI.

These pictures are drawn by the app's own interface code with sample data
(`TidegateMenuBar --snapshot`); the report's summary is the real on-device
model's output for that sample.

## Why it matters

**Attacks are rising.** *Infostealers*, malware that takes saved
passwords, browser logins and cryptocurrency wallets, infected 7.4 million
computers and devices in the first half of 2026 alone, 27% more than the
period before, and took 1.7 billion logins ([Flashpoint, Aug 2026][flashpoint]).
Macs, long thought the safe choice, are a target now too: since late 2025 Microsoft has tracked infostealer campaigns aimed at
them ([Microsoft, Feb 2026][ms-feb]), and Moonlock, MacPaw's security lab,
counted 67% more new Mac backdoors in 2025 than in 2024
([Moonlock, Jul 2026][moonlock]).

**After the break-in, malware lives on the internet.** Microsoft's May 2026
write-up of a campaign shows the usual life of malware
([Microsoft, May 2026][ms-may]):

1. **Get in.** Someone is tricked into pasting a command into a terminal
   window. It downloads the rest of the malware.
2. **Steal.** The malware zips up passwords, files and wallets and uploads
   them.
3. **Stay.** It leaves a hidden background program that checks in with the
   attacker's server on a timer and runs whatever commands come back.

Steps 1 and 2 take a moment. Step 3 goes on for weeks, and every check-in
is a connection out from a program the owner never opened. Out of the box,
a computer lets all of them through. Built-in firewalls are mainly about
connections that other computers start; macOS's, for one, has no setting
for what programs on the computer send out ([Apple][apple-fw]).

**Attackers work when nobody is watching.** In the 661 company break-ins
Sophos's responders handled in a year, 88% of ransomware was set off
outside business hours, and 79% of data theft happened then too
([Sophos, 2026][sophos]). Intruders went unnoticed for a median of 14 days
in the incidents Mandiant investigated in 2025 ([M-Trends 2026][mtrends]).

Tidegate takes away what the attacker counts on:

| The attacker counts on | With Tidegate on |
|---|---|
| A computer online at night, at lunch, behind a locked screen | While you are away, a program you have never opened gets no connection. The hidden program from step 3 cannot check in or take orders |
| Reaching the computer from outside | Nothing on the internet can connect in. On Wi-Fi you have not marked as trusted, such as a café's, the other devices are kept out the same way |
| Time to go unnoticed | Each morning a report lists which programs went online and where, and points out unknown ones that tried. It comes in a plain version for anyone and a technical one |
| The hours you are at the computer | **Strict**, an option, closes the gate while you work too, at the cost of a short pause each time an app reaches a new server |

### What it does not do

Tidegate narrows the door. It is not antivirus.

- **Malware you run yourself can act in that moment.** If you are tricked
  into running something, steps 1 and 2 can happen before Tidegate has any
  say: with Strict off the gate is open while you are here, and even with
  Strict on, what you start yourself counts as yours. What Tidegate takes
  away is step 3: the hidden program gets nothing while you are away, and
  nothing at all with Strict on.
- **Malware inside something you trust gets that trust**: a trojaned app you
  opened yourself, or code injected into one of your apps.
- **Anything with administrator (root) access** can switch Tidegate off.
- It does not judge websites, emails or scams.

Every known gap, fixed or open, is listed in
[`docs/09`](docs/09-open-gaps.md).

[flashpoint]: https://flashpoint.io/resources/report/flashpoint-global-threat-intelligence-report-midyear-2026/information-stealing-malware-threats/
[ms-feb]: https://www.microsoft.com/en-us/security/blog/2026/02/02/infostealers-without-borders-macos-python-stealers-and-platform-abuse/
[ms-may]: https://www.microsoft.com/en-us/security/blog/2026/05/06/clickfix-campaign-uses-fake-macos-utilities-lures-deliver-infostealers/
[moonlock]: https://moonlock.com/mid-2026-macos-threat-report
[apple-fw]: https://support.apple.com/guide/mac-help/block-connections-to-your-mac-with-a-firewall-mh34041/mac
[sophos]: https://www.sophos.com/en-us/press/press-releases/sophos-active-adversary-report-2026-identity-attacks-dominate-as-threat-groups-proliferate
[mtrends]: https://cloud.google.com/blog/topics/threat-intelligence/m-trends-2026

## How the gate works on a Mac

The design, with a check of everything a person might do on a Mac and what
the gate does and does not protect against, is in
[`docs/08-on-demand-gate.md`](docs/08-on-demand-gate.md). It runs on macOS's
own packet filter, with no Apple developer account:

<img src="docs/images/how-the-gate-decides.svg" alt="How Tidegate decides each new connection: while you use the Mac it is open; otherwise pf drops the first try, Tidegate finds the program, and opens that one connection only for the app in front of you in Strict, work you started, apps you use, or macOS's own services. Everything else is refused and listed. Inbound is always refused.">

- **While you are here:** open. It opens on your first key press, before
  your click.
- **While you are away** (screen locked, display asleep, or no input and no
  video, call or music):
  - each blocked connection is traced to the program that made it;
  - apps you use, work you started and macOS's essentials get just the
    server they asked for;
  - unknown programs get nothing.
- **Strict** treats the time you are here like the time you are away, except
  that the app in front of you gets what it asks for, if it is properly
  signed.
- **The first week it only watches**, and lists what it would have stopped.
  Afterwards, "Stopped recently" in the menu shows every program it turned
  away, with Allow for signed ones, so a block is never silent.

<img src="docs/images/what-runs-where.svg" alt="What runs where: the menu bar app runs as you and talks over signed XPC to the Tidegate service, which runs as root, keeps its settings and records in /var/db/tidegate, loads rules into macOS's packet filter and reads pf's log of each new connection.">

[Why it matters](#why-it-matters) · [The gate](docs/08-on-demand-gate.md) ·
[Where Tidegate came from](#where-tidegate-came-from) · [Design](#design) ·
[Threat model](#threat-model) · [Verified evidence](#what-is-verified) ·
[Installation](#installing)

Version 0.1 is a developer preview. On 2026-12-15 the gate's core ran as
root in a macOS VM: while away, a download started from Terminal connected
in about a second and the same download from a background job was refused,
and Strict did the same while present. The rest (the watch week's Allow,
the morning notification, Open at Login, and much more) has not run live
yet, and [`docs/09`](docs/09-open-gaps.md) lists every such gap; until it has, do not rely on
Tidegate. See [What is verified](#what-is-verified).

## Where Tidegate came from

Tidegate started as a **self-control blocker**: weekly blocking schedules,
"locked" sessions whose early unlock costs a wait and a second
confirmation, a lifetime allowance of emergency unlocks, an append-only
ledger, and a small router that enforces all of it from outside the device.
That work produced what the gate needs: a root service that loads packet-
filter rules and fails closed, tamper detection, a tested installer, and a
threat model that names every known bypass.

**Those features remain in the engine, tested, and usable from the command
line and the policy file.** They are hidden from the menu bar app, whose
single switch is now the gate. The rest of this README describes that engine
and its design, which the gate builds on.

The engine's threat model is unchanged: someone with administrator access to
the Mac can defeat the Mac layer, and someone with root on the router can
defeat the router layer. The gate does not claim otherwise: malware with
root is out of scope ([docs/08 §8](docs/08-on-demand-gate.md#8-securing-tidegate-itself)).

## Design

### One policy, two enforcement layers

A JSON policy names devices, weekly blocking windows, permitted destinations,
and the unlock rules. This one blocks a laptop on weekday mornings:

```json
{
  "version": 1,
  "timezone": "America/New_York",
  "clients": {
    "laptop": { "label": "MacBook", "mac": "11:22:33:44:55:66" }
  },
  "windows": [
    { "name": "deep work", "mode": "block_all", "days": ["weekdays"],
      "start": "09:00", "end": "12:00", "clients": ["laptop"] }
  ],
  "lock": {
    "unlock_delay_minutes": 15,
    "confirm_window_minutes": 5,
    "unlock_duration_minutes": 30,
    "emergency_allowance": 5
  }
}
```

The Python router implementation and the Swift Mac implementation parse that
policy independently. Each keeps its own append-only ledger of events.

```mermaid
flowchart LR
    P[Policy<br/>schedule, devices, unlock rules]
    P --> B[Router service<br/>Python]
    P --> M[Mac service<br/>Swift]
    B --> N[Linux nftables<br/>filters traffic through the router]
    M --> F[macOS pf<br/>filters traffic from the Mac]
    B --> BL[Router's event ledger]
    M --> ML[Mac's event ledger]
```

`nftables` and `pf` are kernel-level firewalls. Tidegate generates a small set
of rules for them; the firewall performs the actual packet drop. This matters
because closing a terminal or web page does not remove rules already loaded
into the kernel.

| Layer | Where it runs | What it can enforce | Principal limitation |
|---|---|---|---|
| **Router box** | OpenWrt or Debian between a device and the internet | Traffic from every named device that must pass through the box | A device can use another network; root on the box can remove the rules |
| **Mac service** | A root-owned service on the blocked Mac | Outbound traffic from that Mac | A Mac administrator can disable or replace it |
| **iPhone** | Not implemented | Research only | iOS does not expose an API that lets an ordinary app disconnect the device |

The router is the stronger boundary because the blocked device does not own
it. The Mac layer is easier to try and can directly test whether its own
traffic stops. The two layers are useful separately and can also reinforce
each other.

### Three operating modes

| Mode | Behavior |
|---|---|
| `allow` | Normal networking |
| `soft` | Selected domains are answered as nonexistent by the router's DNS resolver (router only: `pf` matches addresses, not names, so the Mac reports soft mode as not enforced) |
| `block_all` | Internet packets are dropped; explicitly exempted destinations remain reachable |

`soft` mode is convenience, not strong enforcement: encrypted DNS such as
DNS-over-HTTPS can bypass a DNS blocklist. `block_all` is the enforcement
mode.

### Unlocking costs time

With the `lock` settings above, an early unlock means a 15-minute wait, then
a 5-minute window to confirm, for 30 minutes of access. Five emergency unlocks
skip the wait, and they are five for the lifetime of the install, not per day.

```mermaid
stateDiagram-v2
    direction LR
    Blocked --> Waiting: request unlock
    Waiting --> Blocked: cancel
    Waiting --> Confirmable: delay completes
    Confirmable --> Unlocked: confirm in time
    Confirmable --> Blocked: confirmation window expires
    Unlocked --> Blocked: unlock duration expires
    Blocked --> Unlocked: use a limited emergency unlock
```

The wait uses elapsed time that cannot be shortened by changing the wall
clock. Rebooting restarts a pending wait and ends an active unlock. An
append-only ledger records unlocks, emergency use, forced changes, and detected
firewall tampering.

The ledger provides accountability, not magic protection against root. A root
user can delete the state and the ledger; the threat model says so plainly.

### Failure keeps the block visible

During a block, an unreadable policy or failed rule update must not silently
restore internet access. The router keeps the last policy that loaded
successfully. The Mac service falls back to a blocking ruleset. Diagnostic
commands report the failure instead of presenting a healthy state.

This is **fail-closed** behavior: uncertainty preserves the restriction. It is
also why first installation requires a timed trial and a written recovery
path. A blocker that fails closed without recovery is a trap, not a tool.

## Threat model

The adversary is the owner ten minutes from now: technically informed,
impatient, and looking for the shortest way around the block.

The current [threat model](docs/02-architecture-and-plan.md#2-threat-model)
records 50 bypass scenarios. Each row says whether the attempt is closed,
detected, narrowed, accepted, or still open. Examples:

| Attempt | Tidegate's response |
|---|---|
| Set the clock forward to finish an unlock wait | The wait uses a clock that cannot be set |
| Reboot during a wait or temporary unlock | The wait restarts; the unlock ends |
| Delete the file that counts emergency unlocks, to get them back | The append-only ledger sets the minimum count and the deletion is reported |
| Install a weaker schedule during a block | Refused unless forced; a forced change is recorded |
| Delete the router's live firewall rules | The service reloads them at its next check, within 30 seconds, and records the event |
| Leave the controlled network or use administrator/root access | Accepted limitation; documented rather than presented as solved |

Accepted weaknesses are tagged `BYPASS:` in the source so they remain easy to
find during review.

## What is verified

**In short:** on a real copy of macOS, all 50 of Tidegate's checks pass,
and every automated test has been shown to catch a deliberate mistake. What
has not been tried yet is listed openly in
[the open gaps](docs/09-open-gaps.md).

Verification is separated by what it actually demonstrates. A unit test can
prove schedule arithmetic; it cannot prove packets stop on a real network.

| Area | Evidence | Remaining gap |
|---|---|---|
| Shared behavior | Python and Swift run the same hand-written schedule, policy, lock, ledger, warning, and strictness cases; an additional sweep compares both implementations across time | Both implementations could still share the same mistaken assumption |
| Malformed policies | Both parsers agree on 583 generated malformed inputs without crashing | Generated cases are not a proof against every possible input |
| Router packet path | A two-container test first proves a client has internet, then proves `block_all` stops raw-IP and DNS traffic while the local status page stays reachable; unlock and schedule expiry restore access | Containers do not prove real Wi-Fi, rotating device addresses, or router hardware |
| Router installation | OpenWrt and Debian containers, each using its real service manager, install, enforce, survive a damaged policy and reboot, gate changes during a block, and uninstall cleanly when forced | No physical router or firmware-upgrade trial yet |
| The Mac app | Installed through the app's own setup on macOS 27 in a test VM, 50 of 50 checks pass (2026-12-17): pausing blocks the internet but keeps the local network; the gate stays open for what you use and closes to unknown programs while you are away; a background program is refused and named; a block also cuts connections already open; replaced rules are noticed and restored | Not yet on a physical Mac with Wi-Fi, or left running for days |

The exact commands, environment, observed output, and boundaries of each claim
are recorded in [Verification](docs/verification.md). Current project status
and open hardware work are tracked in the [roadmap](docs/05-roadmap.md).

## How the two implementations stay aligned

The router and Mac layers deliberately share a specification rather than
executable code. That avoids making the router depend on Swift or the Mac
depend on Python, but it creates a risk: the two implementations can drift.

The repository addresses that risk in four ways:

1. **Hand-written conformance fixtures.** Six fixture sets currently contain
   142 cases covering schedules, policy errors and warnings, unlock state,
   ledger recovery, and policy strictness.
2. **A parity sweep.** Both implementations are queried at every half hour
   across multiple eight-day spans, including daylight-saving transitions.
3. **A parser fuzzer.** It generates 583 malformed policies and requires both
   implementations to reject or accept them alike without crashing.
4. **Mutation testing.** The checker introduces 132 specific defects—such as
   reversing a boundary or weakening a validation rule—and expects a test to
   fail for each one. In the recorded 2026-12-14 full run, all 132 were caught.

The fixtures and their design are documented in
[`shared/conformance/`](shared/conformance/README.md).

## Bugs that changed the design

Several important failures looked correct until tested against the real
platform behavior:

- **A loaded macOS firewall rule can still be inactive.** Tidegate keeps its
  rules in a `pf` *anchor*, a named sub-ruleset, and macOS ignores an anchor
  unless the main ruleset references it.
  Tidegate checks the reference as well as the rule contents.
- **On OpenWrt, `/var` is held in memory.** An early ledger stored
  there disappeared on reboot and refilled the emergency allowance. Persistent
  state now lives under `/etc/tidegate`.
- **Uptime alone does not reliably identify a reboot.** A new boot can already
  have a greater uptime than the previously recorded value. Tidegate also
  records the kernel's boot identifier.
- **Reloading the router's DNS server did not reload its configuration.**
  `dnsmasq` needs a full restart to reread its files, so soft mode once
  reported success while resolving blocked domains normally. The service now
  restarts the resolver, and a container test performs real DNS lookups.
- **A device name could become firewall syntax.** Control characters in policy
  strings could inject an unintended rule. Both parsers and both rule
  generators now reject unsafe text.

The longer history, including approaches that were rejected, is in
[Architecture and plan](docs/02-architecture-and-plan.md) and the
[decision log](docs/05-roadmap.md#decisions).

## Try it without changing your network

The following commands do not need `sudo` and do not load firewall rules.
They build the Mac implementation, validate the example policy, calculate the
current mode, and print the rules Tidegate would apply:

```bash
cd macos
swift build
.build/debug/tidegatectl validate --policy ../shared/example-policy.json
.build/debug/tidegatectl status --client laptop --policy ../shared/example-policy.json
.build/debug/tidegatectl rules --client laptop --policy ../shared/example-policy.json --mode block_all
```

`status` reports the mode in force and when it next changes. Adding `--at`
evaluates the schedule at a fixed moment instead of now, so this output is
reproducible. The example policy blocks the laptop on weekday mornings and
every device overnight:

```text
$ .build/debug/tidegatectl status --client laptop --policy ../shared/example-policy.json --at 2026-12-14T10:30:00-05:00
laptop: block_all
  changes in 1h 30m

$ .build/debug/tidegatectl status --client laptop --policy ../shared/example-policy.json --at 2026-12-14T14:00:00-05:00
laptop: allow
  changes in 7h
```

From the repository root, the Python router implementation answers the same
questions:

```bash
cd box
python3 -m tidegate --policy ../shared/example-policy.json validate
python3 -m tidegate --policy ../shared/example-policy.json rules --mode block_all
```

Commands that apply rules, spend an unlock, install, or clear enforcement
change nothing unless `--commit` is added. Without it they run the same checks
and print what they would do.

## Installing

Do not make the first privileged installation on a machine or network you
depend on.

- **Mac:** start with [Installing safely](docs/03-installing-safely.md). It
  uses a disposable VM, a timed trial that removes itself, and a recovery card
  to print before testing.
- **Router:** follow [Setting up the box](docs/06-setting-up-the-box.md). It
  covers supported OpenWrt/Debian environments, network topology, dry runs,
  and recovery.
- **Policy:** begin with
  [`shared/example-policy.json`](shared/example-policy.json), then use the
  [policy reference](docs/policy.md) for every field.

## Repository guide

| Path | Purpose |
|---|---|
| [`box/`](box/) | Python router service, Linux firewall generation, installers, status page, and tests |
| [`macos/`](macos/) | Swift policy engine, macOS firewall generation, daemon/CLI, installers, and tests |
| [`shared/conformance/`](shared/conformance/) | The behavior contract exercised by both implementations |
| [`docs/`](docs/README.md) | Architecture, research, policy, installation, verification, and roadmap |
| [`check-all.sh`](check-all.sh) | One entry point for tests, parity, fuzzing, containers, and mutations |

For the safest place to start reading or contributing, see the
[documentation index](docs/README.md) and [CONTRIBUTING.md](CONTRIBUTING.md).

## Development checks

```bash
./check-all.sh                  # tests, parity, parser fuzzing, docs, shell checks
./check-all.sh --containers     # also run real nftables and init-system proofs
./check-all.sh --mutations      # also introduce every registered defect
```

GitHub Actions runs the normal suite on macOS, the router and container suites
on ARM Linux, and the mutation suite on its scheduled workflow. Report a
possible bypass privately as described in [SECURITY.md](SECURITY.md).

## Roadmap

The gate is built and tested without root. Next is running it as root in a
VM ([docs/08 §11](docs/08-on-demand-gate.md#11-to-measure-in-the-vm)).
Every known gap is listed in [docs/09](docs/09-open-gaps.md).

The menu bar app and its one-password setup first ran as root in a macOS VM
on 2026-12-14. Setup's self-test proved the block, and pause and resume
worked from the real menu. Priorities are in the [roadmap](docs/05-roadmap.md);
changes are in the [changelog](CHANGELOG.md).

## License

All rights reserved: see [LICENSE](LICENSE). The code is public to read and
review, not to use. Using, copying or redistributing it needs written
permission; ask in an issue. Versions published before 2026-12-15 were MIT.
Tidegate comes with no warranty, which matters more than usual for software
whose purpose is to interrupt network access.
