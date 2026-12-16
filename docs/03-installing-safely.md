# Installing Layer 1 safely

How to put the macOS agent on a machine without stranding it, and what each
step actually proves. Written 2026-12-07, for macOS 27.2 on Apple Silicon.

---

## 0a. What can and cannot change your Mac

Worth knowing precisely, because "a firewall project" sounds like something
that could strand you by accident. Three classes of command, and the line
between them is root:

| Class | Examples | Can it affect this Mac? |
|---|---|---|
| Reads, builds, tests, dry runs | `swift build`, `swift test`, `./check-all.sh`, `validate`, `status`, `rules`, `doctor`, `apply` *without* `--commit`, `install.sh` *without* `--commit` | **No.** They print what they would do. `apply` without `--commit` still syntax-checks the rules through `pfctl -nf`, which parses and discards |
| Needs root | `install.sh --commit`, `apply --commit`, `selftest --commit`, `uninstall.sh --commit`, anything writing `/etc/pf.conf` | **Yes** — and only if you type your password. Check that this is true on your Mac rather than assuming it: `sudo -k; sudo -n true` must fail with "a password is required" |
| Only ever in the VM, until the VM passes | all of the above, the first time | — |

The hard boundary is the password. Nothing in this repository can enable pf,
load a rule, or write to `/etc` without a human typing it, so building,
testing and dry runs are safe on a Mac you use every day.

**The two commands that could actually strand a Mac**, so you recognise them:
`pfctl -f` (replace the main ruleset) and `pfctl -E` (enable pf). Everything
dangerous here reduces to those two.

**Your own safety net, in order of how much it would save you:**

1. **A working backup.** Check it rather than assume it — `tmutil latestbackup`
   should print a path. If it prints an error such as *"Failed to mount
   destination"*, the backup disk is disconnected or failing and there is no
   recent snapshot to fall back on. Fix that before Stage 3.
2. **`--trial MINUTES`.** Never install for the first time without it. At the
   deadline it takes enforcement off by itself — the daemon, the watchdog,
   both of their launchd plists, and the rules — so the worst case is a wait
   rather than a trip to Recovery. It leaves the binary, the policy and the
   lines in `/etc/pf.conf` (pointing at an emptied anchor, which filters
   nothing); `uninstall.sh` removes those.
3. **The recovery card in §5, on paper.** You cannot read it on a blocked Mac.
4. **A second admin account** you are not logged into, so a mistake in the
   daily account's Login Items is not the only way back in.

---

## 0. Read this paragraph first

**Layer 1 only has teeth if the person being blocked does not hold root.**

On a Mac where your daily account is an administrator, everything below is a
speed bump with a ten-second bypass:

```
sudo launchctl bootout system/tidegate.watchdog
sudo launchctl bootout system/tidegate.daemon
sudo pfctl -a tidegate -F rules
```

That is not a defect to be fixed — it is what the architecture says (docs/02,
*Root on the box defeats the box*). Layer 1 exists to stop the
*absent-minded* reach for the browser, and to stop every process on the
machine rather than one browser. Enforcement that survives wanting to break it
lives on the Tidegate box.

Three honest choices:

1. **Accept it as a speed bump.** Install it, use it, don't tell yourself it's
   a commitment device.
2. **Make your daily account a standard user.** Keep a separate admin account
   whose password you do not memorise — write it down and post it to yourself,
   or give it to someone. Now the file permissions this agent checks are doing
   real work: the policy, the anchor file and the plist are all root's, so a
   standard account cannot edit the schedule or the rules.

   **What it costs:** the daily account cannot unlock (`unlock` needs `sudo`)
   and cannot run the recovery card (§5). Both need the admin password, and
   the card's Recovery-mode route may ask for it too (step 15 finds out).
   That is the point, but make sure the password can be reached on a bad day.

   To set it up (macOS 27; Apple's wording, docs/01 §10):
   1. **Create the admin account first:** System Settings → Users & Groups →
      Add User, and choose Administrator in the pop-up next to "New User".
      Log into it once to check the password works.
   2. Still logged in as that new admin, in Users & Groups click the Info
      button next to your daily account and turn off "Allow user to
      administer this computer".
   3. Back in the daily account, `id -Gn` must no longer list `admin`, and
      `sudo -v` must be refused.
   4. Install, unlock and recover from the admin account from then on.
3. **Treat the Mac as decoration and do the real blocking at the box.**

Option 2 has one known leak I could not settle: on macOS 13+ a system
LaunchDaemon also appears in **System Settings → General → Login Items &
Extensions**, and turning it off there stops launchd from running it. Sources
disagree about whether a standard user needs an admin password for that
switch, and I found nothing authoritative for macOS 27 ([the clearest
write-up](https://n8felton.wordpress.com/2022/10/24/login-and-background-item-management-in-macos-ventura-13/)
is from Ventura and says any user can). Combined with the fact that **macOS
boots with pf disabled**, that toggle plus a reboot is an unblock with no
password. Test it yourself on Stage 1 — it is step 15 of the procedure below.

---

## 1. Why not just install it on your Mac

The likely bad outcome is mild: a `block drop out quick all` in a referenced
anchor, and no internet until you run the recovery command. Minutes.

The three outcomes worth avoiding by testing elsewhere first:

| Outcome | How it happens | Cost |
|---|---|---|
| **pf broken for the whole system** | `/etc/pf.conf` has a `load anchor ... from FILE` line and FILE is missing. The whole config fails to load, Apple's own anchors included (verified: docs/01, "A missing anchor file breaks the *whole* pf config"). | Firewall-dependent system features silently stop. Fixed by editing one file as root — but you have to know that's what happened. |
| **Blocked from every boot** | The anchor *file* holds a block, pf.conf loads it at boot, and the daemon crash-loops instead of correcting it. | Every reboot comes up blocked. Recovery needs a terminal you can still open — you can, but it isn't obvious under stress. |
| **Locked out of your own fix** | The recovery commands are written down somewhere you reach over the internet. | This is the one that turns ten minutes into an evening. |

The installer is built against all three: dry run by default, the anchor file
created before pf.conf mentions it, the candidate pf.conf parse-checked before
it is installed, a timestamped backup of pf.conf, and the recovery card
printed at the top of every run. None of that is a substitute for trying it
somewhere disposable.

---

## 2. Stage 1 — a throwaway macOS VM

**Free, needs no extra hardware, about an hour.** This is the one to do.

It needs an Apple Silicon Mac: only those run macOS guests through Apple's
Virtualization framework. (On an Intel Mac, use Stage 2, a second install on
an external disk.) Apple's licence allows up to two macOS VMs per host.

- **[VirtualBuddy](https://github.com/insidegui/VirtualBuddy)** — free, open
  source, purpose-built for macOS guests on Apple Silicon, downloads the
  installer for you. Requires a host on macOS 14 or later.
- **[MacVM](https://macvm.app/)** — also free and native; installs from an
  Apple IPSW.
- Avoid UTM for this: it is a QEMU front end, and macOS guests are not its
  strength. Avoid VirtualBox entirely on Apple Silicon.

**Snapshot before you install anything.** Neither tool needs a snapshot
feature for this: shut the VM down and duplicate its bundle in Finder. Restore
= delete the broken one, duplicate the copy back. Do this once the guest is
installed and updated, before Tidegate touches it.

### What the VM does and does not prove

| Proves | Does not prove |
|---|---|
| The install order, and that pf.conf survives it | Anything about Wi-Fi hardware — the guest has a virtio NIC, not an `en0` Wi-Fi interface |
| That the anchor is referenced, and that `doctor` says so | How your own installed software behaves (VPN clients, proxies, corporate agents) |
| That `pfctl -E` is taken and that pf reports `Status: Enabled` | Battery, sleep/wake and Wi-Fi-handoff edge cases |
| That the rules stop packets — `selftest --commit` runs in the guest | Whether *your* Mac's existing pf users (Internet Sharing, AirDrop) collide |
| **Reboot behaviour**, which is the thing most likely to be wrong | |
| That the uninstaller gates, and that `--force` is recorded | |
| That the cheats you'd actually reach for do or don't work | |

The guest runs the same macOS version as the host, which matters for one
specific reason: a developer report says pf block-all rules were ignored for
*some processes* on macOS 15.0–15.3.1 (research doc 3.1). `selftest` now
checks from a second process (`curl`) as well as its own sockets, so the VM
can catch a recurrence of that on 27.2.

### The menu bar app, inside the guest

The quicker path, and the one a user takes. On the host, build and stage:

```bash
cd macos && ops/build-app.sh
mkdir -p .build/vm-share && cp -R .build/Tidegate.app ops/vm-app-proof.sh .build/vm-share/
```

In VirtualBuddy's settings for the VM, add `macos/.build/vm-share` as a
shared folder (read and write); macOS guests see it under
`/Volumes/My Shared Files`. `.build` is hidden in the folder picker: press
⌘⇧. to show it, or copy `vm-share` somewhere visible first. In the guest:

1. Copy `Tidegate.app` to Applications and open it.
2. Click **Set Up Tidegate** and type the guest's admin password. Setup takes
   about a minute and ends with the menu showing **Internet available**, or
   with a reason it rolled back.
3. Click **Pause Internet** and **Resume Internet** once by hand, to check
   the menu itself.
4. In Terminal, with the Tidegate menu app running, run
   `sudo "<shared folder>/vm-app-proof.sh"`. Or let one line do steps
   1–4, replacing any older install, with one password:
   `sh ~/Desktop/V*/t*/go` (`macos/ops/vm-go.sh`, staged as `go` in the
   shared folder). It copies the folder out (root cannot read
   VirtualBuddy's shared folder), runs `vm-upgrade-and-prove.sh` with
   sudo, keeps the display awake so the VM cannot lock mid-run, and copies
   the logs back under `runs/`. Move the mouse in Terminal when asked; the
   bell and "you can leave" mean nothing else needs you. The app must be running
   because it tells the daemon that Terminal is in front. The script:
   - pauses, resumes and runs a timed pause;
   - turns the gate on;
   - simulates being away (`gate away`);
   - checks that a download started from Terminal still connects, and
     that the same download from a launchd job is refused.

   It ends with `PROVEN`, and its log and the service logs land in the
   shared folder.
5. Click **Uninstall…** and type the password. The menu should return to
   **Not set up**, and `ls /Library/LaunchDaemons | grep tidegate` should
   print nothing.

The CLI procedure below remains the test for the commitment layer, reboots
and tampering.

### The procedure, inside the guest

**Or let a script do it.** After step 1 (`tar -xzf ~/tidegate-vm.tgz`),
`sudo ~/tidegate-vm/ops/vm-proof.sh` runs steps 2–14 itself, asks for the two reboots (run it again after each), and ends
with `PROVEN` or the checks that failed, in
`/var/tmp/tidegate-vm-proof/log.txt` — bring that file back. It refuses to
run outside a VM. It has never run (nothing here can be root), so if it
stops on something that looks like its own mistake, finish by hand with the
table below. Step 15 is by hand either way.

Steps 1–12a are in the table; 13–15 need prose. **Run 13 and 14 between
steps 11 and 12**, while Layer 1 is still installed (the script does the
same); 15 is by hand, last. Each one names what must
happen; if it doesn't, stop and fix the code rather than working around it in
the guest. **Do not install a Swift toolchain in the guest** — copy the
release binary the host already built, so what you test is what would ship.

**Getting the files in.** In the guest, turn on Remote Login (System Settings →
General → Sharing, or `sudo systemsetup -setremotelogin on`) and read its
address from `ipconfig getifaddr en0`. Then from the host:

```bash
cd macos && swift build -c release && cd ..
stage=$(mktemp -d)/tidegate-vm && mkdir -p "$stage"
cp macos/.build/release/tidegatectl "$stage"/
cp -R macos/ops "$stage"/
cp shared/example-policy.json macos/ops/vm-test-policy.json "$stage"/
cp docs/03-installing-safely.md "$stage"/PROCEDURE.md
tar -czf /tmp/tidegate-vm.tgz -C "$(dirname "$stage")" tidegate-vm
scp /tmp/tidegate-vm.tgz <guest-user>@<guest-ip>:~/
```

One staging directory rather than two `tar` calls: `tar -r` cannot append to a
compressed archive, so the obvious two-step version fails on the second line.

Below, `CTL` is the installed binary. The installer puts it in
`/usr/local/libexec`, which is deliberately not on `PATH` — set it once:
`CTL=/usr/local/libexec/tidegatectl`.

Use `vm-test-policy.json` here, not the example: it blocks **all day**, with a
two-minute unlock wait and a three-minute unlock, so every step below starts
from a known state and none of them can pass merely because of the hour.
(The VM has no network while it is installed — drive it from its own
window, not over SSH.)

| # | In the guest | What must happen |
|---|---|---|
| 1 | `tar -xzf ~/tidegate-vm.tgz && cd ~/tidegate-vm` | `tidegatectl`, `ops/` and both policies present |
| 2 | `sudo pfctl -s info` | `Status: Disabled` — the baseline. macOS boots with pf off |
| 3 | `cp /etc/pf.conf /var/tmp/pf.conf.before` | the comparison for step 12. Not `/tmp`, which the reboot in step 7 may empty |
| 4 | `sudo ops/install.sh --binary ./tidegatectl --client laptop --policy vm-test-policy.json` | a dry run that prints every change and alters nothing — and says, in capitals, that committing cuts the network now. Read it |
| 5 | the same, plus `--commit --trial 30` | installs, and arms a self-destruct so a mistake frees the VM in 30 minutes |
| 6 | `sudo $CTL doctor --client laptop` | every check passes except the trial one, which must FAIL while armed. (`selftest` waits for step 11: it checks the internet is reachable first, which it is not under this all-day block) |
| 7 | `sudo reboot`, then set `CTL` again (shell variables do not survive a reboot), then `sudo pfctl -s info; sudo $CTL doctor --client laptop` | pf enabled again, anchor referenced, daemon running, rules follow the schedule. The thing most likely to be wrong |
| 8 | disarm the trial (the installer printed the command), then `sudo $CTL doctor --client laptop` | everything passes. From here on nothing is propping the steps up — an armed trial makes the watchdog stand down, which made the next steps pass without testing anything |
| 9 | `sudo pfctl -F all`, wait one tick, `sudo $CTL doctor --client laptop` | the daemon notices the anchor is no longer referenced and re-loads `/etc/pf.conf`; `REPAIRED` appears in `/var/log/tidegate.log` |
| 10 | `sudo launchctl bootout system/tidegate.daemon && sudo pfctl -a tidegate -F rules`, then wait up to five minutes | the rules come back with **nothing but the watchdog** to put them there: `sudo pfctl -a tidegate -s rules` shows the block again, the log says `WATCHDOG` enforcing (not "standing down"), and `doctor` FAILs that the daemon is not running. Then `sudo launchctl bootstrap system /Library/LaunchDaemons/tidegate.daemon.plist` |
| 11 | `sudo $CTL unlock request --client laptop --commit`, wait two minutes, `sudo $CTL unlock confirm --client laptop --commit` | a confirm before the two minutes is refused ("still waiting"); after it, `sudo $CTL status --client laptop` says unlocked *despite* the schedule, the network works, and three minutes later the block is back by itself (step 13 measures a download across that moment). Then `sudo $CTL unlock emergency --client laptop --commit` and, while it lasts, `sudo $CTL selftest --client laptop --commit`: **PROVEN** — packets stop, from its own sockets *and* from `curl`. The only step that proves enforcement. The block is back three minutes later |
| 12 | `sudo /usr/local/libexec/tidegate-uninstall --commit` — then again with `--force` — then `diff /var/tmp/pf.conf.before /etc/pf.conf` | the first is REFUSED (a block is in force); the forced one is recorded (`sudo grep enforcement_cleared /var/db/tidegate/audit.jsonl` prints a line — the uninstaller has removed `$CTL`, but keeps the ledger); `diff` prints nothing |
| 12a | reinstall with `--commit --trial 2`, wait three minutes, `sudo reboot` | after the reboot the network works, `launchctl print system/tidegate.daemon` finds nothing, and no `tidegate.*` plist is left in `/Library/LaunchDaemons`. (This once failed: an earlier version of the trial left the daemon's plist, so the reboot blocked again.) Finish with the uninstaller |

**13. Do open connections survive the block?** pf checks its state table
*before* its rules, so a packet matching an existing state entry is never
tested against the block. `selftest` checks this with one connection of its
own; this measures a real download across a real block. Do it during step
11's unlock, which ends by itself and brings the block back:

```bash
# During the unlock (step 11), a slow download that outlasts it:
curl -s -o /var/tmp/straddle --limit-rate 50k \
    'https://speed.cloudflare.com/__down?bytes=200000000' &
# ...the unlock ends, the block returns. Wait a minute for buffered data
# to land, then see whether the file still grows:
stat -f %z /var/tmp/straddle; sleep 30; stat -f %z /var/tmp/straddle
sudo pfctl -s state > /var/tmp/states-after.txt; kill %1
```

If the size stops changing, there is no bypass and nothing more to build. If
it keeps growing, keep `/var/tmp/states-after.txt` — that is the real output a
`doctor` check would have to parse, and it is why no such check is written
yet.

**14. Does a flush get recorded, and does a reboot look like one?**

The daemon notices when its anchor has been emptied and records it in the
ledger (`MacAgent.noticeIfOurRulesWereRemoved`). Two things need measuring,
and only a real install can answer either.

```bash
# While a block is in force. The daemon should restore the rules within a
# tick and write one enforcement_restored line.
sudo pfctl -a tidegate -F rules
sudo pfctl -a tidegate -s rules          # empty, briefly
sleep 35
sudo pfctl -a tidegate -s rules          # back
sudo $CTL log | grep enforcement_restored
sudo $CTL doctor --client laptop | grep "removed behind"
```

Then the harder question: **does a plain reboot produce a false positive?**
The check fires when the persisted file holds rules and the live anchor holds
none. On a boot where pf comes up without loading our anchor file, that is
exactly what the daemon would see, and it would report tampering that nobody
did.

```bash
sudo reboot
# after login, before touching anything:
sudo $CTL log | grep enforcement_restored
```

- **No new line** — the boot path populates the anchor before the daemon's
  first tick. Nothing to change.
- **A new line on every boot** — the check needs to know it is the first tick
  after a boot, and stay quiet for it. Record the finding in `docs/02`; do not
  "fix" it by weakening the check, because the flush case is the one that
  matters.

Until this is measured, treat a single entry just after a restart as
unexplained rather than as evidence. The GOTCHA in `MacAgent.swift` points
here.

**15. Two cheats worth trying by hand**, because the owner will think of them:

- Turn the daemon off in System Settings → General → Login Items &
  Extensions, as the *standard* user, and reboot. Does the switch ask for an
  admin password? Does the watchdog take over? This is the question §0 could
  not settle from documentation. If the switch works without a password,
  try again after the admin installs a configuration profile with a Managed
  Login Items payload (`com.apple.servicemanagement`, rule `LabelPrefix` =
  `tidegate.`). Apple documents that payload for MDM-enrolled Macs only
  (docs/01 §9); whether a hand-installed profile locks the switch is the
  thing to find out.
- Boot into Recovery (hold the power button → Options) and open Terminal.
  Apple Silicon has no single-user mode; Recovery is its equivalent. Record
  whether it demands an administrator's password before it will touch the
  startup disk — if it does, the hardened setup in §0 (option 2) closes this
  route too, because the owner does not hold that password.

If any step needs a command not in this procedure, that is a finding: write it
down in `docs/02` rather than improvising, because Stage 3 is your real Mac.

---

## 3. Stage 2 — a second macOS install on an external disk

**Optional. Best fidelity, needs an external SSD and about 45 minutes.**

Install macOS onto an external SSD, boot from it (hold the power button on
Apple Silicon → Options → pick the disk), and install Tidegate there. Real
hardware, real Wi-Fi, real boot path. The recovery story is as good as it
gets: hold the power button and boot back to the internal disk, which never
had any of it.

Worth doing if you intend to rely on the Mac layer rather than the box. Skip
it if the Mac is only ever going to be a speed bump.

---

## 4. Stage 3 — your actual Mac

Only after Stage 1 passes, and with a trial expiry armed.

Use **your own policy**, not the example — its schedule is someone else's.
Validate it first (`docs/policy.md`); `laptop` below is whichever client key
your policy gives this Mac.

```bash
cd macos && swift build -c release
.build/release/tidegatectl validate --policy ~/my-policy.json
sudo ops/install.sh --client laptop --policy ~/my-policy.json --trial 30
```

Read the dry run — it says whether committing blocks you right now. Then
re-run with `--commit` on the end.

`--trial 30` installs a second LaunchDaemon that removes Layer 1's enforcement
again in 30 minutes, whatever state it is in: it stops the daemon, flushes the
anchor, empties the anchor file and deletes itself. It compares a deadline
against the wall clock once a minute, so it survives sleep and reboots.

While a trial is armed, **`doctor` fails** — on that one check. That is
deliberate: a countdown to remove enforcement must never coexist with a clean
bill of health. Verify everything **while the trial is still armed**, so a
mistake undoes itself; disarm last. In this order, inside the 30 minutes:

```bash
CTL=/usr/local/libexec/tidegatectl
sudo $CTL doctor --client laptop        # every check ok except the armed trial
sudo $CTL selftest --client laptop --commit    # PROVEN (see below for when)
sudo reboot
# after logging in again (shell variables do not survive the reboot):
CTL=/usr/local/libexec/tidegatectl
sudo pfctl -s info | head -2           # Status: Enabled
sudo $CTL doctor --client laptop        # still only the trial FAILs
```

Only then disarm it, and check once more:

```bash
sudo rm /etc/tidegate/trial-expires-at && sudo launchctl bootout system/tidegate.trial
sudo $CTL doctor --client laptop        # all ok
tail -f /var/log/tidegate.log
```

`doctor` must be all `ok`. `selftest` must say `PROVEN`, and its three
during-block lines must agree: its own sockets, `another process` (curl), and
`connection held open` — if that last one says `still carrying data`, an open
tab outlives a block (step 13). **Until all of this passes, assume nothing is
enforced.** If the 30 minutes run out first, the trial removes everything;
install again and start over.

Run `selftest` while the schedule **allows** — it first checks that the
internet is reachable, so under a block it can only say "already offline".
GOTCHA: the daemon re-applies the schedule's rules every 30 seconds, and a
tick in the middle of the test lifts the test's block. A `NOT ENFORCED` while
`doctor` is all `ok` is worth one re-run before believing it (docs/05).

---

## 5. The recovery card

Print this. Keep it on paper, next to the machine. You cannot read it on a
blocked Mac, and that is the whole point.

```
TIDEGATE LAYER 1 — RECOVERY

Every `sudo` below needs an ADMIN account. If your daily account is a
standard one (the hardened setup), first:   su - <admin account name>
(it asks for that account's password), or log out and in as the admin.

Nothing gets out. IN THIS ORDER - flushing first does nothing, because
whichever job is still running reloads the rules on its next tick:
  sudo launchctl bootout system/tidegate.watchdog
  sudo launchctl bootout system/tidegate.daemon
  sudo pfctl -a tidegate -F rules

Both jobs come back after a reboot; for good:
  sudo /usr/local/libexec/tidegate-uninstall --commit --force

Still nothing, or pf itself looks broken:
  sudo pfctl -d                              # turn pf off entirely
  B=$(grep -L 'anchor "tidegate"' /etc/pf.conf.tidegate-backup.* | tail -1)
  echo "$B"                                  # must print a file name
  [ -n "$B" ] && sudo cp "$B" /etc/pf.conf   # newest copy WITHOUT our lines
  sudo pfctl -f /etc/pf.conf
  (Not simply the newest backup: the uninstaller makes one too, which still
  loads our anchor file — the file it then deletes. Restoring that copy
  breaks pf for the whole system.)

Blocked from boot and the Terminal is not enough:
  Apple silicon: hold the power button until "Options" appears -> Options
    -> Continue.   Intel: hold Command-R while it starts up.
  Disk Utility: select "Macintosh HD - Data" (or your data volume) -> Mount
    (it asks for a password if FileVault is on). Quit Disk Utility.
  Utilities -> Terminal:
    D="/Volumes/Macintosh HD - Data"         # your data volume's name
    rm "$D/Library/LaunchDaemons/tidegate.daemon.plist"
    rm "$D/Library/LaunchDaemons/tidegate.watchdog.plist"
    : > "$D/private/etc/pf.anchors/tidegate"
  BOTH plists: the watchdog enforces whenever the daemon is missing, so
  removing only the daemon's brings the block back at the next boot.
  EMPTY the anchor file, never delete it: /etc/pf.conf still has a
  `load anchor` line, and a missing file breaks pf for the whole system.

Remove everything, properly (once you can log in normally):
  sudo /usr/local/libexec/tidegate-uninstall --commit   # --force if a block is live
```

Safe Mode is *probably* also a way out — third-party LaunchDaemons are
generally not loaded there — but I found no Apple source that says so plainly,
so don't make it your only plan.

---

## 6. The order, as a checklist

- [ ] Decide which of the three honest choices in §0 you are making
- [ ] Print the recovery card
- [ ] Stage 1: VM, snapshot, then the procedure in §2 end to end (steps
      1–15), plus step 6 of `macos/README.md`'s manual test procedure,
      which covers cheats §2 does not
- [ ] Fix whatever that turns up; re-snapshot; run it again
- [ ] Optional Stage 2 if the Mac layer is meant to be load-bearing
- [ ] Stage 3: `--trial 30` on the real Mac, `doctor`, `selftest`, reboot, then
      disarm the trial
- [ ] Re-run `doctor` a day later. The checks that catch drift — pf disabled,
      the anchor de-referenced by an OS update — only help if you look.
