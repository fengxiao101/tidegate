# Tidegate

[![checks](https://github.com/fengxiao101/tidegate/actions/workflows/checks.yml/badge.svg)](https://github.com/fengxiao101/tidegate/actions/workflows/checks.yml)

Stop **yourself** reaching the internet at times you choose — in a way that
holds up when you'd rather it didn't.

Most blockers are a switch you can flip back in ten seconds. This one is built
the other way round: the block is enforced by a packet filter (or a separate
box on your network), unlocking takes a wait you cannot shorten, emergency
unlocks are limited for life and recorded, and every way around it that we
know of is written down rather than hidden.

It is for one adult restricting their own access, who is comfortable with a
terminal, `sudo` and editing a JSON file. It is not parental control and not
a way to restrict other people — though a box on your network blocks every
device its policy names, so say so to anyone who shares it.

> **Status, honestly (December 2026).** Not ready to install on a Mac you rely
> on. The Mac layer passes its tests but has **never run as root on a real
> install**: that proof is a VM script nobody has run yet
> ([help wanted](docs/05-roadmap.md#help-wanted-two-proofs-that-need-hardware)).
> The box layer is proven in Linux containers, including real OpenWrt
> userland, but not yet on router hardware. There is no iPhone app. Current
> state and priorities: [`docs/05-roadmap.md`](docs/05-roadmap.md).

## If it cuts you off

Nothing here changes your system without root (`sudo`) and `--commit`; a first
install on a Mac should use `--trial`, which takes the block off by itself at
a deadline. If a block strands you anyway:

- **Mac:** [the recovery card](docs/03-installing-safely.md#5-the-recovery-card).
  Print it before installing: you cannot read it on a blocked Mac.
- **Box:** [If the box strands you offline](box/README.md#if-the-box-strands-you-offline).

## How it works

- **One schedule file** names your devices and the times each is blocked.
  Both layers read the same file and are tested against the same fixtures
  (`shared/conformance/`), so they agree minute by minute.
- **A packet filter enforces it, not an app.** On the box, nftables drops
  the blocked devices' traffic as it passes through. On the Mac, a root
  daemon reloads pf rules every 30 seconds, and a watchdog job takes over if
  the daemon stops.
- **Unlocking costs time.** Asking starts a wait you cannot shorten;
  rebooting restarts it rather than skipping it. Confirm within a few minutes
  of the wait ending, or start again. Emergency unlocks skip the wait but are
  limited for life. With the default settings:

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

- **Everything is recorded.** Unlocks, emergencies, forced removals and rules
  removed behind its back go into an append-only ledger, which also keeps a
  deleted lock file from refilling the emergencies.
- **Changing your mind is gated.** During a block the installers accept only
  a policy at least as strict at every minute of the week; anything looser,
  or uninstalling, needs `--force`, which is recorded.
- **It fails closed.** A damaged policy, a crash or a reboot leaves the block
  in place and says so: a blocker that quietly stops blocking is worse than
  none.

## Which part is for you

| You have | Use | How strong |
|---|---|---|
| A Mac | **Layer 1** — a root daemon driving macOS's `pf` firewall | Strong, as long as the account you use every day is *not* an administrator. If you have the admin password, you can always undo it — see [the honest limits](docs/03-installing-safely.md#0-read-this-paragraph-first) |
| A spare router running OpenWrt (e.g. a GL.iNet travel router, reflashed: its stock firmware is too old) | **Layer 0** — a box between your devices and the internet | Strongest: it is not on the device you are trying to resist, so nothing on that device can turn it off — as long as it is the only way your devices reach the internet |
| An iPhone | **Today: Screen Time.** Turn on Downtime and give the Screen Time passcode to someone else. There is no app here yet (Layer 2), and Apple gives no app the power to really disconnect a phone | As strong as the person holding the passcode |

A daily account without admin rights has a cost: it cannot unlock (unlock
needs `sudo`) or run the recovery card. Both need the admin account's
password. How to set it up:
[docs/03 §0](docs/03-installing-safely.md#0-read-this-paragraph-first).

Most people should start with the Mac layer **in a VM** (it needs an Apple
Silicon Mac, and you would be the VM script's first run), then add the box
when they want something their laptop cannot argue with.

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

To watch the box layer actually block packets — two Linux containers, about
ninety seconds. It installs two Homebrew tools and runs a small Linux VM
(colima, 2 GB of memory while it runs); the blocking happens inside that VM,
never on your Mac's own network:

```bash
brew install colima docker && colima start --cpu 2 --memory 2 --vm-type=vz
box/ops/verify-in-containers.sh
colima stop          # when you are done: frees the memory
```

## Your schedule

One JSON file describes your devices, when each is blocked, and what an unlock
costs. Both layers read the same file. Start from
[`shared/example-policy.json`](shared/example-policy.json) and read
[`docs/policy.md`](docs/policy.md) — every field, and what each mode does on
each layer. Always check an edit before installing it:

```bash
macos/.build/debug/tidegatectl validate --policy my-policy.json      # or, for the box:
(cd box && python3 -m tidegate --policy ../my-policy.json validate)
```

## Installing for real

- **Mac:** [`docs/03-installing-safely.md`](docs/03-installing-safely.md).
  Read §0 first. Test in a VM, then on a spare disk, then on your Mac — always
  with `--trial`, which takes the block off by itself at a deadline. **Print
  the recovery card (§5) before you start**; you cannot read it on a blocked
  Mac.
- **Box:** [`box/README.md`](box/README.md). It only works if
  your devices cannot reach the internet another way: **turn off your main
  (ISP) router's Wi-Fi, or change its password to one you don't know**, and
  remember its wired ports. The documented route is a router running
  upstream OpenWrt — [`docs/06-setting-up-the-box.md`](docs/06-setting-up-the-box.md)
  goes from a GL.iNet box to a working install. A Raspberry Pi can run the
  software, but making a Pi into a router is setup this project does not
  document yet. Once installed, the box has a
  `tidegate` command; its `apply`, `unlock` and `clear` only say what they
  would do until you add `--commit`.

## What it cannot do

- **Anyone with administrator rights on a device can undo enforcement on that
  device.** That is why the box exists, and why the Mac layer is meant for an
  account without admin rights.
- **A device can leave your network** — mobile data, a neighbour's Wi-Fi, a
  hotspot — and the box cannot follow it.
- **"Soft" mode is DNS filtering, and DNS-over-HTTPS walks straight past it.**
  It is a speed bump, never enforcement. `block_all` is the real block.
- Every known bypass is tagged `BYPASS:` in the code, with what it costs.

## Requirements

- Mac layer: macOS 14 or newer, and a Swift 6 toolchain (Xcode, or the Command
  Line Tools) to build it. Trying it safely first needs an Apple Silicon Mac
  (for a macOS VM) or a spare external disk (docs/03).
- Box layer: Linux with `nftables` and Python 3.11 or newer — upstream
  OpenWrt 25.12.6 or later (tested in containers built from its official
  image, not yet on a router) with at least 128 MiB of flash, or a Debian /
  systemd machine already set up as a router. Packages and setup:
  [docs/06](docs/06-setting-up-the-box.md). Not GL.iNet's own firmware, nor
  OpenWrt 24.10 or older (end of life, or Python too old: docs/01 §11–12).

## Changing the code

```bash
./check-all.sh                  # every test, static check and parity sweep, ~1 min
./check-all.sh --containers     # plus real nftables in Linux containers
./check-all.sh --mutations      # plus the negative controls, ~20 min
```

The two layers are separate code that must agree, so the rules they share —
schedules, the unlock state machine, policy errors, how the ledger is read —
live as fixtures in `shared/conformance/`, and both test suites run them. The
mutation check breaks each important property on purpose and fails if no test
notices: a test that cannot fail has happened here more than once.

Every push and pull request runs the same checks on GitHub: `check-all.sh` on
macOS, and on ARM Linux the box tests (Python 3.11 and 3.13) and both
container proofs. The mutation suite runs there every week. See
[CONTRIBUTING.md](CONTRIBUTING.md) before sending a change.

## Layout

```
README.md          you are here
docs/policy.md     the schedule file, every field
docs/03-…          installing the Mac layer without stranding yourself
docs/06-…          setting up the box on a router
docs/05-roadmap.md what is true now, what matters next, and why
docs/01, docs/02   research (with sources) and the design and its history
docs/04-…          the iPhone layer's entitlement request (not started)
macos/             Layer 1: tidegatectl (Swift), installer, uninstaller
box/               Layer 0: the box (Python), service files, test harnesses
shared/            the example policy, and the test fixtures both layers obey
check-all.sh       every check in one command
.github/           the same checks, run on GitHub
SECURITY.md        reporting a way around the block
CONTRIBUTING.md    the checks to run, and the rules that matter most
CHANGELOG.md       what each release changed
LICENSE            MIT
CLAUDE.md          instructions for the AI assistant that helps build this
```

## License

MIT — see [LICENSE](LICENSE). It comes with no warranty, which matters more
than usual for software whose job is to cut off your internet: read
[docs/03](docs/03-installing-safely.md) before installing it anywhere you
depend on.
