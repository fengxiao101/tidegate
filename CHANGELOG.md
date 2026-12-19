# Changelog

Versions follow [semantic versioning](https://semver.org). Before 1.0, any
release may change the policy format or the install layout; each such change
will be listed here.

## 0.2.0 — 2026-12-19

Tidegate becomes an on-demand internet gate for the Mac, with a menu bar
app. On, the Mac's internet is closed until something you are doing needs
it, and nothing on the internet can connect in; off, normal internet. The
self-control engine of 0.1.0 stays, tested, and hidden from the app. Why
and how: [README](README.md) and
[`docs/08-on-demand-gate.md`](docs/08-on-demand-gate.md). The entries below
are newest first.

### Found testing the end-of-pause notice (2026-12-19)

- **Settings › Go Offline closed when you pointed at it.** The menu app
  re-reads the service's status every second, and each read redrew the
  open menu even when nothing had changed, which shut the submenu. It now
  redraws only when something changed (docs/09, M14).
- The VM proof also checks that your own download is never recorded as
  refused (A10) and that the service itself recognises a trusted network
  (G2). docs/09 now says what VM runs 3 to 10, the overnight soak and the
  demo recording measured: G1, G10, G11, E1, A1, S1, S6 and W1 are
  narrowed, and E4 is fixed.
- VM run 11 confirmed A10 and G2 (53 of 54 checks). The one failure, the
  internet not back within one 5 s try after a resume, passed 18 times
  before; that check now waits up to 15 s and prints how long it took.
- The end-of-pause notice arrives: in the VM, with notifications on, a
  25-minute pause ended with "Internet pause ended" (docs/09, M8).

### Checks that pass for the right reason, and less repeated code (2026-12-18)

- The box's install proof no longer fails on a slow CI machine: every
  check that slept a fixed time now waits for what it checks, with a
  deadline, and a failure prints the service's own log.
- VoiceOver reads the menu bar icon with the card's words ("Protected",
  "Learning"), not an older wording that had drifted from them.
- `--show-state` drew Strict and the watch week without them; it now
  draws the same picture as `--snapshot`.
- Code that each layer repeated now has one definition: the box
  installer's and uninstaller's platform and service commands, the
  Python's path flags, lock summary and test helpers, and the Mac's
  address handling, JSON files, alerts, windows and test fixtures.
  Generated rulesets, blocklists and reports are byte-identical.

### A simpler, clearer menu and report (2026-12-18)

- The menu opens on one card: the state in a word ("Protected", "Off",
  "Learning"), a line saying what that means, and the switch. Below it,
  only what was stopped and the report. Trust, Strict, remote access,
  going offline, Open at Login, Check and Uninstall moved into Settings.
- Each stopped program shows its icon, a maker badge ("Unknown maker ·
  blocked") and a count; the times are in its tooltip. In the first week
  the badge names only the maker: nothing is blocked yet.
- The first week is blue and says "Learning", not green: nothing is
  blocked yet, so it must not look like protection.
- "Today's report" is one button. The report is a page now: the day and
  what it comes to, three numbers, then cards for what to check, what was
  blocked and what is good to know, with Today and Yesterday at the top.
  Its numbers are tiles with icons and a ring, each fact to check has an
  icon, a bar chart shows who went online, and the AI summary is folded.

### A more polished demo (2026-12-18)

- The demo video is re-filmed through the new menu and report, and framed
  better: menus cut out cleanly, a ring on what to look at, a drawn diagram
  of the gate closing, and a title and end card. The README opens with a
  thumbnail that plays it.

### Found while re-recording the demo (2026-12-18)

- **An updated app is offered "Pair" as soon as the menu opens.** The
  service trusts only the exact app it was set up with. After an update,
  opening the menu showed only "Couldn't communicate with a helper
  application" and no way forward.
- **The menu shrinks back when rows go or Tidegate is switched off.** It
  kept its old height, the content floating in an empty band. Whether a
  menu bar window shrinks turned out to depend on a race inside SwiftUI, so
  the menu now sets its window's height itself (docs/09, M13).
- **The report no longer calls an unused opening a refusal.** curl tries
  IPv4 and IPv6 at once; the gate opened both, curl used one, and the
  report counted the other as refused (docs/09, A10).
- **Check Tidegate… says when notifications are off.** With them off,
  the end of a pause and the daily report go unannounced without a word
  (found in the VM).
- **Pair is offered on opening the menu, whatever the state.** With
  Tidegate off, an updated app found out only when the switch was used.
- **"Would have stopped" only when nothing in the list was really
  stopped.** The list outlives a reinstall, so real blocks from before can
  sit in it during the first week.

### Found while recording the demo (2026-12-17)

- **"Stopped recently" now updates each time the menu opens.** It loaded
  only once, so it could say "Nothing yet" while Tidegate was busy stopping
  a program.
- **The menu and the daily report now count the same way.** The menu
  counted each automatic retry of a blocked connection as another attempt.
- **macOS's services reach Apple in Asia and Europe while you are away.**
  Two of Apple's three IPv6 address blocks were missing, so on those
  networks they waited until you were back.
- **The menu tells macOS's own services from general tools.** macOS's
  location service was called "a tool built into macOS", like curl.
- **The plain daily report no longer repeats a sentence.**
- **A one-minute demo video and GIF** of the real menu bar app, with the
  tools to remake them (`macos/ops/demo/`).

### Fixed after the fourth VM run (2026-12-16)

- **The service no longer runs out of file descriptors.** Every system tool
  it ran left two pipe ends open; about two hours after starting it could not
  write its rules ("Too many open files") and showed a problem. It now closes
  them, and a test fails if a run leaves any open (docs/09 E8).
- **A block now ends connections that were already open.** With the gate
  on, a connection opened while it was open kept carrying data through a
  pause or a scheduled block, because pf lets a connection it already
  tracks skip the rules. Starting a block now ends them, once (docs/09 E9).
- **`selftest` with the gate on no longer reads as NOT RESTORED.** Putting
  the rules back emptied the gate's tables until the service's next tick,
  up to 30 s of closed internet. The test now wakes the service as it
  finishes and waits for the internet to return (docs/09 E3).
- **The report names a launchd job behind a shell.** A background job that
  runs `sh -c '… curl …'` read only as "started by sh (inline code)"; it now
  adds "which launchd started (a background job)" (docs/09 A9).
- **The VM proof:** waits for the refusals to be saved before checking the
  report, clears test jobs left by earlier runs, holds its watch-week
  connection long enough to be named, and prints the evidence when the E3
  and E4 checks fail.

### The gate's first run as root (2026-12-15, in a VM)

- **Measured working:** Set Up's self-test, pause and timed pause, the gate
  opening and closing with presence, and level 3 live both ways: while
  away a download started from Terminal connected in 1 s and the same
  download from a launchd job was refused. Strict works the same while
  you are here. The remote-access and DHCP tables apply.
- **Fixed, found by it:** work you started kept going while away only if
  the very process making the connection predated your leaving, so the
  `curl` a running `brew install` starts was refused. Now the process or
  any parent below the app counts. The daily report now judges "started by
  you" the same way the gate does.
- **Fixed:** Allow was offered for Apple's general tools (`curl`); it is now
  for developer-signed programs only.
- `ops/vm-upgrade-and-prove.sh`: one `sudo` replaces the guest's install
  with this build and runs the proof.

### Things keep working (2026-12-15)

- **The watch week**: the first time the gate is turned on, it only
  watches for a week. Nothing is blocked going out; what it would have
  stopped while you were away is listed, so you can allow what you need
  first. "Start Protecting Now" ends it early.
- **"Stopped recently"** in the menu: every program the gate refused, with
  **Allow** for signed ones (administrators only) and × to keep it blocked.
  Unsigned code is never offered Allow.
- **Virtual machines** and their Mac reach each other on any network
  (docs/09 G12, narrowed). **Remote access** (SSH, Screen Sharing) can be
  allowed from anywhere, off by default. **A Mac on a modem** with a public
  DHCP server renews its lease (G13). **Google, Microsoft and Zoom** helpers
  sync while away before their apps are opened.
- CI: a test that waited 1 s for background work failed now and then on
  GitHub's slower Macs. Such waits are now 10 s, and `check-all.sh` prints
  the failing test's name, which the last 15 lines had cut off.

### Direction

- **Licence changed from MIT to all rights reserved** (2026-12-15). The
  code stays public to read; using or redistributing it needs written
  permission. Copies released before this date keep their MIT licence.
- **Tidegate is becoming an on-demand internet gate for security**: on
  means the Mac's internet is closed until something you are doing needs
  it; off means normal internet. Design and phases:
  [`docs/08-on-demand-gate.md`](docs/08-on-demand-gate.md). The
  self-control features (schedules, locked sessions, unlock wait, the box)
  stay in the engine, tested, and are hidden from the app.

### Added

- **The gate while you are away ("level 3")** (built and tested, never run
  as root):
  - pf logs each blocked connection;
  - the daemon finds the owning program in the kernel's socket tables;
  - apps you use, work you started and macOS essentials get just that
    server, for 10 minutes;
  - unknown programs are refused and counted in the menu.
- **Authenticated control:** the menu talks to the daemon over XPC, and the
  daemon accepts only the exact app Set Up pinned (its code hash, checked
  strictly) and only the user at the screen.
  - The user-writable request file is gone.
  - The menu offers Turn On/Off, Trust this network and Pair.
  - It reports a locked screen, display sleep, and microphone or camera in
    use.
- `tidegatectl pin-app`, `pause`, and `gate away` (a test switch that can
  only make the gate stricter).
- **Strict, an optional setting** under the main switch (built and tested,
  never run as root): the gate stays closed even while you are at the Mac
  and opens each server on demand for the app in front, work you started,
  apps you use and macOS essentials. It warns first that it may cause
  delays (about a second on each new server). Helpers such as Safari's
  WebKit process now count as the app they work for, which also lets
  Safari sync while you are away. `tidegatectl gate strict on|off`.
- **A daily traffic report** (built and tested, never run as root):
  - pf logs every connection the gate decides, one record each;
  - the daemon names each connection's program and keeps the day, root
    only, for 14 days;
  - fixed rules pick out what is worth a look: unsigned software online,
    programs the gate stopped, programs asking name servers themselves,
    unusual ports, new programs, port scans;
  - a simple and a technical version, each with an AI summary written on
    the Mac by Apple's on-device model, which only rewords the findings;
  - a notification each morning, a "Daily report" row in the menu, and
    `tidegatectl report`.
- **The on-demand gate's core** (built and tested, never run as root):
  - a decision engine for who gets a connection, shared with the future
    per-app gate;
  - presence and attention sensing, so a film, call or music counts as
    using the Mac;
  - a pf gate that opens on your first input, before the click, and closes
    when you are away, without cutting open connections;
  - incoming connections blocked;
  - the local network open only on networks you trust;
  - `tidegatectl presence` and `tidegatectl gate`.

- **A menu bar app** (`macos/ops/build-app.sh` builds and signs
  `Tidegate.app`): one-password **Set Up** that installs the service,
  proves a block with `selftest`, and removes everything again if the proof
  fails; one-click pause and resume; **Uninstall**. It shows a state only
  once the root service confirms it, and says "Not responding" rather than
  guess.
- `ops/vm-app-proof.sh`: proves the app's pause, resume and timed pause in a
  VM, network checks included.

### Security (found by a four-reviewer review on 2026-12-15; docs/09 has the list)

- **Critical: trusting a network opened it completely.** The trusted-network
  rule had no direction, so it matched this Mac's own packets: any program
  reached anywhere, both ways, and nothing was logged. Every gate rule now
  has a direction.
- **With no app paired, a program signed with the identifier `none` was
  accepted** by the control channel. The daemon no longer listens unpaired,
  and the fallback requirement is `never`.
- **Root commands from the app ran with its environment, and Set Up ran
  scripts from the bundle in `/Applications`.** Root now starts from an
  empty environment and runs a root-only copy checked against the running
  app's code hash; Pair pins the running app itself.
- **The control channel trusted too much:** standard accounts could turn
  protection off and read the traffic history, a background account (fast
  user switching) could keep driving the gate, and an app was learned as
  "yours" from a moment in front, even behind a locked screen.
- **The gate let programs borrow trust:** a packet sent from a port a
  trusted app also held counted as that app's; a script run inside Terminal
  counted as Terminal; work started after you left counted as yours; DHCP
  was a two-way channel to any server; link-local neighbours could connect
  in; addresses opened by a crashed run stayed open.
- **The screen lock is read by root itself**, so stopping the menu app
  cannot hide it.
- **The daily report** now flags Apple's general tools (curl, nc, osascript)
  reaching the internet on their own, can no longer be blinded by one
  program's flood, counts on-demand openings as waits rather than
  refusals, and strips characters that reverse text or close quotes.
- **The daemon log is root-only and rotated**; the learned-apps file is
  root-only; uninstall removes both, with the gate's settings.
- **Packet reading:** a 512 KB kernel buffer instead of 4 KB, kernel drops
  counted as "not recorded", and IP fragments no longer read as connections.
- **One rule per connection, not per address.** While the gate is closed,
  an allowed connection gets its own short-lived pf rule naming its exact
  addresses and ports; another program trying the same server gets
  nothing. Before, the whole address opened for every program for 10
  minutes, so malware could have a trusted app visit its server and then
  use the opening. In Strict, each new connection now waits about a second.
- **The daily report's simple version was rewritten for people with no
  technical background**: a one-line verdict, each program once in plain
  words, then what was blocked and what is good to know. Its AI summary is
  given the plain sentences and labelled as AI that can make mistakes.
- **Box: the status page can no longer take the daemon down.** A request
  has 10 seconds in total to arrive and at most 16 KB of headers; one
  address may hold 4 of the 16 connections. 16 oversized requests had taken
  the daemon from 23 MB to 148 MB, enough for a small router's OOM killer.
- **Box: the service restarts for ever** (`respawn 3600 5 0` on OpenWrt,
  `StartLimitIntervalSec=0` under systemd). procd used to give up after
  five deaths, freezing the rules so the next block never started.
- **Box: an unlock's wait only counts during a block.** Requesting at 21:44
  and confirming at 22:03 used to lift a 22:00 block having waited through
  none of it.
- **Box:** page actions are paced to one a minute (a loop wrote 1,334 ledger
  lines in 20 s); counting emergencies is constant-memory and cached;
  `status.json` refuses a foreign Host (DNS rebinding); atomic writes use a
  unique temp name and fsync.

### Security: open gaps closed after the review (2026-12-15)

- **G15: a connection handed to a trusted program no longer counts as
  that program's.** Malware could start a connection, pass it to a trusted
  program and keep a copy to use once the gate opened. The kernel marks a
  socket with a copy anywhere else as shared; a shared connection now
  belongs to nobody and is refused.
- **G14: Apple's network is no longer open to every program.**
  `17.0.0.0/8` passed any program, so malware could upload through iCloud.
  Now only macOS's own services reach Apple's network: Apple-signed, in
  the sealed `/System/Library` or `/usr/libexec`. `curl`, `python3` and
  unsigned code are refused. Apple's IPv6 block (`2620:149::/32`) is
  recognised too; on IPv6 networks the old rule never applied.
- **G20: copying a router's hardware address no longer earns trust.** A
  trusted network must also match its Wi-Fi security, and its name when
  macOS shows it, so an open hotspot or someone else's network cannot pose
  as home. Networks trusted before this are offered for trust again.
- **E7: an unlock's wait can no longer be served before its block.** The
  Mac's lock now does what the box's does since B7: a request is refused
  while nothing it would lift is blocked, and dropped when that ends. The
  rule is in both pure layers and in the shared lock fixture, so the two
  cannot drift apart again.
- **G19: a clock set back no longer freezes the gate's timers.** Held
  rules, scan slots, slow reads (settings, network), the app in front and
  pf's back-off now treat a backward step as time passed, so they expire or
  refresh at once. Waits that earn something (learning an app) do not. Two
  worse cases found on the way: the daemon slept for as long as the clock
  had gone back, and more than 71 minutes back crashed it. Both clamped.
- **A8: VPN peers and IPv6 neighbours are no longer "the internet" in the
  report.** Tailscale's `100.64.0.0/10` and devices in this Mac's own IPv6
  /64 are counted as nearby, so their probes no longer read as an attack.
- **A9: the report names what ran a built-in tool.** For `curl`, `bash`,
  `python3` and the like it records the script and what started it, never
  other arguments (which can hold passwords; `-c` code is "inline code").
  Xcode's `python3`, which runs from Xcode rather than `/usr/bin`, was
  not counted as a general tool at all; now it is.
- **A10: a refused tool is no longer reported as having connected.** The
  general-tool finding said "connected" for attempts the gate had refused,
  so a blocked background download read like your own download going out
  behind your back. Refused attempts now read "tried … Tidegate stopped it".
- **B9: the box counts only new ledger lines.** After an append it reads
  just what was added, instead of re-reading the whole ledger (0.5 s of CPU
  at 100k lines). A replaced or shorter file is counted again from the start.
- **E3: `selftest` no longer races the daemon.** While its block is loaded
  it holds a short lease, and the daemon skips its ticks until the lease
  ends, so a tick can no longer lift the block mid-test and report a false
  NOT ENFORCED. A lease is honoured for two minutes at most.
- **E4: rules swapped into Tidegate's anchor are noticed, not only rules
  removed.** Each apply compares pf's live listing with our ruleset as pf
  prints it, records a difference in the ledger, and puts our rules back.
- **G18: silent audio no longer holds the gate open without the menu.**
  Only the menu app sees the display sleep, so with it stopped, audio kept
  the Mac "present" for good. Attention now counts only while the menu
  reports; without it, input and the screen lock decide.
- **M8: the menu checks itself, opens at login, and says when a pause
  ends.** "Check Tidegate…" explains in plain words whether Tidegate is set
  up, running and confirmed, and what changes its protection, with Copy for
  whoever helps. Open at Login is a switch, turned on by Set Up. A timed
  pause that ends by itself sends a notification. VoiceOver: the ✕ in
  "Stopped recently" read as "xmark" and each Allow did not say for what;
  every control now has a spoken label, checked with an accessibility client.

### Fixed (found by the first root run in a VM, by a four-part audit, and by the gap register)

- **While you were at the Mac, programs could look names up through any
  name server**, not only the system's own, despite the design saying
  "always". The gate's open table passed port 53 to anywhere; a block for
  it now comes first.
- A test helper read a command's output only after the command exited, so
  output longer than a pipe holds hung the test. It now reads as it runs.

- **Any program running as you could switch protection off**, by writing
  the quick-pause file in your home folder. Control now runs over
  authenticated XPC, and the state is root's.
- **The gate:**
  - name lookups could go to any resolver (now only the system's own);
  - a locked screen counted as present for 5 minutes;
  - a call counted only if it held the display awake;
  - a dead daemon left the gate closed (the watchdog now holds it open,
    incoming still blocked).
- **The router box:**
  - opt-in blocking of devices the policy does not list;
  - open connections ended when a block starts;
  - the status page binds the LAN address automatically.

- **Localhost broke during any block**: `pass` rules matched only a
  connection's first packet, so replies (which on loopback also go out) were
  dropped. Every always-allowed rule now passes every packet.
- **The installer could hand a system folder to the user**: it ran
  `install -d -o user` as root inside the user's home, following a planted
  symlink. Removed; the app creates its own folder.
- A home folder with a space in its path broke the install halfway.
- A menu click did not wake the service at all (the notification observer
  needed a run loop the daemon never ran); a flood of notifications could
  queue thousands of ticks; a schedule boundary or pause end inside a slow
  tick, or across sleep, could be applied up to 30 s late.
- The service could hang on a request file replaced by a named pipe or a
  stalled network mount; an unreadable request now keeps the last good one.
- `doctor` reported a quick pause as tampering, and `apply --commit` and
  `selftest` silently lifted one.
- The menu could say "paused" while a schedule was actually enforcing,
  "Not set up" over an existing install, and trusted a clock set back.
- Setup's rollback could claim "removed" when the uninstaller had refused,
  and could report success after its self-destruct had already fired.
- A crash-left temporary file could block all of root's later writes; a
  broken pipe to `pfctl` could kill the service; `check-all.sh` could pass a
  build that failed.

## 0.1.0 — 2026-12-11

The first public release: a router box (Layer 0) and a Mac agent (Layer 1)
that enforce one weekly schedule, with an unlock that costs time on both. The
design, and why it is built this way:
[`docs/02-architecture-and-plan.md`](docs/02-architecture-and-plan.md).

### What's in it

- **One policy file for both layers:** devices, weekly windows (`allow`,
  `soft`, `block_all`), destinations that stay reachable, and what an unlock
  costs ([docs/policy.md](docs/policy.md)).
- **Box:** blocks each device's forwarded traffic with nftables, by MAC, IPv4
  and IPv6; soft mode through dnsmasq; a status page with unlock buttons;
  `doctor`; services for OpenWrt (procd) and systemd; an installer and an
  uninstaller that dry-run by default.
- **Mac:** a root daemon that reloads pf rules every 30 seconds, a watchdog
  that takes over if it stops, `--trial` to remove enforcement at a deadline,
  `doctor` and `selftest`, an installer and an uninstaller that dry-run by
  default, and a recovery card to print.
- **Unlocking costs time, on both:** request, wait, confirm; a lifetime
  allowance of emergency unlocks; a reboot restarts a wait rather than skipping
  it; an append-only ledger records every unlock, forced change and tampering,
  and keeps a deleted lock file from refilling the emergencies.
- **Changing your mind is gated:** during a block, the installers accept only
  a policy at least as strict at every minute of the week; anything looser, or
  uninstalling, needs `--force`, which is recorded.
- **Fails closed:** a damaged policy, a crash or a reboot leaves the block in
  place.
- **Checked on every push:** both test suites, shared fixtures, a parity sweep
  between the two layers, and real nftables in OpenWrt and Debian containers;
  132 mutation checks weekly.
- `tidegate --version` and `tidegatectl --version` print the release.

### Before you install

This is an early release. The box is proven in containers but not yet on
router hardware. The Mac layer has not yet run as root on a real install:
wait for the VM proof in [docs/03](docs/03-installing-safely.md) before using
it on a Mac you rely on.
