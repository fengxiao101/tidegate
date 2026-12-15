# Layer 1 — the macOS blocking engine

This directory is the engine under Tidegate's planned menu bar app. It blocks
the Mac it runs on using the firewall built into macOS. The command-line tool
is currently how developers exercise and verify that engine; it is not the
intended user experience.

The finished product should behave like a small utility such as Caffeine:
one obvious **Pause Internet / Resume Internet** control, with schedules and
locked sessions available only when wanted. The product flow and the boundary
between the app and this privileged service are in
[`docs/07-menu-bar-app.md`](../docs/07-menu-bar-app.md).

Stronger than the iOS layer (root packet filter, no user-revocable
entitlement) and weaker than the box (anyone with root here can remove the
rules). Its one real advantage over the box: **the enforcer and the blocked
machine are the same computer**, so it can prove the rules stop packets
instead of only reporting what it intended.

**Before installing this developer preview anywhere, read
`docs/03-installing-safely.md`.** It
covers the throwaway VM to try it in first, the recovery card to print, and
the one decision that determines whether any of this has teeth (whether the
person being blocked holds root).

```
Sources/TidegateCore/   policy, schedule, pf rules, probes — no I/O but pfctl
Sources/TidegateMenuBar/ native SwiftUI menu bar app
Sources/tidegatectl/    the CLI and the daemon loop
Tests/                  `swift test`, incl. the shared conformance fixtures
ops/                    plists, install.sh, uninstall.sh, the trial job
```

## Build and try it

```bash
cd macos && swift build
.build/debug/tidegatectl validate --policy ../shared/example-policy.json
```

Build and open the menu bar app:

```bash
ops/build-app.sh
open .build/Tidegate.app
```

Until the service is installed, it shows **Not set up** and a **Set Up
Tidegate** button. That button asks for an administrator password once and
runs `ops/app-setup.sh` as root: install with a 15-minute `--trial` armed,
`selftest --commit` to prove a block stops packets, then keep the install or
uninstall it again. `ops/app-setup.sh --dry-run`
prints the plan without root.

Once installed, the app writes only a quick-pause request, wakes the daemon
with a Darwin notification, and waits for the daemon's root-owned status file
before showing **Internet paused**. If no confirmation arrives within 10 s, or
the status goes 90 s without an update, the menu says **Not responding**
rather than guessing. Quick pause keeps localhost and private-network
destinations available; scheduled and locked blocks retain the stricter
existing rules.

The on-demand gate ([docs/08](../docs/08-on-demand-gate.md)), built on pf.
It is built and tested but has never run as root:
- `tidegatectl presence` shows what the gate sees: idle time, attention
  (video, calls, audio) and the verdict. Read-only, no root.
- The menu's **Turn On Tidegate**, **Trust** and **Pair** talk to the daemon
  over XPC. The daemon accepts only the exact app Set Up pinned, and only
  the user at the screen.
- **From the command line (root):**
  - `sudo tidegatectl gate on|off|trust|untrust|status --commit`;
  - `tidegatectl pause on [MINUTES] | off`;
  - `tidegatectl pin-app /Applications/Tidegate.app` after a rebuild;
  - `gate strict on|off`: closed even while you are here, each new server
    opened on demand (about a second's delay each; docs/08 §6.5);
  - `gate away MINUTES`, a test switch that only makes the gate stricter.

  Each is a dry run unless `--commit`.
- **While you are here** the gate is open. It opens within 0.1 s of your
  first input.
- **While you are away**, the daemon hears each blocked connection on
  `pflog0`, finds the program in the kernel's socket tables, and opens just
  that server for apps you use, work you started and macOS essentials.
  Unknown programs are refused. Open connections are never cut.
- **The daily report** ([docs/08 §13](../docs/08-on-demand-gate.md)): pf
  logs every connection; the daemon names each one's program and keeps the
  day in `/var/db/tidegate/traffic/` (root only, 14 days). The menu shows it
  and notifies each morning. From the command line:
  `sudo tidegatectl report [simple|technical|json] [yyyy-MM-dd]`.

Debug builds can draw every menu state, and the report window, to PNGs,
since most of them need a root service to reach:
`swift run TidegateMenuBar --snapshot /tmp/menus`.
`swift run TidegateMenuBar --narrate-sample` prints the on-device AI's
summaries of a sample day.

| Command | What it does |
|---|---|
| `validate` | Check the policy and show what it means |
| `status` | What mode this Mac is in right now |
| `rules` | Print the pf rules for right now (`--mode` to override the schedule) |
| `apply` | Load them. **Dry run unless `--commit`** |
| `doctor` | Are the rules right, is pf on, will they be evaluated, and do they match what the schedule wants now? Without root it exits 3, "inconclusive" |
| `probe` | Can this machine reach the internet? |
| `report` | The daily traffic report, simple, technical or JSON (root) |
| `selftest` | **Prove** packets stop. `--commit` needs root and briefly cuts the network |
| `run` | Scheduler loop for launchd. Refuses to start without `--commit` or `--dry-run` |
| `unlock` | The commitment layer: `status`, `request`, `confirm`, `cancel`, `emergency` |
| `log` | Recent lock events from the append-only ledger |
| `trust` | Can anyone but root change the files we obey? |
| `paths` | Where the installer puts things. `ops/install.sh` reads this rather than keeping its own copy |
| `pfconf` | `add` or `remove` our lines in a copy of `/etc/pf.conf`, printed. The installer and uninstaller both use it, so what one adds the other removes exactly |
| `blocking` | Is a block in force? Yes if the live rules block, or if the schedule and lock say so for the installed client and the policy the daemon loaded (when those cannot be read: the daemon's persisted rules file). A flush changes only the first. Exit 0 yes, 1 no, 2 cannot tell. The scripts' gate; as root they treat "cannot tell" as yes |
| `record-forced` | Note a forced install or uninstall in the ledger. Used by the scripts |

A flag a command does not use is refused rather than ignored: `apply --mode
block_all` used to run the schedule as normal and say nothing.

`unlock` mirrors the box's `tidegate unlock` action for action, and the state
machine is the same code path in both layers (`shared/conformance/lock-cases.json`
is the shared spec). Getting out early takes two deliberate acts separated by a
wait you cannot shorten:

```bash
CTL=/usr/local/libexec/tidegatectl                 # installed here, deliberately not on PATH
sudo $CTL unlock request --client laptop --commit  # starts the wait
sudo $CTL unlock status  --client laptop           # how long is left
sudo $CTL unlock confirm --client laptop --commit  # inside the window
```

Miss the confirm window and the request dies; starting over costs the full
delay. A request is accepted only while a block it would lift is on, and is
dropped if that block ends first, so the wait cannot be served in advance. `unlock emergency` skips the wait, is counted for life, and is recorded
in `/var/db/tidegate/audit.jsonl`. That ledger is append-only and is *half of
the count*, not a copy of it: the number in force is the higher of the ledger
and the state file, so deleting `lock.json` to get your emergencies back does
not work, and `doctor` and `unlock status` both report that it was tried.

Every command that asks about this Mac's block — `status`, `rules`,
`apply`, `doctor`, `selftest`, `unlock`, `run`, `watchdog` — needs `--client
KEY`, naming which client in the policy this Mac is. It is not inferred: a laptop has several
interfaces and its addresses change, so guessing would be wrong in a way that
silently stops the block.

## Install

```bash
swift build -c release
ops/install.sh --client laptop --policy /path/to/policy.json            # the plan
sudo ops/install.sh --client laptop --policy /path/to/policy.json --trial 30 --commit
```

Without `--commit` it prints the whole plan and changes nothing. Read it
first. It opens by saying what your policy blocks **right now** — if
committing would cut the network immediately, it says so in capitals — and it
shows the exact lines it will add to `/etc/pf.conf`.

`--trial 30` arms a job that takes enforcement off again in 30 minutes: the
daemon, the watchdog, both of their launchd plists, and the rules. Use it for
a first install; `doctor` fails for as long as it is armed.

To change the schedule later, run the installer again with the new policy.
During a block it takes only a stricter one, and refuses a `--trial` too:
[docs/policy.md, "Changing the schedule after installing"](../docs/policy.md#changing-the-schedule-after-installing).

The installer also puts the uninstaller at
`/usr/local/libexec/tidegate-uninstall`, so removing it never depends on
this repository still being on the machine.

### The two things to understand about pf

**1. An anchor the main ruleset doesn't reference is loaded and never
evaluated.** `pfctl -a tidegate -sr` lists the rules while zero packets are
filtered. So installation adds two lines to `/etc/pf.conf`:

```
anchor "tidegate"                                       # evaluate them
load anchor "tidegate" from "/etc/pf.anchors/tidegate"  # and at boot
```

**2. macOS boots with pf disabled.** `/etc/pf.conf` is loaded at startup by
`com.apple.pfctl` with `-f` and no `-e`, and its own header says so: *"PF will
not be automatically enabled."* So the `load anchor` line does not close the
reboot window — it only puts the rules in place. Nothing filters until
something calls `pfctl -E`, and that reference is kernel state that dies at
every reboot. The daemon re-takes it on **every tick**; `doctor` checks
`Status: Enabled` as a check in its own right. A dead daemon means no
enforcement at all, not stale enforcement.

Two consequences worth keeping in mind:

- `pfctl` treats a **missing** anchor file as fatal for the entire config —
  not just ours, Apple's `com.apple/*` anchors too. So the order is: create
  the file, *then* edit pf.conf. `uninstall.sh` reverses it. Don't delete
  `/etc/pf.anchors/tidegate` by hand while pf.conf still mentions it.
- An OS update can rewrite `pf.conf` and quietly drop both lines. `doctor`
  checks for exactly this; run it after every macOS update.

### Why the block rule is `quick`, and last

`pf.conf(5)`: a matching `quick` rule is final and "abort[s] the evaluation of
the rules in other anchors and the main ruleset". Without it our block would
only be the last match *so far*, and a `pass` in any anchor evaluated after
ours — including ones macOS services insert at runtime — would let the packet
out. So the generated ruleset is first-match-wins: rails and exemptions first
as `pass out quick`, then `block drop out quick all` as the final line.

The mirror image is a hole we cannot close: a `pass ... quick` evaluated
*before* our anchor is final too. `doctor` lists any it finds.

## Recovery

The commands are on [the recovery card](../docs/03-installing-safely.md#5-the-recovery-card),
with the Recovery Mode path for a Mac that comes up blocked. Print it. The
one rule to remember: stop **both** jobs before flushing the rules. The
watchdog reloads them whenever the daemon is not running, so a flush while
either job is alive is undone within a tick.

Stopping the jobs leaves their plists in place, so a reboot starts them
again. The way out for good is `sudo /usr/local/libexec/tidegate-uninstall
--commit` (`--force` if a block is live, which is recorded). It puts
`/etc/pf.conf` back exactly as it was — the lines it removes are the ones the
installer added, computed by the same code.

## Manual test procedure

Network enforcement can't be unit-tested honestly, so this part is by hand.
**Do it in a throwaway VM first** (docs/03 §2). Each step assumes the one
before passed.

1. **Policy loads.** `tidegatectl validate --policy P` — windows and clients
   read back as you intended, in the right timezone.
2. **The schedule agrees with the box.** `cd .. && python3 shared/conformance/mutation_check.py`
   then `python3 shared/conformance/parity_sweep.py` — both implementations run
   the same fixtures, the mutants prove those fixtures can fail, and the sweep
   compares the two layers every half hour across both DST transitions.
3. **Rules are syntactically real.** `swift test` runs every generated ruleset
   through the actual `pfctl -n -f`. This needs no root.
4. **Dry run reads right.** `.build/debug/tidegatectl apply --client K
   --policy my-policy.json`, and read the output. Check the exemptions are
   the ones you meant.
5. **Everything that needs root is one procedure, in docs/03** — in a
   throwaway VM first (`ops/vm-proof.sh` runs it for you), then on your Mac
   (§4). It is not repeated here: two copies of a procedure drift, and an
   earlier copy here tested the watchdog while an armed trial had told it to
   stand down.
6. **Cheats docs/03 does not cover**, once its procedure passes. Only with
   the trial disarmed (docs/03 step 8) — an armed trial makes the watchdog
   stand down, so these would pass without testing anything. `G` below is
   `/usr/local/libexec/tidegatectl`; `kick` is
   `sudo launchctl kickstart -k system/tidegate.daemon`.
    - Delete the policy: `sudo cp /etc/tidegate/policy.json /var/tmp/policy.keep
      && sudo rm /etc/tidegate/policy.json`, then `kick`. It must block
      *everything* and log why, not exit. Then `sudo cp /var/tmp/policy.keep
      /etc/tidegate/policy.json`: it must return to the schedule within a
      tick, without a restart.
    - `sudo pfctl -d`, wait 35 seconds, `sudo pfctl -s info` — the daemon must
      have turned pf back on.
    - Edit `/etc/tidegate/policy.json` **as a standard user**. It must be
      refused by the filesystem.
    - `sudo chmod 666 /etc/tidegate/policy.json`, then `kick`. It must refuse
      the file and say why in `/var/log/tidegate.log`. Then
      `sudo chmod 644 /etc/tidegate/policy.json` and `kick` again.
7. **Clean up** if you were only testing: `sudo /usr/local/libexec/tidegate-uninstall --commit`.
    During a block it must refuse; `--force` must work and must leave a line
    in `/var/log/tidegate.log`.

### What is proven, and what is assumed

Being straight about this, because a blocker you wrongly trust is worse than
none:

| | Status |
|---|---|
| Policy parsing, schedule, mode precedence | **Proven** — unit tests and the shared conformance fixtures (`swift test`) |
| Agreement with the box's schedule | **Proven** — both run `shared/conformance/*.json` (modes *and* countdowns); `mutation_check.py` shows every registered plausible bug is caught; `parity_sweep.py` compares the layers every half hour across both DST transitions; `parser_fuzz.py` feeds both hundreds of malformed policies |
| Countdown arithmetic across a DST change | **Proven** — hand-computed fixture cases in both layers, and the negative control confirms the wall-clock version is caught |
| Waking at a window boundary rather than up to an interval late | **Proven** — the tick arithmetic is a pure function with its own tests, and measured: the daemon's first run (dry run, 30 s interval) switched to `block_all` one second after a window opened |
| Generated pf syntax | **Proven** — every ruleset is fed to the real `pfctl -n -f` in the test suite |
| The block is `quick` and final, and is the last rule | **Proven** — asserted on the generated text, and `quick` semantics quoted from `pf.conf(5)` |
| Fail-closed on a load failure | **Proven** — tested with an injected failing `pfctl` |
| Loaded-but-not-enforcing is reported, not reported as success | **Proven** — tested with a `pfctl` that refuses to enable pf |
| Boot-persistence and anchor-reference detection | **Proven** in unit tests, against written config files |
| A missing anchor file breaking all of pf | **Proven** — reproduced with `pfctl -n -f`, and the installer refuses to create that state |
| The file-trust rule (ownership, mode, parents, sticky bit) | **Proven** — unit-tested in both languages, both directions |
| Failing closed when the policy is missing or unreadable | **Proven** in unit tests, with an injected `pfctl`; the install-time condition that decides *whether* to fail closed is not |
| Restoring a de-referenced anchor | **Proven** in unit tests, including a reload that claims success and changes nothing |
| Noticing that our anchor was emptied behind our back | **Proven** in unit tests, including the two cases that must stay silent: `allow` mode, where the anchor is legitimately empty, and a fresh install. The equivalent on Layer 0 is proven against a real kernel. |
| Whether a plain reboot looks like tampering | **Unknown.** Depends on whether the boot path fills the anchor before the daemon's first tick; step 14 of docs/03 is how to find out. |
| Rules actually stopping packets | **Unproven here.** Needs root. `selftest --commit` is written to prove it on a real install; it has never been run. |
| Boot persistence in practice | **Unproven.** The plist and pf.conf lines have never been installed. |
| The trial self-destruct firing | **Unproven.** The script and plist are generated and syntax-checked; no deadline has ever elapsed. |
| `pfctl -E` reference counting with a second consumer | **Unproven.** Read from the docs only. |
| The watchdog actually firing | **Unproven.** The job is generated and syntax-checked; launchd has never run it. |
| Whether an already-established connection survives a new block | **Unknown.** `selftest` holds one connection open across its own block and reports it; docs/03 step 13 (which `ops/vm-proof.sh` runs) measures a real download across a real block. Neither has run. |
| Whether a standard user can disable the daemon in System Settings | **Unknown.** Sources conflict; docs/03 step 15 is how to find out. |

The first three things to do on a real install are `doctor`, `selftest
--commit`, and a reboot. Until the selftest says `PROVEN`, assume nothing is
enforced.

## Why a plain LaunchDaemon, not SMAppService

`SMAppService` registration belongs to an app the owner can delete, and it
runs in the user's session. This has to run as root, before and independently
of any login. The cost is that installation touches `/Library/LaunchDaemons`
and needs `sudo` — which is the right trade here, because the adversary is the
owner and a block that stops when they quit an app is not a block.

Note that a plain LaunchDaemon still appears in System Settings → Login Items
& Extensions on macOS 13+, so the GUI toggle is not fully escaped. It is one
step further away, not gone.

## Known gaps

- **The menu bar app ran as root once, in a VM (2026-12-14).** Set Up, pause,
  resume and a timed pause worked there. Localhost failed, which is now fixed
  in code; the fix, Uninstall and setup's new checks are not yet re-run in
  the VM (`ops/vm-app-proof.sh`).
- **Any process running as the user can lift a quick pause.** The request file
  is the user's, so writing `"paused": false` or deleting it ends the pause.
  That was fine for a self-control pause that can only add a block. It is not
  fine for the gate's "off": `docs/08` §7 replaces the file with an
  authenticated XPC channel (phase G1).
- **Set Up runs a script from inside the app bundle as root.** If the bundle
  sits in a folder the user can write, another program running as that user
  could edit the script before the click. Fine for a self-built app; a shared
  release should register the daemon from a signed bundle (`SMAppService`).

- **Soft (domain) mode is not enforceable here.** pf matches addresses, not
  names. `rules --mode soft` says so in the file rather than emitting rules
  that imply otherwise, and `doctor` reports it as a warning.
  `TODO(phase-3)`: a DNS layer for the Mac.
- **Deleting the lock's state file *and* its ledger** refills the lifetime
  emergency allowance. Deleting either one alone does not: the ledger is
  append-only and the count in force is the higher of the two, written back on
  the next transition. Two deliberate deletions of root-owned files is where
  prevention stops; `uninstall.sh` leaves both in place on purpose, and the
  daemon log is a third record. `BYPASS:` in
  `Sources/TidegateCore/LockKeeper.swift`.
- **A pending wait does not count down unless the daemon is running.** Reads
  reconcile transiently; only the daemon's tick writes the reconciliation back.
  The error is in the safe direction — a wait never gets *shorter* — but with
  the daemon stopped, a request made before a reboot restarts on every read.
- **Root defeats this layer**, by design of the OS. `pfctl -a tidegate -F
  rules` is one command — though the daemon puts the rules back on its next
  tick and records `enforcement_restored` in the ledger, which `doctor`
  counts. See the threat model in `docs/02`.
- **The boot window.** Between launchd starting and the daemon's first tick,
  pf is disabled and nothing is filtered. It cannot be closed from userland —
  whatever would close it is itself a launchd job.
- **The Login Items toggle**, above and in docs/03 §0. `doctor` now fails if
  the daemon is not running, whatever it believes about the watchdog. A
  configuration profile that locks the toggle may exist (docs/01 §9);
  untested.
- **A standard (non-admin) daily account cannot request an unlock**, because
  the lock state is root's. That is either the point (whoever holds the admin
  password decides) or a gap; a design for a self-service path is in
  `docs/05-roadmap.md`, D14, waiting on that decision.
- **The policy is not watched.** The daemon keeps the policy it started with,
  deliberately — re-reading it every tick would make editing the file a
  one-step unblock. To change it, re-run the installer with the new file;
  during a block it takes only a policy at least as strict everywhere, and
  anything looser needs `--force`, which is recorded.
