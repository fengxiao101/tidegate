# Open gaps

Every known gap that is **not fixed**, in one place, so none is forgotten
between sessions. Each was checked against the code on 2026-12-14.

How to read it:
- **Status:** *open* (unfixed), *needs VM* (cannot be known without root, so
  measure first), *accepted* (a deliberate limit, documented as `BYPASS:`)
  or *by design*.
- **Plan:** when it is dealt with. "L3" means the "smart away" gate proposed
  on 2026-12-14 (below).
- When a gap is fixed, delete its row and say so in the CHANGELOG.

## The security review of 2026-12-15

Four independent reviewers read the code (root daemon and gate; control
channel and installers; the daily report and the app; the router box), and
each finding was checked before it was fixed. **Fixed, with tests and
mutations** (details in the CHANGELOG):

- **Critical: a trusted network opened everything.** The trusted-network
  rule had no direction, so "from the local network" matched this Mac's own
  packets: any program could reach anywhere, both ways, unlogged.
- **The "no app paired" requirement could be met** by any program ad-hoc
  signed with the identifier `none`.
- **Root scripts inherited the app's environment** (PATH, BASH_ENV), and Set
  Up ran scripts from the bundle in `/Applications`, which any admin user's
  process can replace while the password prompt waits.
- **DHCP was a two-way UDP channel** to any server, and link-local
  neighbours on café Wi-Fi could reach every listening service.
- **A packet could borrow a trusted app's identity** by sharing its port with
  a listening or unconnected socket; a script run inside Terminal counted as
  Terminal; work started after you left counted as yours.
- **Apps were learned as "yours" from a moment in front**, even behind a
  locked screen; a standard account could turn protection off; an account
  in the background (fast user switching) could still drive the gate.
- **The log and the learned-apps file were readable by every account**, and
  addresses opened by a previous run stayed open with no expiry.
- **The report missed script malware using Apple's tools**, could be blinded
  by one program filling its cap, reported every on-demand opening as a
  refusal, and let names reverse text or close their own quotes.
- **The router box** (see its section): memory exhaustion from slow
  requests ending in procd giving up, unlimited ledger writes, and an unlock
  wait served before the block began.

What the review found that is **not fixed** is in the tables below as G13
onwards, A7 onwards and S5.

Closed later the same day: **G9**, an address opened for a trusted app was
open to every program for 10 minutes, so malware could make Safari visit
its server and then use the opening. Each allowed connection now gets its
own rule (this Mac's address and port, the server's address and port).

## Mac: control, install and app

Closed on 2026-12-14 (see the CHANGELOG):
- **M1:** anyone could lift a quick pause. Control now runs over
  authenticated XPC; no user-writable request file remains.
- **M3:** no On/Off in the menu.
- **M4:** a locked screen was not seen.
- **M5:** calls were not counted as presence.
- **M6:** a dead daemon left the gate closed.
- **M9:** a second account could not use the menu.

| # | Gap | Severity | Status | Plan |
|---|---|---|---|---|
| M2 | **Set Up runs scripts from the app as root.** Narrowed again on 2026-12-15:<br>• root copies the bundle to a root-only folder and checks the copy is exactly the running app (its code hash) before running anything from it (`AdminCommand.swift`);<br>• root commands start with `env -i` and a fixed PATH;<br>• Pair pins the running app's own code hash, not whatever sits at a path.<br>A program that rewrites the app *before you open it* still wins: the running app is then the rewritten one | Medium | narrowed | `SMAppService` from a Developer ID–signed app, when sharing |
| M7 | **Ad-hoc signed.** The admin prompt says "Apple could not verify this app"; sharing needs a Developer ID and notarization | Low for own use | open | Decide when sharing |
| M8 | **Open at Login, Check Tidegate… and the end-of-pause notification were built (2026-12-15) without a run in an installed app.** VM, 2026-12-18: setup turned Open at Login on (macOS said "Login Item Added"; the menu shows it ticked) and Check Tidegate… opened with its four checks right. The first 25-minute pause ended with no notice because Tidegate's notifications were Off in System Settings, so Check Tidegate… now names notifications that are off. VM, 2026-12-19, notifications on: Check Tidegate… showed its Notifications line, and a 25-minute pause chosen from Settings › Go Offline ended at 5:08 with the banner "Internet pause ended … The internet is back on." Still to see: the app starting at the next login. Open at Login uses SMAppService, which can refuse an app that is not properly signed (this one is ad-hoc). VoiceOver: every menu control has a spoken label, checked with an accessibility client (the ✕ read as "xmark"; now "Keep … blocked"); a full pass with VoiceOver itself is still to do | Low | narrowed; needs VM | Log out and in again in the VM; then a VoiceOver walk-through |
| M10 | **Every rebuild or update changes the app's code hash**, so the daemon stops listening to it until it is paired again (the menu offers "Pair", one password) | Low | by design while ad-hoc | A Developer ID makes the pin survive updates |
| M11 | The screen-lock signal uses the lock screen's long-standing but undocumented notifications (`com.apple.screenIsLocked`) | Low | accepted | Idle time is the fallback if they ever stop |
| M12 | **"Stopped recently" went stale.** The list loaded only in SwiftUI's `onAppear`, and a menu bar window keeps its views between openings, so it loaded once. Found recording the demo (VM, 2026-12-17): the menu said "Nothing yet" while the gate had stopped the demo's hidden program 106 times. Fixed 2026-12-17: it also reloads whenever the menu's window becomes key | Medium | fixed; VM run 10 (2026-12-17): opened during the run it showed curl stopped 4 times, reopened after another refusal it showed 5 | n/a |
| M13 | **The menu did not shrink back.** When rows went or Tidegate was switched off, the menu window kept its taller size and the content floated in an empty band. A `MenuBarExtra` window resizes itself, but whether it shrinks turned on build details as small as one `print` line or linking an unused library (test apps in the VM, 2026-12-18): a race inside SwiftUI. Pinning the content's height did not help, nor did resizing through a preference. Fixed 2026-12-18: the menu measures its content with `onChange(of:initial:)` and sets the window's height itself (`MenuWindow` in `MenuView.swift`) | Low | fixed; VM 2026-12-18: in the installed app, removing a row, switching off and going offline each shrank the menu to fit | n/a |
| M14 | **Settings › Go Offline vanished on hover**, so a timed pause could not be started from the menu (VM, 2026-12-19). The menu app re-reads the service's status every second and assigned each value even when unchanged; a SwiftUI `@Published` property announces every assignment, the open menu was rebuilt, and macOS shut its submenu. Fixed 2026-12-19: `MenuBarModel.update` assigns only real changes | Medium | fixed; VM 2026-12-19: with the old build the submenu closed every time; with the new one it opened on the first point and stayed open through several seconds of refreshes | n/a |

## Mac: the gate (built 2026-12-14; first run as root in the VM 2026-12-15)

**VM run, 2026-12-15** (`ops/vm-upgrade-and-prove.sh`, macOS 27.2 guest):
- **Measured working:**
  - Set Up's self-test proves the block;
  - pause, resume, and a timed pause ending within 1 s of its deadline;
  - the gate rules load, open while present and close once away;
  - **level 3's refusal path, live:** a launchd job's `curl` was refused
    and logged, so pflog via BPF, the socket scan and `Gate.decide` work
    as root (part of G10, L3-b);
  - the remote-access and DHCP tables fill and empty (part of W1).
- **Found and fixed:** a long job's new children were refused while away.
  "Work you started" required the connecting process itself to predate
  your leaving, so `curl` started by a running `brew install` was not
  yours. Now the process or any parent below the app counts
  (`ProcessAttribution.program`).
- **Run 3, measured working:**
  - **level 3's opening path, live:** while away, a download started from
    Terminal connected in 1 s ("opened … userStarted") while the same
    download from a launchd job was refused;
  - **Strict:** closed while present, a Terminal download through with a
    1 s first-connection wait (S1), a launchd job refused;
  - localhost through a pause and with the gate on;
  - the report names a launchd job as what ran `curl` (A9).
- **Still not measured:** the watch week, and so whether its notes reach
  Stopped recently. A launchd job from an earlier check outlived its
  removal and answered the watch's check under the same label. G14 passed
  in that run but may have been answered by the same job. The proof now
  gives each job its own label; both need run 4.
- G20 is not measurable in a VM: it has no Wi-Fi ("router …, wired").
- **Run 4 (2026-12-16), 40 passed, 7 failed:**
  - **measured working:** setup, pauses, the gate open and closed, level 3
    both ways, **G14** (a launchd job's curl to Apple's network refused, no
    leftover job answering this time), Stopped recently without Allow for
    curl, remote access and the DHCP table, Strict, no false "replaced"
    alarm (E4's first half), and A10's label half: the gate and the report
    named every connection the same way;
  - **found:** the install left overnight had run out of file descriptors
    (E8, fixed);
  - **the test's fault:** the report check read a save from before the
    refusals were counted; the watch probe closed before it could be
    named (W3). Both fixed in the proof;
  - **not yet explained:** E3 (likely the gate's tables, fixed; see E3)
    and E4's swap. The proof now prints the evidence for both.
- **Run 5 (2026-12-16), 46 passed, 4 failed:**
  - **measured working:** everything run 4 measured, plus E4 (a swapped
    anchor recorded and restored), the report counting refusals, and A9
    (the report names the launchd job behind a shell);
  - **found, E9:** with the gate on, a connection opened while it was open
    kept carrying data under a full block (all three selftests). Fixed;
  - **the test's fault:** the watch-week probe. Earlier runs' launchd jobs
    were still connecting every second (`launchctl submit` keeps jobs
    alive). The proof now runs each job once from a plist and sweeps
    leftovers from both of launchd's listings.
- **Run 6 (2026-12-17), 42 passed, 8 failed, all the test's fault:**
  - **measured working:** E4 and G14 again, and the pause still keeps
    localhost and the gateway with E9's connection cut in place;
  - **nobody touched the VM** after the password, so step 0b never learned
    Terminal (both "download you started" checks failed with it), and five
    minutes in the gate rightly counted the VM as away: Strict off stayed
    closed, and all three selftests found nothing reachable before
    blocking. The selftest now runs in the watch week, open either way;
    the other checks print the idle time when they fail;
  - **the watch-week probe** dropped its socket at once (perl frees an
    unkept one), in runs 4 to 6: that, not W3, is why it went unlisted.
    Fixed; W3 itself is unchanged;
  - **run 5's `launchctl submit` jobs were still respawning:** they live
    in the login session's domain (gui/UID), which the sweep did not read.
    It now reads system, gui and user. E3/E9 in the VM need run 7.
- **Run 7 (2026-12-17), 1 failed, everything else passed:**
  - **measured working:** all of the above, plus E3 and E9 (three
    selftests proven with the daemon running and the gate on), Strict
    with Terminal learned, and the wider sweep (it stopped 13 leftover
    jobs; no stray downloads afterwards);
  - **still failing: the watch week's would-have-stopped note.** The
    report named the probe correctly (perl, background, run by launchd)
    and held it 3 s, yet Stopped recently got no watch entry. The daemon
    now traces its watch judging under the debug flag, and the proof
    prints that trace and the list when the check fails. Needs run 8.
- **Run 8 (2026-12-17), 1 failed, the test's fault:** the trace showed
  the watch judging the probe at once ("perl, background, would refuse")
  and noting it. But Stopped recently already held perl as really
  stopped, from earlier runs (the list outlives an uninstall), and a real
  refusal outranks a watch note by design. The launcher now empties the
  list before each run, and the check reads perl's own entry. The watch
  week itself works.
- **Run 9 (2026-12-17): PROVEN, 50 passed, 0 failed.** The first run
  with every check passing: pauses, the gate present and away, level 3,
  G14, the daily report with A9, Stopped recently without Allow for
  macOS's tools, the watch week's would-have-stopped note, remote access
  and DHCP, Strict, E4's replaced anchor, and E3/E9's three selftests
  with the daemon running. Still needs a person at the keyboard (or
  input into the VM) every few minutes: 5 idle minutes counts as away.
- **Run 10 (2026-12-17), 50 passed, 1 failed (the new check's limit):**
  confirms M12 and A11, found while recording the demo. Opening the real
  menu twice during the run, Stopped recently went from 4 to 5 for curl,
  with the header's counter agreeing. The new A11 check expected 3
  connections and failed at 5; the report agreed on 5 servers, because
  example.com has two IPv4 and two IPv6 addresses and curl tries each. The
  limit is now 6 (counting retries gave about three times as many).
- **Overnight soak (2026-12-17 to 18):** Tidegate on, gate working and
  the demo's hidden helper refused every 15 s, for about 8¾ hours. The
  log is continuous with no "Too many open files" (E8). The VM's screen
  froze when the host Mac slept, while the guest kept running: the
  daemon logged gate openings until it was force-stopped. A VM display
  quirk, not Tidegate; a VM left running across host sleep may need a
  restart before the next run.
- **Run 11 (2026-12-19), 53 passed, 1 failed:** the first run with the
  A10 and G2 checks, and the build with M14's fix.
  - **measured working:** everything run 9 measured; A10 (curl's unused
    IPv6 connection, opened by the gate, is logged "abandoned (opened,
    never used)", not refused, both away and in Strict); G2 (the service
    recognises a trusted network, so it reads the router's address);
  - **failed once:** "public internet reachable again", one 5 s try right
    after a resume, which 18 earlier tries in runs 1 to 10 passed; the
    timed pause that followed ended on time and the internet was back
    there. The check now tries for up to 15 s and prints how long the
    internet took to come back, so a slow return shows next run.


Closed on 2026-12-14:
- **G5:** lookups to any resolver; now restricted to the system's own
  resolvers. *Reopened and fixed 2026-12-15:* the restriction held only
  while the gate was closed. While you were present the open table passed
  port 53 to anywhere. A port-53 block now comes before it, with a rule
  order test and a mutation.
- **G6:** background apps were blocked while away; level 3 gives them their
  servers.

| # | Gap | Severity | Status | Plan |
|---|---|---|---|---|
| G1 | **Partly measured as root** (VM runs 3 to 10, the overnight soak):<br>• localhost through a pause and with the gate on (runs 3, 6);<br>• the gate kept working across 8¾ hours of 30 s anchor reloads, because each tick refills the gate's tables (a reload empties them: E3).<br>Unmeasured:<br>• anchor order against `com.apple`;<br>• which Apple daemons the system-service rule (G14) covers;<br>• whether open connections survive a close;<br>• AirDrop throughout | Medium | narrowed; needs VM | `docs/08` §11 |
| G2 | **Whether the root daemon can read the ARP table** (Local Network privacy hides it from a fresh process). It can: in VM run 11 the service recognised a trusted network, which it identifies by the router's hardware address. Still unmeasured: the IPv6 fallback, which needs an EUI-64 router address | Low | fixed for IPv4; VM run 11 | A network whose router has only IPv6 |
| G3 | **Machine-wide while you are present**: any program can connect, and malware can wait for you | High | by design (no per-app gate); closed by the opt-in Strict mode | Strict (`docs/08` §6.5) for those who accept its delay |
| G4 | Malware playing silent audio, or holding a display assertion through a signed app, keeps the gate "present" | Medium | accepted (`BYPASS:`) | Level 3 still refuses unknown programs once away is detected another way (lock, display sleep) |
| G7 | macOS's background-download helper (`nsurlsessiond`) is allowed while away, so any program can use it | Medium | accepted (`BYPASS:` in `Gate.swift`) | Blocking it would break app updates while away |
| G8 | Lookups to the system's own resolvers still carry data out (they forward anything) | Low | accepted (`BYPASS:`) | n/a |
| G10 | **Level 3's live path, partly measured** (VM runs 1 and 3 to 10):<br>• **L3-a:** root sees a user's pending sockets: a Terminal download was opened and a launchd job's refused while away;<br>• **L3-b:** pflog via BPF attaches and hears the gate's drops at once (the opening took about 1 s).<br>Unmeasured:<br>• **L3-c:** UDP (QUIC, calls), matched exactly (port and server), so a socket that never called `connect()` is nobody's and is refused while closed; does QUIC then fall back to TCP quickly enough?<br>• the plain `log` rule's behaviour without `pflog0` | Medium | narrowed; needs VM | `docs/08` §11 |
| G13 | A Mac plugged straight into a modem whose DHCP server has a public address got no lease: DHCP answers were accepted only from private and carrier-grade-NAT servers. Since 2026-12-15 the lease's own server (`ipconfig getoption IF server_identifier`) is in `<tidegate_dhcp>` too. Until the first lease, a public server is still refused | Low | fixed in code; needs VM | Measure a renewal against a public-address server |
| G14 | **Apple's network is open to macOS's own services**, not every program (since 2026-12-15): an Apple-signed program in `/System/Library` or `/usr/libexec`, reaching 17.0.0.0/8 or 2620:149::/32. Such a service can still be asked to fetch from Apple's network for another program, as with `nsurlsessiond` (G7). Apple daemons elsewhere would wait while away | Low | narrowed (`BYPASS:` in `Gate.swift`) | Measure in the VM which Apple daemons sync while away (`docs/08` §11) |
| G15 | **Ownership is read by pid**, so a pid reused between the socket scan and the signature check (milliseconds) would be judged as the new process. Handing a connection to a trusted program while keeping a copy is refused since 2026-12-15: the kernel marks such a socket shared, and a shared socket is nobody's (`SocketScanner.owner`) | Low | narrowed | Network Extension, which sees the flow's audit token |
| G16 | Malware can still *use* a trusted app as a proxy: have Safari fetch a page with data in its address, or download a file. Inherent to letting apps you use connect | Medium | accepted | Strict narrows it while present; nothing closes it fully |
| G17 | A signed malicious program can still be learned as "yours" if it stays in front for 5 s while you move the mouse | Low | narrowed | Ask on first use? (would add a prompt) |
| G20 | A trusted network is recognised by its router's hardware address, its Wi-Fi security and, when macOS shows it, its name (since 2026-12-15). macOS 15+ hides the name from processes without Location permission; if root cannot read it either, a network with the same security type whose router copies the address still counts as trusted | Low | narrowed; needs VM | Measure whether root reads the Wi-Fi name (`docs/08` §11) |
| G21 | Incoming fragmented UDP replies (large DNS answers, some VPNs) are dropped: pf checks fragments against rules, not state, without `scrub ... reassemble` | Low | needs VM | Add reassembly if the VM shows breakage |
| G12 | **Virtual machines and Docker on this Mac.** Their traffic arrives on a bridge interface (`bridge100`) and is NAT'd out. Since 2026-12-15 the Mac and its VMs reach each other on any network (`<tidegate_vms>`, bridges whose members are all `vmenet`; docs/08 §6.6). Still open: while away a VM's own internet has no program on the Mac that owns it, so it is refused, and Docker with its own userspace proxy is untested | Medium | narrowed; needs VM | Measure where macOS NATs a VM's packets, and whether they can be credited to the VM's app |
| G11 | **The XPC control channel under launchd: measured, except the console-user check.** The installed menu app drove On, Off, Go Offline and Stopped recently over it (demo recording and VM sessions, 2026-12-17 to 18), and the pin held: a rebuilt app was refused ("Couldn't communicate with a helper application") until Pair. Unmeasured: that a second account's menu is refused while another person is at the console | Low | narrowed; needs a second VM account | Log in a second account in the VM and try the menu |

## Mac: engine and earlier phases

| # | Gap | Severity | Status | Plan |
|---|---|---|---|---|
| E1 | **Audit fixes, partly re-run in the VM:** the localhost fix (runs 3, 6) and setup's pinning and proof of the block (every run from 4: the launcher runs the menu's own setup script). Not yet run:<br>• Uninstall from the menu (the launcher uses the uninstaller directly);<br>• setup's honest rollback and its refusal of an existing install | Medium | narrowed; needs VM | Uninstall from the menu at the end of the next VM session; a rollback needs a setup made to fail |
| E2 | The CLI VM proof (`ops/vm-proof.sh`: reboots, tampering, unlocks) has never run | Medium | needs VM | Roadmap |
| E3 | `selftest` racing the daemon's tick could give a false NOT ENFORCED. Since 2026-12-15 the test holds a lease while its block is loaded and the daemon skips its ticks until it ends (at most 2 minutes, whatever the file says). VM run 4 (2026-12-16): three runs with the gate on all failed, output not kept. Likely cause, fixed 2026-12-16: restoring reloads our anchor, which empties the gate's tables, and only the daemon's tick refills them, so "after" found nothing reachable (NOT RESTORED) and the internet stayed closed up to 30 s. The test now releases its lease, wakes the daemon, and surveys up to 4 times 2 s apart | Low | fixed; VM run 7 (2026-12-17): three selftests passed with the daemon running | n/a |
| E4 | A *replaced* anchor is noticed as well as an emptied one: our ruleset as pf prints it (`pfctl -nv`) is compared with pf's live listing (`-sr`), and a difference is recorded in the ledger and restored by the same apply | Low | fixed; VM runs 5, 6 and 9: no false alarm before the swap, the swap recorded and our rules restored | n/a |
| E5 | Root defeats the layer; the boot window before the first tick; the Login Items switch | n/a | accepted | Documented in `macos/README.md` |
| E6 | Small parsing differences between the box and the Mac (duplicate keys, BOM, whitespace) | Low | accepted | Recorded in the roadmap |
| E8 | **The daemon ran out of file descriptors.** Each tool it ran (`pfctl`, `ipconfig`, `ifconfig`) leaked its two output pipes, because Foundation closes a Pipe only when it frees it and the daemon's loop has no autorelease pool. About two hours in it hit "Too many open files", could not write its rules or status, and reported a problem until restarted (VM, 2026-12-15 overnight). Fixed 2026-12-16: `Subprocess` closes its pipe ends, measured at 0 leaked over 60 runs of every per-tick tool; `SubprocessTests` holds it | High | fixed; VM overnight 2026-12-17 | Left on with the gate for about 8¾ h: the log runs without a gap and holds no "Too many open files" (before the fix: about 2 h). `lsof` was not taken before the restart; take it in the next long run |
| E9 | **A block did not end connections the gate had let through.** The gate passes with `keep state`, and pf lets packets of a tracked connection skip the rules, so a pause, a scheduled block or fail-closed loaded over the gate stopped only new connections (VM run 5, 2026-12-16: selftest's held connection kept carrying data, three times). Fixed 2026-12-16: a block starting ends every connection pf tracks (`pfctl -F states`; macOS's pfctl cannot pick them by rule), once per block, not per tick; a failure is reported as not enforcing. The gate closing still cuts nothing, by design. Side effect: starting a block also ends open local-network and VM connections once, which reconnect | High | fixed; VM run 7 (2026-12-17): three selftests passed with the gate on, and run 6 showed the pause still keeps localhost and the gateway | n/a |

## Router box

Closed on 2026-12-15 (security review; see the CHANGELOG):
- **B6:** the status page could take the daemon down: slow or huge requests
  held threads and memory (RSS 23 → 148 MB), and procd gave up after five
  deaths, so the next block never started. Now a 10 s whole-request
  deadline, a 16 KB header cap, 4 connections per address, and restarts
  without limit (procd and systemd).
- **B7:** an unlock's wait could be served before its block began. A request
  is now refused unless something in its scope is blocked, and dropped when
  that stops.
- **B8:** `status.json` was readable by a DNS-rebinding page.
- Page actions are paced to one a minute (a request/cancel loop wrote 1,334
  ledger lines in 20 s), and counting emergencies no longer reads the whole
  ledger into memory.

| # | Gap | Severity | Status | Plan |
|---|---|---|---|---|
| B1 | **Devices the policy does not list are never blocked** by default, and a Private Wi-Fi Address takes a device off the block. `doctor` warns. Opt-in `run --block-unknown-devices --lan-interface` now drops them during windows for every client | High | opt-in fix, needs hardware (`BYPASS:` notes in `ruleset.py`) | Run it on the router with cable access; then consider making it the default |
| B2 | With flow offloading on, connections opened before a window keep running. `doctor` warns; `run` now deletes a newly blocked client's conntrack entries (`conntrack -D`, if installed) at the block's start | Medium | fixed in code, needs hardware | Measure on the router that an offloaded stream ends |
| B3 | Any LAN device can cancel someone's pending unlock request (it can only delay an unlock) | Low | accepted (`GOTCHA`) | n/a |
| B10 | A device with several LAN addresses can still fill the page's 16 slots (each dies in 10 s). Denies the page only, never enforcement | Low | accepted (`BYPASS:` in `ui.py`) | n/a |
| B11 | A request scoped to several clients survives while any of them is blocked, so a short block on one can carry it into a longer block on another | Low | accepted (`BYPASS:` in `lock.py`) | n/a |
| B5 | **Never run on real router hardware**; the new `tidegate.init` change is only syntax-checked | High | needs hardware | `docs/06` |

## What keeps things working (built 2026-12-15, never run as root)

The watch week, "Stopped recently" with Allow, VM bridges, remote access,
the lease's DHCP server and well-known developers (docs/08 §6.6–6.7).

| # | Gap | Severity | Status | Plan |
|---|---|---|---|---|
| W1 | **Partly measured** (VM runs to 10): the remote-access and DHCP tables fill and empty; Stopped recently lists a refused `curl` without Allow; the watch week's passes reach the judge and leave a would-have-stopped note (run 9). Unmeasured: that Allow takes effect on the next attempt; a VM and the Mac on an untrusted network; SSH in with remote access on | Medium | narrowed; needs VM | A second VM run |
| W2 | The watch week judges only connections to the internet and Apple's network. On an untrusted network the local network is gated too, so the watch under-reports there (`GOTCHA:` in `BlockedAttempts.swift`) | Low | accepted | n/a |
| W3 | The watch judges at most five socket scans a second, like the gate, and keeps at most 256 waiting: a burst while away is sampled, not complete. A program gone before its scan is not named: in VM run 4 a launchd job that connected and exited at once went unlisted | Low | accepted | n/a |
| W4 | Scheduled scripts and other unsigned code cannot be allowed: their identity is Apple's interpreter (`bash`, `python3`) or nobody's. Run them from Terminal while present (R4), or sign them | Low | by design | n/a |
| W5 | A well-known developer's whole team is trusted while away, before any of its apps is opened (`Gate.wellKnownTeams`). A signed, trojaned app from one of them would pass, as it would once opened anyway (R5) | Low | accepted | Keep the list short |

## The "smart away" gate (level 3)

Built on 2026-12-14. Its live path is gap G10 above.

## The daily traffic report (built 2026-12-15, never run as root)

| # | Gap | Severity | Status | Plan |
|---|---|---|---|---|
| A1 | **Partly measured live** (VM runs 4 to 10): pflog's header is read right as root (the report names programs and counts refusals and waits, so `action`, the anchor name and `dir` sit where xnu's source says). Unmeasured:<br>• CPU and pflog volume when every connection is logged, on a busy day;<br>• how often a program has gone before the one-second scan (W3) | Medium | narrowed; needs VM | A day of real use with the gate on |
| A2 | **The morning notification itself has not been seen.** It goes through the same path as the end-of-pause notice (`DailyReports.post`), which arrived in the VM on 2026-12-19 once Tidegate's notifications were on, so an ad-hoc signed app is allowed to post. On 2026-12-18 they were Off and nothing came; Check Tidegate… now says when they are. The report stays in the menu either way | Low | narrowed; needs VM | Leave the VM on overnight and look the next morning |
| A3 | Names looked up through encrypted DNS (Private Relay, a browser's DoH) are not seen; connections to those servers still are, by address | Low | accepted | n/a |
| A4 | Connections are counted, not sized: no bytes per program | Low | open | Add `nettop`-style counters if wanted |
| A5 | The AI paragraph can still be wrong. It is labelled, sits above the computed findings, and never sets the headline; once given evidence lists it mixed ports between findings, so it is given only sentences | Low | accepted | n/a |
| A7 | Chrome's own resolver and other apps that ask name servers themselves appear in the report (for information) | Low | accepted | n/a |
| A10 | **The report said "connected" for a general tool the gate had refused.** VM run 3 (2026-12-15): the proof's launchd curl (background, refused) and its Terminal curl (yours, allowed) both reach example.com. The general-tool finding counted refused attempts as connections, so the refused launchd download read as your own download going out behind your back (its "run by: started by launchd" line, A9's pass, shows which one it was). Since 2026-12-15 refused attempts are reported as tries ("tried to connect … Tidegate stopped it"). Still open: run 3's report also had a second general-tool finding, "run by: started by bash (vm-app-proof.sh)", "started by you: no", for drops of the Terminal download the gate had opened as `userStarted` (its log: "away: opened … (userStarted)", "strict: opened … (userStarted)"). That is the label itself disagreeing, not the wording. VM run 4 (2026-12-16), with tracing on: the gate and the report gave every connection the same label, the Terminal download "[you]" on both sides. Left: curl tries IPv4 and IPv6 at once; the gate opened both, curl used IPv4 and dropped the other, and the report counted that unused attempt as refused for your download | Low | fixed; VM run 11 (2026-12-19): the unused attempt was logged "abandoned (opened, never used)" and no download you started was recorded as refused | n/a |
| A11 | **The menu and the report counted differently.** The menu counted every retry of a refused connection (macOS resends the first packet a few times), the report counted connections: 106 against 37 for the same program (demo recording, 2026-12-17). Fixed 2026-12-17: `RetryFilter` counts each connection once, for "Unknown programs stopped" and Stopped recently alike | Low | fixed; VM run 10 (2026-12-17): the menu counted curl 5 times and the report said "5 servers"; the gate's trace judged each connection once | n/a |
| A12 | **macOS's location service was refused while away and called "a tool built into macOS".** `com.apple.geod` was refused 64 times in the demo recording (2026-12-17). Its log: most went to Akamai (`104.116.x`, `2600:1417::`), a delivery network Apple shares with everyone, so that stays refused (G14's accepted limit: location and weather may not refresh while you are away). One went to `2403:300::`, Apple's own Asian IPv6 block, which the gate did not know: fixed 2026-12-17 with Apple's European block `2a01:b740::/32` too (registry records, docs/01 §30). The menu now says "part of macOS: waits until you are back" for macOS's own services, "a tool built into macOS" only for tools in `/usr/bin` and `/bin`, and "built into macOS" when the file was not known (geod's was not) | Low | fixed in code; needs VM | Whether Find My still locates a Mac while away needs a real Mac |
| A13 | The daily report listed "curl was kept offline" twice under "Good to know" (demo recording, 2026-12-17): once for curl run by you, once for a background job's. Fixed 2026-12-17: the plain report, and the AI summary's notes, give each sentence once; the technical report still lists both | Low | fixed | n/a |

## Strict mode (built 2026-12-15, never run as root)

| # | Gap | Severity | Status | Plan |
|---|---|---|---|---|
| S1 | **Partly measured live** (VM runs 3 to 10): in Strict a Terminal download waited about 1 s for its first connection and a launchd job was refused. Unmeasured: the delay per new server in Safari and Chrome; QUIC and calls (UDP), whose first packets are dropped and retried on their own timers, may wait longer than a second | Medium | narrowed; needs VM | `docs/08` §11 |
| S2 | Which app is "responsible" for a helper comes from `responsibility_get_pid_responsible_for_pid`, which is not public API. If it ever goes, helpers are judged as themselves and Safari's pages wait (fails closed). A test fails first | Medium | accepted (`GOTCHA:` in `SocketScanner.swift`) | Network Extension, if ever adopted, names the app directly |
| S3 | Right after switching apps, the new app's first server waits until the menu app reports the switch (it reports on every switch) | Low | needs VM | Measure; the menu could report faster |
| S6 | **Per-connection rules load into pf** (Strict worked in VM runs 3 to 10). Unmeasured: how long a reload takes with many of them, and whether one opened just before the 30-second reload waits for the daemon to put it back | Medium | narrowed; needs VM | `docs/08` §11 |
| S5 | A signed program can make itself frontmost for an instant, with no window, and get its servers in Strict. Unsigned code can no longer do this (it needs a signature or to have been started by you) | Medium | accepted (`BYPASS:` in `Gate.swift`) | n/a |
