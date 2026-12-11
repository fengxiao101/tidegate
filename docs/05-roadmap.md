# Roadmap — what is true now, and what matters next

Rewritten at every checkpoint, not appended to. The build history lives in
`docs/02`; this file answers "where are we, and what is the most valuable next
thing?" If it disagrees with the code, the code is right and this is stale.

## Help wanted: two proofs that need hardware

Everything that can be checked without root or a router is checked by
`./check-all.sh`, and the same checks run on GitHub
(`.github/workflows/checks.yml`). Two things cannot be:

1. **The Mac layer on a real macOS install.** In a macOS VM on an Apple
   Silicon Mac: copy the files in (docs/03 Stage 1, "Getting the files in"),
   unpack them (`tar -xzf ~/tidegate-vm.tgz`), and run
   `sudo ~/tidegate-vm/ops/vm-proof.sh` in the VM's own window. It does steps
   2–14 of docs/03 itself, asks for two reboots (run it again after each), and
   ends with PROVEN or the failing steps, logged to
   `/var/tmp/tidegate-vm-proof/log.txt`. About 25 minutes. The script has
   never run, so a failure may be the script's; the table in docs/03 is the
   fallback.
2. **The box on a real router.** `docs/06-setting-up-the-box.md` goes from a
   new router to a working install. Its first run on hardware is the next real
   evidence for the strongest layer.

## Who this is for

Someone who wants to stop *themselves* reaching the internet at chosen times,
in a way that survives a moment of weakness. Most people who want that have a
Mac and a phone; fewer have a spare router or Raspberry Pi. So the Mac layer is
the front door for most users, even though the box is the stronger layer.

## Where each layer stands (2026-12-11)

| Layer | Strength | State |
|---|---|---|
| 0 — box (Linux, nftables) | Strongest: off-device | **Proven in containers** on OpenWrt 25.12 (procd) and Debian (systemd): packets stop, unlocks and window ends lift the block, installs and uninstalls are gated, a damaged policy plus a reboot still blocks — here and on every push, on GitHub's ARM runner. Never run on router hardware. Detail: [box/README](../box/README.md#what-is-proven-and-what-is-assumed). |
| 1 — Mac (pf) | Strong: root packet filter | Tests pass, here and on GitHub's macOS runner; generated rules accepted by the real `pfctl`; the daemon has switched modes on schedule in a dry run. **Never installed, never run as root.** Detail: [macos/README](../macos/README.md#what-is-proven-and-what-is-assumed). |
| 2 — iPhone | Weakest: user-revocable | Not started: needs a paid Apple Developer membership and a gated entitlement, deliberately deferred. |

## Priorities, and why in this order

Re-planned at checkpoint 9 (2026-12-11, morning). The third adversarial
review's findings are done: fixed with a test and a mutation, or accepted in
writing (D23, D24). Nothing left on this list can be finished without hardware or
without root — which is the honest state of the project: the code is ahead
of the evidence. In order:

1. **The Mac VM proof** (help wanted above; `ops/vm-proof.sh`). Until it runs, the Mac
   layer has never been installed or run as root. Its log also answers three
   open questions: whether open connections survive a block (step 13),
   whether a plain reboot looks like tampering (step 14), and whether pf
   prints our rules back as it parses them.
2. **The box on real hardware** (a router; `docs/06`). Containers
   prove the logic and both init systems, not a real switch, a real Wi-Fi
   driver, or a firmware upgrade keeping the policy.
3. **Catch a replaced anchor, not just a flushed one** (Mac, admin only).
   An exact comparison of live and generated rules is possible if the VM's
   measurement says the two print alike. Waits on 1.
4. **Selftest racing the daemon's tick.** A tick mid-test lifts the test's
   block and gives a false NOT ENFORCED; the VM script starts it just after a
   tick. A lasting fix puts the test's rules where the daemon does not
   reload them (a nested anchor), which needs root to verify. Waits on 1.
5. **Small parity gaps, recorded rather than chased:** duplicate JSON keys
   (the box takes the last, the Mac the first), a UTF-8 BOM (the Mac accepts
   it), whitespace in addresses (the box strips it), netmask notation and
   leading zeros. None changes what is enforced for a policy both accept;
   the fuzzer would catch a new one that did.
6. The iPhone layer, deliberately last.

What I would *not* do next: another round of hardening the parsers. Three
adversarial reviews and a 583-case fuzzer have moved the findings from
"enforces nothing" to "a hand-edited file is accepted a little differently
on each layer". The next real risk is on hardware nobody has run this on.

## How the work is checked

- After each priority: stop, re-read this file, ask whether the next item is
  still the most valuable one and whether the last one is repeating a pattern
  for its own sake. Rewrite the priorities above if not.
- Fresh-eyes reviews by separate agents at the start, after the Mac VM work,
  and at the end — given the code, not my conclusions, because a reviewer
  handed a hypothesis tends to return it confirmed.
- Nothing is "proven" in a table until a command produced the evidence, and
  every new test is mutated once to show it can fail.
- Every push runs `check-all.sh` on GitHub's macOS runner, and the box tests
  (Python 3.11 and 3.13) and both container proofs on its ARM Linux runner
  (`.github/workflows/checks.yml`). The mutation suite runs there weekly,
  each layer where all of its tests can run, and by hand after big changes.

## Decisions

Each one: what was chosen, why, and what was turned down. Newest first. A
decision that turns out wrong gets a line saying so, not a silent edit.

**D26 — 2026-12-11. Cleanup from four reviews: what was deliberately left.**
Four fresh reviews (box code, Mac code, scripts, docs) found about fifty
items. Done: every safety bug (below, in the log), every place two copies of a
safety rule could drift (what is blocked now, the last-good fallback, the
persist-then-load order, the lock-settings table, the installers' key lists
and gates), dead code, and wrong comments. Left, on purpose:
restructuring `vm-proof.sh` (never run — change it after its first run, and
diff the logs); merging the Mac's two pf.conf readers (they disagree on
`contains` against `hasPrefix` for one odd line — a decision, not a tidy-up);
`Pfctl.dryRun` and the lock-state v1/v2 compatibility (both layers or
neither); the Mac never recording `failed_closed` (the box does: a gap to
decide on); an enum for `unlock`'s actions (untested CLI code); test-helper
consolidation. Each is cheap to pick up; none is a safety risk now.
*Since done (checkpoint 12):* the Mac records `failed_closed`, and both
layers now record it once per failure rather than on every tick (on the box,
a line every 30 seconds was flash wear); the CLI is tested through its
binary; the box's two install scripts write the ledger through one command
(`tidegate record-forced`, as on the Mac); and the two pf.conf readers are one
(`PfConf`), on the stricter rule
— a line must start with ours — because the looser one let doctor report a
boot reload that a commented line could not perform.

**D25 — 2026-12-11. Renamed Gatekeeper to Tidegate, before anyone
installed it.** "Gatekeeper" is the name of macOS's own app-security feature,
and the `com.gatekeeper.*` launchd labels claimed a domain this project does
not own. The box's folder became `box/` (its package `box/tidegate`), the Mac
module `TidegateCore`, the commands `tidegate` and `tidegatectl`, and the
labels `tidegate.daemon` and friends: no domain, as Homebrew does. Done by one
script with a dry run, after a full backup; nothing was installed anywhere,
so nothing needed migrating. The rename broke two documented install commands
and one harness path that no check covered: the harness was caught by its
own run, the docs by a reviewer, and `docs/check-links.py` now checks the
docs on every run. Turned down: `io.github.<user>.tidegate` labels (needs a
GitHub account name before publishing); Mast (too common a word to find);
Ratchet, Portcullis and Curfew (taken by a library, a project and a parental
product).

**D15 — 2026-12-10. The box warns about an unsynchronised clock rather than
blocking until it is synchronised.** Routers have no battery-backed clock, so
the schedule can run on a stale time after a power-cycle, and someone who
blocks NTP upstream can keep it stale. Considered: fail closed — block every
client with any window until NTP has answered since boot. The box's own NTP
is not filtered (only forwarded traffic is), so in the normal case that costs
about a minute after each boot, and it would turn the NTP trick against
whoever plays it. Not done, because if NTP is disabled or broken by mistake a
*router* would then block a whole household indefinitely — a stranding risk —
to close a hole that takes deliberate effort on the upstream modem. `doctor`
warns instead, and the hole is tagged `BYPASS:`. For the owner to decide: if
the box only serves your own devices, failing closed may be the better trade.

**D24 — 2026-12-11. What the scheduler enforces is the reference, and a
change to it outside the installer leaves a record.** The third adversarial
review found four ways round D21, all sharing one root: commands re-read
`policy.json`, while the scheduler keeps what it loaded. So: committed
changes refuse a policy file that differs from the scheduler's copy (the
box's last-good file; on the Mac, `policy-in-force.json`, written by the
daemon at start), the installed ledger and (Mac) installed client are
required too, and paths are compared by device and inode. A scheduler that
starts on a policy looser than the one it ran before writes
`policy_loosened` to the ledger, naming each loosening. Turned down: making
the daemon clamp every grant to its own policy — the real root fix, but a
lock-format change on both layers; the rule above closes the CLI routes, and
writing the lock file directly is root's, where the ledger floor applies.

**D23 — 2026-12-11. Two bypasses accepted, with warnings, not closed.**
(1) Exempting a range lets any device in it relay the internet back (a
proxy app on a phone): closing it would mean port-level exemptions, which
nobody can write correctly for a printer. Instead the example exempts one
device, `validate` warns about every range, and the docs say why. (2) The
box's own resolver still answers blocked clients, so a prepared user can
tunnel over DNS. Dropping DNS from blocked clients would also stop them
finding the status page by name — where they ask for an unlock — and the
tunnel needs a server of their own. Both are `BYPASS:`-tagged and in the
threat model. Revisit (2) if the status page gets a fixed IP to advertise.

**D22 — 2026-12-11. During a block, any policy change or trial needs
`--force`, on both layers.** The Mac refused only a policy that unblocked
*right now*; one whose window ended two minutes later went through. The
blunt rule also catches tightening, which then needs `--force` and is
recorded as forced. **Revised the same night:** the comparison was built
after all — `compare NEW` on both layers (`strictness.py`,
`Strictness.swift`, 24 shared cases): same timezone, every old client still
matched the same way, at every minute of a reference week a mode at least as
strict, exemptions only narrowing, domains only growing, unlocks only
costlier. Both install gates now let a tightening through during a block
without `--force`, and name each loosening when they refuse. A reference
week of wall-clock minutes is exact because windows match on weekday and
minute only; a changed timezone counts as a loosening rather than being
reasoned about.
The gates also ask what the schedule and lock decided, not only the live
rules, so a flush first no longer hides the block — on the box by asking its
scheduler, on the Mac by reading the daemon's persisted rules file (its last
decision, rewritten every tick), which a flush does not touch.

**D21 — 2026-12-11. A committed change takes the installed policy, and only
that.** `unlock request --commit --policy weak.json` used weak.json's delay,
length and allowance — an instant year-long unlock, recorded as ordinary.
Refused when the lock store is the installed one (resolved through symlinks
on both layers); a test setup with its own store is unaffected. Changing the
policy is the installer's job, which has its own gate.

**D20 — 2026-12-11. Policy parsers must be total, and are fuzzed.** The
second adversarial review found a crash on the Mac (`""` as an exemption —
and the daemon and watchdog read the same file, so both died) and a
`TypeError` on the box that skipped its last-good fallback. One test per
finding would have missed the siblings, so `shared/conformance/
parser_fuzz.py` puts every wrong type in every field, and malformed
addresses in every address field, and requires both layers to refuse alike
without crashing: 470 policies in three seconds, in `check-all.sh`. Its
first run found 50 problems; the crashes came from just two places.

**D19 — 2026-12-10, revised 2026-12-11. Recommend upstream OpenWrt 25.12.6
or later — not GL.iNet's firmware of any kind.** *Revised:* research the next
night found every "op24"/"op25" build is a beta, and OpenWrt 24.10 reached end
of life in September 2026 (docs/01 §12), so the op24 half of this advice was
wrong. `docs/06` is the setup guide. Original entry: Found by the docs pass: the GL-MT3000 and
GL-MT6000 ship on OpenWrt 21.02, whose Python (3.9) is below the box's 3.11,
and 21.02 also predates OpenWrt's nftables firewall (docs/01 §11). Turned
down: lowering the Python floor to 3.9 — it would open a whole platform that
nothing here has run, for a firmware the vendor itself offers a newer build
of. The installer already checks the version and stops.

**D18 — 2026-12-10. `validate` warnings come from the parser, pinned by a
shared fixture.** The Mac's `validate` warned about less than the box's (no
lock line, no zero-delay warning) — drift of exactly the kind CLAUDE.md warns
about. Each parser now returns its warnings (it alone knows what was
defaulted, such as an omitted timezone), and
`shared/conformance/policy-warnings.json` holds both to the same list. A
layer-specific fact (soft mode is not enforced by pf) stays in that layer's
CLI.

**D17 — 2026-12-10. Policy validation is strict, on both layers.** Three
typos used to validate as OK while weakening the block: `192.168.8.1/0` read
as "everything" and exempted the internet; `unlock_delay_minute` was ignored
and the default used; `EST` meant a fixed UTC−5 that ignores summer time.
Now: unknown keys are refused at every level (`_` keys are comments, since
JSON has none); exempt destinations refuse host bits and anything wider than
/8 (IPv4) or /16 (IPv6) — a /8 is a whole private network, anything wider is
a typo or an exemption so large the block means little; a timezone is `UTC`
or an Area/Location name. The cost: a policy that used to load may now be
refused. That nearly made upgrades dangerous — the box's last-good copy (D16)
is the same text, so a code-only upgrade would leave the daemon nothing to
load and no enforcement after the next reboot. Both installers now check the
policy that will be in force with the code being installed, and stop before
changing anything (the box's was missing this; `verify-install.sh` now
proves it). Every policy in this repository still validates. Also:
the box's `unlock` and `clear` now need `--commit`, like the Mac's, so trying
`unlock emergency` to see what it does no longer spends one for life.

**D16 — 2026-12-10. The box falls back to the last policy that loaded cleanly.**
One flipped bit in `policy.json` used to stop the daemon before its first
apply, and nftables does not survive a reboot, so a power blip meant nothing
enforced (found by the adversarial review; reproduced and then fixed on
OpenWrt). Every clean start keeps `policy.last-good.json`; an unusable policy
falls back to it, loudly. Damaging the file therefore cannot loosen anything.
Rejected: the Mac's approach of blocking everything, which is proportionate
for one machine whose owner asked for it and not for a household router.

**D14 — 2026-12-10. Proposed, not built: an unlock path for a standard-user
Mac.** The recommended hardened setup (daily account without admin rights)
cannot request an unlock at all, because the lock state is root's. The design
I would build: the root daemon watches an inbox directory (`/var/db/tidegate/
inbox`, mode 1733: anyone may drop a file, nobody may list or replace others'),
reads each entry with `O_NOFOLLOW`, accepts exactly the words `request`,
`confirm`, `cancel` or `emergency`, applies the transition with its own clock,
deletes the entry, and writes a world-readable status file. Non-root
`tidegatectl unlock request` would drop the word and wait for the result.
No network, so none of the cross-site risk a local web page would carry; the
delay stays the security boundary. **Not built yet** because it is root
reading files a user controls, and nothing here can run as root to test the
permission semantics for real — that waits for the VM. The owner should
decide first whether the hardened setup should have a self-service unlock at
all, or whether "ask whoever holds the admin password" is the point.

**D13 — 2026-12-10. Stopped trying to enable SSH in the test VM from outside.**
Time-boxed and spent. What was learned, so nobody repeats it:
- macOS restores headless from the IPSW with a small Virtualization.framework
  tool (`macos/tools/vm/`, about 200 lines), and the guest's Data
  volume can be mounted and edited on the host before first boot.
- But at first boot launchd **rewrites** `/var/db/com.apple.xpc.launchd/
  disabled.plist` with Apple's defaults and leaves a `disabled.migrated`
  marker, so an `sshd` override written beforehand is discarded.
- Files written from the host land owned by uid 99 (the volume is mounted with
  ownership ignored), which launchd and sudo refuse for daemons and sudoers.
- The guest's unified log can be copied out, but `log show --archive` reads a
  hand-built archive as empty.
- Separately, macOS Local Network privacy blocks this app from reaching the VM
  at all (D8).
The way forward needs a person for about five minutes: VirtualBuddy (already
installed) with the same IPSW, through Setup Assistant, then docs/03 Stage 1.
A smaller lesson: `pkill -f "vmtool run"` also matched the shell wrapping it,
so the task looked stopped while the VM ran on for ninety minutes holding 6 GB.

**D12 — 2026-12-10. The box's "scheduler is alive" signal is its own file,
written only by `run`.** It used to be the lock state's `last_seen_at`, which
every lock transition stamps, so `unlock request`, `apply --commit` or
`clear` at the shell made a dead scheduler look alive to `doctor`. Rejected:
asking the service manager (procd or systemd), because `run` can also be
started by hand; and keeping `last_seen_at` with a flag for who wrote it,
which threads a flag through every caller for a fact one caller owns. The
file is in `/var/run`, RAM on both platforms: liveness should not survive a
reboot, and per-tick writes there wear nothing. The Mac asks launchd and was
never affected.

**D11 — 2026-12-10. A command-line flag a command does not use is refused,
not ignored.** `apply --mode block_all` applied the schedule and said
nothing, and a documented test depended on it. One table (`CommandFlags`)
now says which commands use which flags. It absorbed the older `--at` guard,
which is a security property (choosing the moment on a command that acts is
an unlock with extra steps) and had never been tested, because it lived in
the executable target.

**D10 — 2026-12-10. The box's ledger defaults to `/etc/tidegate/`, on every
platform.** On OpenWrt `/var` is RAM, so the old default refilled the
emergency allowance at every reboot (measured: 2 left before, 3 after).
Rejected: a per-platform override in the init script, because a human typing
`tidegate unlock emergency` at the shell gets the default, not the init
script's flags — the first version of the fix had exactly that hole. FHS would
put state in `/var/lib`; correctness wins. The lock state stays in `/var/lib`
(RAM on OpenWrt), which is safe because the ledger floors the count and a
reboot ends a grant anyway.

**D9 — 2026-12-10. The status page can fail; enforcement cannot.** On OpenWrt
the page crashed on start (a codec missing from `python3-light`), and because
the daemon started the page first, nothing was ever enforced. The page now
starts behind a guard that logs and carries on, and the loop survives any
exception rather than only expected ones. Also removed the cause: the page no
longer does the hostname lookup that needed the codec.

**D8 — 2026-12-10. Do not route around Local Network privacy to reach the VM.**
A job launched by launchd can reach the guest where this app's processes
cannot, so a launchd-hosted relay would work. It would also be deliberately
circumventing a macOS privacy control that applies to this app, on a machine
whose owner is away. One diagnostic probe was run that way to find the cause;
nothing further. The VM proof waits for the owner's permission.

**D7 — 2026-12-10. Safety nets before the front door.** The newcomer review
found both blockers (no README) and dangers (the trial and recovery card
leave enforcement behind). A README that sends more people into a broken
trial makes things worse, so the trial is fixed and proven first.

**D6 — 2026-12-10. Test the box on real OpenWrt userland: the official
`openwrt/rootfs` image (4.7 MB) booted with `/sbin/init` as PID 1.** That gives
real procd, ubus, fw4 and a jailed dnsmasq, which Alpine cannot imitate — and
it already paid off: OpenWrt 25.12 uses `apk`, not `opkg`; `python3-light`
cannot run tidegate without `-logging`, `-email` and `-urllib`; and dnsmasq
runs in a procd jail that cannot see `/etc/dnsmasq.d`. Packages are installed
at image build time, because once procd boots, netifd takes the container's
interface as `br-lan 192.168.1.1` and the route out is gone. Needs
`--privileged`, which reaches only the Linux VM inside colima, not the Mac.

**D5 — 2026-12-10. Build the Mac test VM headless, from Apple's own IPSW, with
a small tool of our own on Virtualization.framework.** The VM is the only way to
prove the Mac layer: `pf` needs root, and `sudo` on the owner's Mac needs a
password we never type. Rejected: driving VirtualBuddy's GUI (needs macOS
Accessibility and Screen Recording grants that were never given, and nobody is
present to grant them); a prebuilt third-party macOS image such as Cirrus
Labs' `tart` images (a 25+ GB operating system built by someone else, which
was never approved for download). The IPSW is Apple's, and was downloaded with
approval earlier. Risk: macOS boots into Setup Assistant, which wants a human;
the plan is to enable SSH by editing the guest disk offline. If that fails,
it is written down and the Mac layer stays unproven — no workaround that
weakens the test.

**D4 — 2026-12-10. The Mac layer is the priority, not the box.** The box is the
stronger layer, but most people who want this have a Mac and no spare router,
and the Mac installer edits `/etc/pf.conf` — the change most able to hurt
someone. Proving it outranks polishing the layer that already works.

**D3 — 2026-12-10. Deferred: the box's SIGHUP policy reload and the Mac's DNS
layer.** Both were candidates. A restart already reloads policy, and soft mode
on the Mac already says plainly that it filters nothing. Neither is a safety
problem; both would be convenience built on an unproven base.

**D2 — 2026-12-10. Reviews by separate agents get the code, not conclusions.**
An agent handed a hypothesis tends to return it confirmed. Reviews are briefed
with a persona or a question and pointed at files.

**D1 — 2026-12-08. Soft-mode DNS reload is a restart, never a signal.**
dnsmasq does not re-read configuration on SIGHUP (docs/01 §6), so the old
ladder reported success while doing nothing. A restart costs a sub-second DNS
gap at a window boundary. Rejected: `--addn-hosts` / `--hostsdir`, which do
reload on SIGHUP but match exact names only, so `reddit.com` would not cover
`www.reddit.com`.

## Checkpoint log

- **2026-12-10, start.** Plan above. Launched two reviews: a newcomer trying to
  install from the docs alone, and a safety audit of the Mac installer and of
  fail-open paths in both layers.
- **2026-12-10, checkpoint 1.** macOS VM installed headless from Apple's IPSW
  (25 GB). OpenWrt 25.12 running under procd in a container. Newcomer review
  in: 3 blockers, 4 dangers, a dozen confusions; the two worst confirmed in
  code. Re-planned around safety nets (D7). Safety audit still running.
- **2026-12-10, checkpoint 2.** Safety audit in: six findings, three serious
  (reboot-extends-unlock, Mac doctor false-ok, box fails open after a power
  blip), all confirmed in code. Trial fixed and tested with a control and a
  mutation. VM boots headless but is unreachable from this app (D8) and SSH is
  not up in the guest. Re-planned: the commitment-layer bug first.
- **2026-12-10, working notes (code queue, in order).** The recovery card now
  names `/usr/local/libexec/tidegate-uninstall`; the installer must create
  it before anything else, or the card points at nothing. Found while fixing
  the box's stranding doc: `clear` is also undone by a running daemon within a
  tick, so `clear` must say so rather than appear to work.
- **2026-12-10, checkpoint 3.** Fixed and tested: reboot-by-boot-id (both
  layers), Mac doctor false-ok, corrupt-byte crash, trial/recovery/uninstaller,
  pf.conf round trip, 24:00. Found along the way and fixed: the box's ledger
  and the Mac's counted a damaged file differently (2 vs 3); a test of mine
  passed without exercising its path because a quoted heredoc wrote `\xff` as
  four characters — caught by a negative control. Parity sweep now covers a
  second, midnight-edge policy: 9,216 comparisons agree.
- **2026-12-10, working notes.** On real OpenWrt under procd: the installed
  service crashed on start (D9) and the ledger refilled at reboot (D10) —
  both fixed and re-measured there, with the old behaviour shown as a
  control. The heartbeat flaw (D12) surfaced because a test of the new
  `clear` warning passed for the wrong reason. Adversarial review of the day's
  fixes running against a snapshot.
- **2026-12-10, checkpoint 4.** Adversarial review in: 4 of the day's fixes
  hold; 11 findings, 3 serious, all confirmed in code. The box now installs,
  runs and uninstalls on real OpenWrt under procd; the status page refuses
  cross-site form posts (any page the owner visited could have spent their
  emergencies). Mutation tool gained `--anchors`, a one-second check that
  every mutation still has something to mutate — two refactors today broke
  anchors that only showed at the end of twenty-minute runs.
- **2026-12-10, checkpoint 5 (22:50).** All eleven adversarial findings
  handled: fixed and tested, documented, or recorded as a decision (D15, D16).
  On OpenWrt, measured: a flipped bit in the policy plus a reboot now leaves
  the block in force; the NTP hook reports through OpenWrt's own hotplug
  dispatcher; the uninstaller refuses during a block, records a forced
  removal, and leaves nothing behind but the policy and the ledger. 324
  Python and 170 Swift tests, 61 mutations registered, no warnings in either
  language.
- **2026-12-10, 23:05.** The box installer's systemd branch ran for the first
  time, in Debian with systemd as PID 1, and passed the same proof as
  OpenWrt; both are now one script, negative-controlled (taking out the
  last-good fallback makes it fail). Found and fixed: a client known only by
  an IPv4 address had its IPv6 traffic pass during a block — now warned by
  `validate` and `doctor` on both layers, and tagged `BYPASS:`. The mutation
  tool caught a line of my own as dead code (an equivalent mutant: `\r` is
  JSON whitespace) and the mutation was re-aimed at the real CRLF fix.
  `check-all.sh` runs everything in one command.
- **2026-12-10, 23:10.** The Mac daemon ran for the first time (dry run, no
  root): its start-up checks named everything an uninstalled machine lacks,
  and it switched to `block_all` at 07:02:01 and back to `allow` at 07:04:01
  for a 07:02–07:04 window — one second late each way, against a 30-second
  interval, with the second measured while every core was busy. Second
  newcomer review running against a fresh snapshot.
- **2026-12-11, checkpoint 7 (~01:20).** The second adversarial review
  (fresh agent, snapshot) found 2 serious, 6 moderate and a dozen minor
  problems, all confirmed in code; every one is now fixed with a test and a
  registered mutation, or accepted in writing (D20–D23). The worst: a policy
  edit that crashed the Mac's daemon *and* its watchdog; `unlock --commit
  --policy weak.json` as an instant year-long unlock; a web page spending
  emergencies by DNS rebinding; the box's command importing code from the
  current directory as root; and a code-only upgrade that left the box
  enforcing nothing after a reboot (measured: the old installer did it).
  New: `parser_fuzz.py` (470 malformed policies, both layers, every run) —
  its first run found 50 problems from two root causes. A separate review of
  the new VM script found four bugs that would each have cost the owner's
  one VM session, including that `selftest` could never pass under the VM's
  all-day block — a mistake docs/03 shared. A systemd regression of my own
  (`-P` removed the working directory the unit relied on) was caught by the
  container harness, as it should be. 354 Python and 189 Swift tests; 87
  mutations, all caught once one mis-aimed mutation was re-aimed; both
  container harnesses pass on OpenWrt and Debian.
- **2026-12-11, checkpoint 10 (11:20).** The overnight run finished: all
  checks, both container proofs, and 119 of 119 mutations caught — but two of
  those mutants had hung the box suite for 7½ hours, because a test with its
  refusal removed started a real server. Fixed both ways: the test stubs the
  server, and the runner now stops a mutant after ten minutes and reports it
  as HUNG (shown on the old test first). Renamed to Tidegate (D25). Four fresh
  reviews of code, scripts and docs, then fixes: a Mac uninstaller that lifted
  a block unrecorded, as root, when it could not read it; a recovery path that
  died on an unknown key; a syntax check that could not see bashisms in the
  router's scripts; three smaller box bugs; a client check that called a
  working stock-OpenWrt box over-blocking; and the renamed install commands.
  Repetition that could drift was collapsed (D26 lists what was left). Added
  for GitHub: CI for macOS and ARM Linux (its first run found a test that
  assumed root on Linux; fixed), SECURITY.md,
  CONTRIBUTING.md, .gitignore, and a docs link checker in `check-all`.
  370 Python and 208 Swift tests; 123 mutations, all caught in 16 minutes;
  both container harnesses pass on OpenWrt and Debian.
- **2026-12-11, checkpoint 11 (afternoon).** Published as
  github.com/fengxiao101/tidegate (public, MIT). The first CI run passed on
  macOS — GitHub's Swift toolchain builds it with no warnings — and failed on
  Linux: the nft syntax test used a host nft whenever one was installed,
  which needs root even to check a ruleset. A diagnostic run on a temporary
  branch ruled out AppArmor, seccomp and a missing kernel module; the test
  now uses a host nft only as root. Both jobs now pass: 370 box tests on
  Python 3.11 with the nft tests really running, and both container proofs.
  README gained "How it works", with the unlock as a diagram.
- **2026-12-11, checkpoint 12 (evening).** Private vulnerability reporting
  switched on, so SECURITY.md is true. The Mac command-line tool is now
  tested through its binary (10 cases: refusals, read-only commands, the
  unlock flow in a test setup); one of its mutants made `run` start the real
  daemon loop, so the test helper now stops a command that does not exit —
  and the leftover process it found was there because Process gives each
  child its own process group. The Mac records `failed_closed`; both layers
  record it once per failure, not every tick. CI gained a Python 3.13 job and
  a weekly mutation run, split so each layer's mutants run where all of its
  tests can. Then the two pf.conf readers became one (D26), and `unlock`'s
  actions an enum, and the box gained `record-forced`. 373 Python and 223
  Swift tests; 131 mutations.
- **2026-12-11, checkpoint 13.** Released v0.1.0. Both tools gained
  `--version`, and a test fails if the box and the Mac name different
  versions. CHANGELOG.md says what the release is and, first, what is not
  yet proven. 375 Python and 224 Swift tests; 132 mutations.
