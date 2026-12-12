# Tidegate

[![checks](https://github.com/fengxiao101/tidegate/actions/workflows/checks.yml/badge.svg)](https://github.com/fengxiao101/tidegate/actions/workflows/checks.yml)
[![release](https://img.shields.io/github/v/release/fengxiao101/tidegate)](https://github.com/fengxiao101/tidegate/releases)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

A self-imposed internet blocker, built to hold when you'd rather it didn't.

Most blockers are a filter you can switch off in ten seconds, and the moment
you most want to is the moment they exist for. Tidegate starts from a
different question: **where does the block live, and what does it cost to
undo?**

- **A packet filter enforces the block, not an app.** That can be nftables on
  a small router between your devices and the internet, or `pf` driven by a
  root daemon on a Mac.
- **Unlocking costs time.** You ask, wait out a delay you cannot shorten, then
  confirm. Emergency unlocks skip the wait, and you get five for life.
- **Every way around it that we know of is written down,** with what it costs
  and whether it is closed, detected or accepted.

It is for one adult restricting their own access, who is comfortable with a
terminal and a JSON file. It is not parental control.

## Design

### The adversary is you, ten minutes from now

That person knows how the blocker works and wants it off. The
[threat model](docs/02-architecture-and-plan.md#2-threat-model) lists 48
things they might try, and says what happens to each. A few:

| They try to | What happens |
|---|---|
| Set the clock forward to skip a wait | Nothing: waits run on a clock that cannot be set |
| Reboot to escape a wait | The wait starts again. A reboot is detected by the kernel's boot ID, which uptime alone misses |
| Delete the lock file to get their emergencies back | The count cannot go back up: an append-only ledger sets its floor |
| Reinstall with a looser schedule mid-block | Refused, unless the new one is at least as strict at every minute of the week. `--force` overrides this, and the override is recorded |
| Delete the box's firewall rules by hand | They are back within one tick, and the ledger records it |
| Run as root, or as a Mac administrator | Accepted: root can undo any layer on its own device. That is why the strongest layer is a separate box, and why the Mac layer is meant for a daily account without admin rights |

Accepted bypasses are tagged `BYPASS:` in the code. Besides root, the main
ones are:

- A device can leave your network (mobile data, another Wi-Fi).
- The gentler `soft` mode is DNS filtering, which DNS-over-HTTPS walks past.
  `block_all` is the real block.

### Enforcement lives where you can't easily reach it

| Layer | Where it runs | To undo it, you would have to |
|---|---|---|
| 0 — **the box** | A router between your devices and the internet: Python and nftables, on OpenWrt or Debian | Change your network physically. Nothing on a blocked device can switch it off, as long as the box is its only way out |
| 1 — **the Mac** | A root daemon that reloads `pf` rules every 30 seconds, plus a watchdog job in case the daemon stops (Swift) | Use an administrator account |
| 2 — **the iPhone** | Screen Time, with its passcode held by someone else | Ask them. No app can really disconnect an iPhone ([research](docs/01-research-findings.md#1-the-core-question)), so there is no Tidegate app yet |

### Friction is the product

Commercial focus devices (an NFC puck, a keychain tag) block nothing
themselves. The phone's Screen Time does the blocking; the tag is a key, and
the barrier is the distance to it
([research §5](docs/01-research-findings.md#5-commitment-devices--what-the-market-already-proved)).
Tidegate keeps that idea and puts real enforcement under it. The unlock is
the designed part. With the default settings:

```mermaid
stateDiagram-v2
    direction LR
    Blocked --> Waiting: unlock request
    Waiting --> Blocked: unlock cancel
    Waiting --> Confirmable: 15 min served
    Confirmable --> Unlocked: unlock confirm
    Confirmable --> Blocked: 5 min pass unconfirmed
    Unlocked --> Blocked: 30 min later
    Blocked --> Unlocked: emergency (5 for life)
```

### It fails closed, and keeps a record

A damaged policy, a crash, a missing file or a reboot leaves the block in
place, and Tidegate says so. The box falls back to the last policy that
loaded cleanly; the Mac falls back to blocking everything. A blocker that
quietly stops blocking is worse than none, because you trust it.

An append-only ledger records:

- every unlock;
- every emergency;
- every forced change;
- every rule removed behind Tidegate's back.

Against someone with root, the ledger is accountability, not prevention, and
the docs say so.

### Two implementations, one specification

The box is Python using only the standard library: it runs unattended on a
router, where every dependency is a liability. The Mac layer is Swift, also
with no dependencies. They share no code, so four checks hold them to the
same behaviour:

- **Shared fixtures.** About 250 hand-written cases in
  [`shared/conformance/`](shared/conformance/) cover schedules, the unlock
  state machine, policy errors, strictness and the ledger. Both test suites
  run them.
- **A parity sweep.** It asks both layers the same question at every half
  hour across eight days, and fails on any disagreement.
- **A parser fuzzer.** Every malformed policy must be refused by both layers,
  and must never crash either one.
- **Mutation testing.** The check breaks 132 important properties on
  purpose, one at a time, and fails if no test notices.

## What building it turned up

Most of the work went into finding things that looked fine and weren't. Each
is written up in [the design history](docs/02-architecture-and-plan.md) or
[the decision log](docs/05-roadmap.md#decisions), with how it was found. Some
examples:

- **pf runs rules in an anchor only if the main ruleset references it.**
  Without that line, the rules show as loaded while no packet is filtered.
  Tidegate checks that its anchor is actually reached, and fails if it is
  not.
- **On OpenWrt, `/var` is RAM.** While the ledger lived there, a reboot
  refilled the emergency allowance: two left before the reboot, three after.
  The ledger now lives on flash.
- **Detecting reboots by uptime misses some.** If the new boot's uptime had
  already passed the old reading, one emergency could last indefinitely. Both
  layers now compare the kernel's boot ID.
- **dnsmasq's SIGHUP does not re-read its configuration.** Soft mode reported
  success while filtering nothing until it first ran against a real resolver.
  It now restarts dnsmasq, and a container test checks a real lookup.
- **A newline in a device name could become a firewall rule.** The rule
  accepted traffic ahead of the drops while every check still said
  "blocked". Names are now limited to safe characters on both layers.

## Status

| Layer | State |
|---|---|
| Box | Proven in Linux containers on every push, on OpenWrt 25.12's own userland and on Debian. Packets stop; an unlock or the end of a window lifts the block; installs are gated; a damaged policy plus a reboot still blocks. Not yet run on router hardware |
| Mac | Tests pass, and the real `pfctl` accepts the generated rules. **It has not yet run as root on a real install:** wait for that before relying on it. A VM script is ready to prove it ([help wanted](docs/05-roadmap.md#help-wanted-two-proofs-that-need-hardware)) |
| iPhone | Not started. Use Screen Time, with someone else holding the passcode |

What comes next, and why: [`docs/05-roadmap.md`](docs/05-roadmap.md).

## Try it without touching your machine

Nothing below needs your password or changes anything on your Mac. Commands
that *could* change something all need `sudo` and `--commit`, and none of
these use either.

```bash
# The Mac layer: build it, then ask it what it would do.
cd macos && swift build
.build/debug/tidegatectl validate --policy ../shared/example-policy.json
.build/debug/tidegatectl status   --client laptop --policy ../shared/example-policy.json
.build/debug/tidegatectl rules    --client laptop --policy ../shared/example-policy.json --mode block_all
cd ..

# The box layer: the same questions.
cd box
python3 -m tidegate --policy ../shared/example-policy.json validate
python3 -m tidegate --policy ../shared/example-policy.json rules --mode block_all
cd ..
```

To watch the box layer actually block packets, run two Linux containers; it
takes about ninety seconds. You need two Homebrew tools, and a small Linux VM
(colima) uses 2 GB of memory while it runs. The blocking happens inside that
VM, never on your Mac's own network:

```bash
brew install colima docker && colima start --cpu 2 --memory 2 --vm-type=vz
box/ops/verify-in-containers.sh
colima stop          # when you are done: frees the memory
```

## Installing

**Your schedule.** One JSON file describes your devices, when each is
blocked, and what an unlock costs; both layers read it. Start from
[`shared/example-policy.json`](shared/example-policy.json).
[`docs/policy.md`](docs/policy.md) explains every field. Check each edit with
`validate` before installing it.

**Mac:** read [`docs/03-installing-safely.md`](docs/03-installing-safely.md),
§0 first.

- Requirements: macOS 14 or newer, and a Swift 6 toolchain.
- Install it in stages: a VM (Apple Silicon), then a spare disk, then your
  Mac.
- Always install with `--trial`, which takes the block off by itself at a
  deadline.
- Make your daily account a standard user. The cost: unlocking, and the
  recovery card, then need the admin password
  ([§0](docs/03-installing-safely.md#0-read-this-paragraph-first)).

**Box:** read [`docs/06-setting-up-the-box.md`](docs/06-setting-up-the-box.md),
which goes from a GL.iNet router to a working install.

- Requirements: upstream OpenWrt 25.12.6 or later (not GL.iNet's own
  firmware), or a Debian machine already set up as a router. Python 3.11+.
- It only works if your devices have no other way out. Turn off your ISP
  router's Wi-Fi, or change its password to one you don't know.
- It blocks every device its policy names, so tell anyone who shares the
  network.
- Commands that change anything only say what they would do until you add
  `--commit`.

**If it cuts you off:**

- **Mac:** follow [the recovery card](docs/03-installing-safely.md#5-the-recovery-card).
  Print it before installing: you cannot read it on a blocked Mac.
- **Box:** see [If the box strands you offline](box/README.md#if-the-box-strands-you-offline).

## Working on it

```bash
./check-all.sh                  # every test, static check and parity sweep, ~1 min
./check-all.sh --containers     # plus real nftables in Linux containers
./check-all.sh --mutations      # plus the mutation check, ~20 min
```

GitHub runs the same checks on every push and pull request:

- `check-all.sh` on macOS;
- on ARM Linux, the box tests (Python 3.11 and 3.13) and both container
  proofs;
- the mutation check, weekly.

Read [CONTRIBUTING.md](CONTRIBUTING.md) before sending a change. To report a
way around the block privately, see [SECURITY.md](SECURITY.md).

## Where things are

```
docs/policy.md     the schedule file, every field
docs/01-…          research: what each platform allows, with sources
docs/02-…          the design, the threat model, and its history
docs/03-…          installing the Mac layer without stranding yourself
docs/04-…          the iPhone layer's entitlement request (not started)
docs/05-roadmap.md what is true now, what matters next, decision log
docs/06-…          setting up the box on a router
macos/             Layer 1: tidegatectl (Swift), installer, uninstaller
box/               Layer 0: the box (Python), service files, test harnesses
shared/            the example policy, and the fixtures both layers obey
check-all.sh       every check in one command
CLAUDE.md          instructions for the AI assistant that helps build this
```

## License

MIT — see [LICENSE](LICENSE). It comes with no warranty, which matters more
than usual for software whose job is to cut off your internet: read
[docs/03](docs/03-installing-safely.md) before installing it anywhere you
depend on.
