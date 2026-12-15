# Architecture and build plan

Depends on `01-research-findings.md`. Read that first.

**How to read this file.** Sections 1–3 are the design: the constraint, the
threat model, and the layers — kept current. Section 4 is the build history:
each phase, then numbered "rounds" of findings in the order they were found,
with what was wrong and why it was fixed the way it was. That history is kept
on purpose — most of it is a record of things that looked fine and were not —
but it is not the place to learn what is true *now*. For that:

- what each layer can and cannot do today, and what is next:
  [`05-roadmap.md`](05-roadmap.md) (rewritten at each checkpoint, with a
  decision log)
- using it: the root [`README.md`](../README.md), [`policy.md`](policy.md),
  [`03-installing-safely.md`](03-installing-safely.md) and
  [`box/README.md`](../box/README.md)

Rounds from 2026-12-10 onward are recorded in the roadmap's decision log
(D5 onward) rather than appended here.

---

## 1. The design constraint

A blocker's value equals how hard it is to defeat. But anything you install,
you can uninstall. So the real design axis isn't "how do we block traffic" —
that's largely solved — it's **where does enforcement live, and what does it
cost to undo?**

Three places enforcement can live, in descending order of strength:

1. **Off-device** — a box on the network path. You'd have to physically change
   your network to defeat it.
2. **On-device, privileged** — a root daemon on macOS. Defeating it means
   deliberate admin work.
3. **On-device, sandboxed** — an iOS app. Defeating it means one tap in
   Settings.

And two sources of commitment, which are what actually make a blocker work:

- **Time** — the block can't be lifted for N minutes, no matter what.
- **Distance / third party** — the key is in another room, or another person
  holds the passcode.

The market has already proved this (research doc §5): Brick and Unpluq block
nothing themselves. They sell friction. **Build the friction deliberately
rather than hoping the technical enforcement holds.**

---

## 2. Threat model

The adversary is the owner, ten minutes from now, motivated and knowledgeable.
Every row is a real bypass we either close or knowingly accept.

| Bypass | Layer that closes it |
|--------|---------------------|
| Set the box clock forward to skip a wait | Closed — waits are monotonic |
| Reboot the box to escape a wait, or to stretch an unlock | Closed — a reboot restarts a wait and ends an unlock. Detected by the kernel's boot identifier, not by uptime alone: until 2026-12-10 a reboot was missed whenever the new boot's uptime was already past the old reading, which let one emergency run indefinitely across power-cycles. Pinned by three shared fixtures in both layers |
| Delete or corrupt lock.json to refill emergencies | Closed — the append-only ledger is the floor for the count, and the corrected number is written back. `doctor` still reports the attempt |
| Delete lock.json *and* the ledger | Open — accepted. Two deliberate deletions of root-owned files; the daemon log keeps a third record of every emergency |
| Race the scheduler's tick against a CLI transition to refund an emergency | Closed — every read-change-write runs under an exclusive lock on a sentinel beside the state |
| `tidegate clear` to drop the block instantly | Closed — refused while a block is on; `--force` is recorded and `doctor` fails until re-armed |
| Edit policy.json to delete the window | Closed for a running scheduler — it keeps the policy it started with, so this needs a restart; a committed `unlock` or `clear` refuses a file that differs from the one the scheduler loaded (both layers, since 2026-12-11); and a restart by hand onto a looser policy is written to the ledger as `policy_loosened`, naming each loosening |
| Restart the scheduler with a weakened policy | Accept — needs root on the box. See below. |
| `pfctl -a tidegate -F rules` on the Mac | Accept, but **recorded** — same mechanism as the box's flush, same one-tick gap. Whether a plain reboot also triggers it is unmeasured: docs/03 step 14. |
| `killall tidegatectl` / kill the box's daemon | **Does not work.** Measured: the kernel keeps the loaded rules, so the block stays in force with nothing running. The service manager restarts the box's daemon 5 s later, without limit: until 2026-12-15 procd gave up after five deaths within an hour, so killing it (or crashing it out of memory from the status page) five times froze the rules and the next block never started |
| `nft delete table inet tidegate` by hand | Accept, but **recorded**. Root on the box defeats the box; the daemon restores the rules within one tick and writes `enforcement_restored` to the append-only ledger, which `doctor` counts. Measured: the gap is one tick wide. |
| Delete the audit ledger too | Accept — two deliberate deletions, visible gap |
| Turn off the iOS app's Screen Time access | None — accept, or third-party passcode |
| Delete the iOS app | Strict mode (weak); third-party passcode |
| `sudo pfctl -d` | Detected — the daemon re-enables pf every tick; `doctor` fails while it is off |
| Reboot the Mac: pf starts **disabled** | Narrowed — the daemon re-enables it on its first tick. The boot-to-first-tick window cannot be closed from userland |
| `launchctl bootout` the daemon | Narrowed, and `doctor` now FAILS while the daemon is not running — the watchdog re-applies within 5 min, and both jobs return after a reboot unless the plists are deleted |
| Turn the daemon off in System Settings → Login Items, then reboot | Narrowed — the watchdog is a second job that has to be switched off too. Switch off both and nothing filters, possibly with no password. Layer 1 cannot close that; see docs/03 §0 |
| Delete the Mac's policy.json so the daemon cannot start | Closed — it loads the panic ruleset instead and keeps retrying. Was a silent unblock |
| `sudo pfctl -F all` to drop the anchor reference | Closed — the daemon notices the live ruleset no longer evaluates our anchor and reloads pf.conf to restore it |
| Keep a connection open across the start of a block | **Unproven.** pf lets packets matching an existing state entry skip the rules; `selftest` now holds a connection open and reports whether it survives. Answer pending a real machine |
| Boot into Safe Mode | **Unknown** — whether third-party LaunchDaemons run there is not verified. In docs/01 as an open question |
| Turn off automatic time and wind the Mac's clock past a window | Detected — every tick compares the wall clock against one that cannot be set, and logs a jump. Cannot be prevented: the schedule *is* the wall clock |
| Edit the Mac's policy.json to delete the window | Closed for a standard user — the daemon refuses a policy that is not root-owned and unwritable by others |
| Point the daemon at a policy you can edit | Closed — same check, on the path actually given |
| Replace the installed binary | Closed for a standard user — the installer refuses install paths root alone cannot control |
| `ops/uninstall.sh` to drop the block instantly | Closed — refused while a block is live; `--force` is written to the append-only ledger |
| Re-run the installer with a looser policy during a block | Closed — refused like the uninstaller; `--force` is recorded. Was an ungated unlock until 2026-12-10. Until 2026-12-11 the Mac let through a policy that still blocked *at that moment* (its window ending two minutes later), and `--trial 1` during a block; now any change, and any trial, during a block needs `--force` |
| Flush the live rules, then uninstall before the next tick | Closed — both gates ask the schedule and lock as well as the live rules (the box its scheduler, reading the last-good copy if the policy is damaged; the Mac the installed client and the policy its daemon loaded), and anything they cannot tell counts as a block. Was open until 2026-12-11 |
| `unlock request --commit --policy weak.json`, and its sideways variants | Closed — a committed change to the installed state takes the installed policy, the installed ledger and (Mac) the installed client, compared by device and inode so a symlink or the `/System/Volumes/Data` firmlink is the same file; `serve` is held to it too. Was an instant, year-long unlock, recorded as ordinary, until 2026-12-11 |
| Relay through an exempt device: a proxy app on a phone, `ssh -D` to another computer | **Accept, warned.** An exempt destination is reachable on every port, so anything there that reaches the internet can pass it back. `validate` warns about every range; the docs say to exempt single devices. Behind the box, the relay is blocked too when it is a client |
| SIGSTOP the Mac daemon, then load a ruleset that passes first | **Partly open** (admin only). A daemon that has not applied for three minutes counts as stopped — the watchdog enforces in its place and `doctor` FAILs — and a future-dated heartbeat file no longer fools it. A *replaced* (not flushed) anchor still goes unrecorded for a tick: an exact comparison waits on the VM measurement (docs/05) |
| A `pass ... quick` ahead of our anchor | Detected — `doctor` lists any; our own block is `quick` so nothing *after* it can undo it |
| Edit the lock store on the box to end a wait | Closed for a standard user — `doctor` checks that the files we obey are root's alone |
| Use DoH to skip our DNS | Firewall DROP (DNS was never the enforcement) |
| Switch to cellular | The box can't. On-device layer, or accept. |
| Join a different Wi-Fi | The box can't. Supervised SSID allowlist, or accept. |
| Hotspot off a second device | Accept — this is deliberate enough to count as friction |
| Unplug the box | Accept — physical, visible, deliberate |
| Reset the box to factory | Accept, but don't make it a one-click web UI action |
| Reboot to clear state | Policy persists on disk; rules re-apply on boot |
| Reboot the box to refill the emergency allowance | Closed — the ledger is on flash (`/etc/tidegate`). On OpenWrt `/var` is RAM, and until 2026-12-10 the ledger lived there: measured, 2 emergencies left before a reboot, 3 after |
| Damage `policy.json` so the box enforces nothing after a reboot | Closed — the box falls back to the last policy that loaded cleanly, and says so. Measured on OpenWrt and Debian |
| Make a web page submit an emergency unlock to the box's status page | Closed — POSTs from another site's page are refused (cross-site request forgery). Was open until 2026-12-10. DNS rebinding (the page's own name re-pointed at the box) got past the Origin check until 2026-12-11; now a POST must also be addressed to the box's own IP or name |
| Tunnel over DNS through the box's own resolver during `block_all` | **Accept** — the box filters traffic passing *through* it, not to it, so its dnsmasq still answers and forwards. Needs a prepared server outside (iodine); dropping DNS from blocked clients would also stop them finding the status page by name |
| Run the box's command from a directory holding planted code | Closed — every invocation uses `python3 -P` / `PYTHONSAFEPATH`. Was a way to run code as root via the keyholder's `sudo` until 2026-12-11 |
| Put a newline in a client key or a blocked domain, so the rest becomes an nft rule or a dnsmasq directive | Closed — keys and domains are limited to safe characters and every string refuses control characters, on both layers; the box's generators refuse unsafe text themselves, and any failure while building or loading rules now fails closed. Until 2026-12-11 a key could put a bare `accept` ahead of the drops with every check still saying "blocked" |
| Run the Mac as another client whose schedule is free (`install.sh --client phone`, `apply --commit --client phone`) | Closed — a client change during a block goes through the installer's gate, and committed commands refuse a client other than the installed one. Was an unrecorded unlock until 2026-12-11 |
| Block NTP upstream and power-cycle the box, so its clock is early | Accept, **warned** — no battery-backed clock; `doctor` warns until NTP has answered since boot. Failing closed instead is D15 in `docs/05-roadmap.md` |
| Identify a device by IPv4 only, then use IPv6 | Accept, **warned** — a `mac` covers both families; `validate` and `doctor` warn about any client matched in one family only |

**Root on the box defeats the box.** This deserves saying
plainly rather than burying in a row: anyone who can run `nft` on the box can
remove the rules in one command, and no amount of CLI gating changes that. The
`clear` gate and the ledger are worth having because they make the *easy* path
carry the same 15-minute wait as `unlock`, and make the hard path leave a mark
that `doctor` reports. They are friction and accountability, not prevention.

Real enforcement at this layer comes from the setup, not the software:

- the box is somewhere inconvenient, not on the desk;
- its root password is held by someone else, or written down and sealed;
- the ledger is read occasionally, so a bypass has a social cost.

If the owner holds root and nobody ever reads the ledger, Layer 0 is a
reminder, not a blocker. That's a legitimate choice — it just has to be an
informed one.

**The honest summary:** nothing here is unbypassable except a supervised device
or a passcode you don't hold. Everything else buys friction. That's fine — but
the UI must never claim more than it delivers (CLAUDE.md §4, *never silently
weaken enforcement*).

---

## 3. The layers

### Layer 0 — the box

```
modem/router ──WAN── [ BOX ] ──own SSID── laptop, phone, iPad
```

Your devices join the box's network. It does NAT, firewall, and DNS, so it sees
and controls everything that crosses it.

**Hardware:** start with a **GL.iNet GL-MT3000** — two radios, no USB adapter
chipset roulette — but **not on its stock firmware**: that is built on OpenWrt
21.02, whose Python (3.9) is too old for the box (it needs 3.11; docs/01 §11).
Use upstream OpenWrt 25.12.6 or later (docs/06); GL.iNet's own OpenWrt
builds are beta only (docs/01 §12). Only 25.12 is tested, in containers. A Raspberry Pi 5 is the fallback if we need more than
OpenWrt can do.

**Components:**

- `policy` — the schedule and blocklists. One JSON file, the single source of
  truth, read by everything else.
- `enforcer` — translates policy into `nftables` rules on the forward chain.
  DROP is the real enforcement.
- `resolver` — dnsmasq or AdGuard Home for domain-level blocking in softer
  periods. Convenience, not enforcement.
- `scheduler` — applies policy on a timer. Re-applies on boot.
- `lock` — holds the unlock delay. The one piece that must be hard to rush.
- `ui` — a small local web page: current state, time remaining, request unlock.

**Design notes:**

- Enforce **fail-closed**: if the enforcer can't apply rules, block rather than
  allow, and make the UI shout.
- Plain DNS (53) is redirected to the box and DNS-over-TLS (853) refused in
  the router's own firewall, not in our table (`box/ops/firewall-dns-notes.md`);
  `doctor` checks both are there. DNS-over-HTTPS cannot be stopped this way:
  `BYPASS:`, which is why soft mode is never enforcement.
- No SSH key for the box on the laptop. If getting in requires finding a cable
  and a keyboard, that *is* the commitment device.

### Layer 1 — macOS app and service

A small menu bar app is the normal control surface. A root background service,
run by `launchd`, owns enforcement; `tidegatectl` remains a developer and
diagnostic tool. The user-facing shape is specified in
[`07-menu-bar-app.md`](07-menu-bar-app.md).

The split matters: the app is easy to open and quit, but a session does not
depend on the app staying open. The service keeps the state and changes the
firewall. The app asks for bounded actions such as “start a 25-minute quick
pause” and displays the service's verified result.

- Daemon owns a `pf` anchor. Modes: `allow`, `soft` and `block_all`, the
  same three as the box. (An earlier draft planned allowlist and blocklist
  modes; they were never built.)
- **Useful finding:** `pfctl -n -f` parse-checks a ruleset with no root and no
  password, so generated pf rules can be validated in CI and in tests — unlike
  the nftables side, which needs the box. Loading them still needs root.
- Rules are generated in one module (`PfRuleset.swift`) and every call to
  `pfctl` goes through `Pfctl.swift`, whether the daemon or `apply --commit`
  makes it. One translation path, one place to audit.
- **Verify enforcement, don't assume it.** A `pf` bug was reported on macOS
  15.0–15.3.1 where some processes ignored block-all rules (research doc §3.1).
  Ship a self-test that actually tries to reach the network and reports
  honestly.
- Rules do **not** expire. An earlier draft said they would, "so a crashed
  agent can't strand the machine"; the opposite was chosen, deliberately: a
  rule that lapses when the daemon dies is a silent unblock, which CLAUDE.md
  §4 forbids. Stranding is handled instead by the trial self-destruct on a
  first install, the recovery card in docs/03 §5, and the uninstaller.

### Layer 2 — iOS app

- **Primary:** `FamilyControls` authorization → `ManagedSettingsStore` to
  shield apps and block web domains, `DeviceActivity` for schedules.
- **Commitment:** Core NFC tag as the unlock key, like Foqos. Optionally a
  Screen Time passcode held by someone else — the only genuinely unbypassable
  option.
- **Later:** `NEURLFilterManager` for system-wide URL filtering. Needs iOS 26
  and a PIR server we host. Phase 4 at the earliest.
- Document the supervised-device escape hatch (research doc §2.4) for maximum
  commitment. Don't build it into the product.

### Shared, not duplicated

All three layers need schedule arithmetic, policy representation, and unlock
state. **That's the repetition trap** (CLAUDE.md §3). Define the policy
*schema* once in `docs/` as the contract, implement it once per language, and
derive everything from it. Never let two layers hold their own idea of what
"blocked right now" means.

---

## 4. Build phases

Order matters. Each phase ships something usable alone.

### Phase 0 — Spike (a weekend)

Prove the box idea before investing in it.

- Flash OpenWrt 23.05 or later (stock GL.iNet firmware's Python is too old),
  get the box routing traffic.
- Hand-write `nftables` rules that DROP forward traffic for one client.
- Confirm from the phone that the internet is genuinely gone, and that the
  phone **can't get around it on that network**.
- **Also: file the Family Controls distribution entitlement request now.** It's
  gated and can take months. It costs nothing to have it waiting.

*Done when:* you can kill your phone's internet from the box, by hand.

### Phase 1 — the box, v1 — **enforcement proven in containers, untested on hardware**

- [x] `policy` schema and file format — `box/tidegate/policy.py`
- [x] `schedule` arithmetic, including midnight-crossing windows
- [x] `enforcer` with fail-closed fallback, `ruleset` nftables generation
- [x] DNS sinkhole blocklist for soft blocking
- [x] Scheduler loop, boot persistence units (systemd + OpenWrt procd)
- [x] Read-only status page with countdowns
- [x] 71 tests, all passing on a laptop with no `nft` installed
- [ ] **Run the manual test procedure in `box/README.md` on the box.**
      Nothing here is proven until packets actually stop.

*Done when:* a schedule you set on Monday still runs on Friday without you.

Deferred to Phase 2 on purpose: there is no route in the status page that can
lift a block. The seam is `POST /unlock`, and it should land together with the
time lock rather than before it.

### Phase 2 — Commitment layer — **unlock path proven in containers, timing proven by fixtures, untested on hardware**

- [x] Time-locked unlock, stored as an absolute instant so a restart can't
      shorten it — `box/tidegate/lock.py`
- [x] Confirm step after the wait, so maturing never auto-grants
- [x] Bounded grants; unconfirmed requests expire and cost the full delay again
- [x] Lifetime emergency allowance, counted and surfaced everywhere
- [x] Monotonic deadlines: moving the wall clock cannot shorten a wait, and a
      reboot restarts it. Replaced an earlier heartbeat design that only worked
      while the scheduler was running and couldn't tell a reboot from tampering.
- [x] Append-only audit ledger, so resetting the lock store is detectable
- [x] Per-client unlock scoping
- [x] Status page buttons, POST-only (a GET must never act)
- [x] 147 tests, all passing
- [ ] **Physical unlock token at the box** — deferred. An NFC reader on a Pi is
      real work, and the time lock is the part that does the heavy lifting.
      Revisit once there's usage data showing the delay isn't enough.
- [ ] Run the manual test procedure on the box.

*Done when:* you've tried to defeat your own system and it cost you something.

### Phase 2.5 — Hardening pass over Phases 1 and 2

Prompted by noticing that new features were being stacked on unverified
foundations. Defects found and fixed:

- [x] **Soft mode did nothing.** The blocklist file was written but dnsmasq was
      never told to re-read it, so domain blocking was inert until something
      restarted the service. Now reloads, and reports loudly when it can't.
- [x] **No address validation.** A typo in a policy IP reached `nft` as a
      syntax error, failing the apply and tripping fail-closed — one bad
      character took the whole network down. Now rejected at parse time.
- [x] **IPv6 was a syntax error.** Rules only ever emitted `ip daddr`/`ip saddr`,
      which match IPv4 only. Families are now tracked and emitted separately.
- [x] **No syntax precheck.** Generated rules are now validated with `nft -c`
      before loading, so a generation bug says what it is instead of looking
      like a mysterious apply failure.
- [x] **Duplicated ceiling-minutes maths**, one copy of which was wrong (10
      minutes displayed as 11).
- [x] **Naive datetimes accepted** into stored lock state, where they would
      explode on a later comparison far from the mistake.
- [x] `doctor`, which asks whether enforcement is *happening* rather than
      whether it *should be* — including whether the live rules match the
      policy, and whether configured devices are even visible on the network.
- [x] `ops/verify-from-client.sh`, the only thing that can prove packets stop,
      because the box is not the client.

#### Second round, found while building Phase 3

Writing the macOS layer meant re-reading the box's assumptions, which
turned up four more:

- [x] **`clear` was an ungated, unrecorded unlock.** `tidegate clear`
      removed all enforcement instantly: no wait, no confirm, no ledger entry.
      The 15-minute lock, the confirm window and the emergency allowance were
      all bypassed by one command, which made the entire commitment layer
      decoration. It now refuses while a block is in force and names
      `unlock request` as the alternative; `--force` overrides, is recorded as
      `forced`, and `doctor` fails until enforcement is re-armed. The gate
      lives in the enforcer, not the CLI, so the status page's buttons inherit
      it.
- [x] **The ledger recorded nothing about enforcement.**
      `ENFORCEMENT_CHANGED` and `FAILED_CLOSED` were declared constants that
      nothing ever wrote. So the audit log — whose stated purpose is answering
      "was the block ever actually in force?" — could only answer questions
      about unlock requests. Both are now recorded, on change only, so a tick
      every 30 seconds does not bury the events that matter.
- [x] **A typo'd timezone passed `validate`.** `America/New_Yrok` was accepted
      at parse time and only failed when a window was evaluated — so the one
      command you run before trusting a policy blessed a file that could never
      enforce anything. Resolution now happens in `parse`, through a single
      `resolve_timezone` that `schedule` also uses. `UTC` is special-cased
      because it needs no tzdata, which matters on a stock OpenWrt image.
- [x] **A comment lied about enforcement.** `main()` claimed `run` reloads the
      policy each tick. It does not — and must not: live reload would make
      editing `policy.json` a one-step unlock. The comment is corrected and
      the reasoning recorded where the decision lives.

A fifth, smaller one: the only existing test of `clear` passed the real clock,
so it was green purely because the suite happened to run outside the policy's
window. It would have failed at 10:00 on a Monday.

Still unproven, and honestly recorded in `box/README.md`: no `nft` has
ever parsed these rules, no dnsmasq has read the blocklist, and the service
files have never been installed. There is no Linux on the development machine.

*Done when:* `doctor` and `verify-from-client.sh` both pass on real hardware.

### Phase 3 — macOS agent — **code written, verified as far as root allows**

**Decision: a plain `LaunchDaemon`, not `SMAppService`.** The Layer 1 sketch
originally said `SMAppService.daemon`; this supersedes it.

`SMAppService` registers a helper the user approves in System Settings → Login
Items & Extensions — and that approval is **a switch sitting in a settings
pane**. One click stops enforcement. That is the precise weakness the research
found sinking consumer iOS blockers, where reviewers note Strict Mode can be
turned off in a tap (research doc §5). Shipping it knowingly would be strange.

A plist in `/Library/LaunchDaemons/` was meant to have no GUI toggle, so that
stopping it needs a terminal and a password. **That turned out wrong:**
current macOS lists it in System Settings → Login Items & Extensions, with a
switch (docs/03 §0, step 15). The terminal route is:

```
sudo launchctl bootout system/tidegate.daemon
```

That friction is the point. Two further advantages: no Developer ID or
notarization, and a SwiftPM package stays buildable and testable from the
command line, where an Xcode app target with an embedded helper does not.

`SMAppService` is still right if this is ever distributed to other people —
better install story, updates with the app. It is wrong for a personal
commitment device.

At this checkpoint the menu bar app was deferred as “cosmetic” because it
would bring back an Xcode app target. **That product decision was reversed on
2026-12-14.** A terminal-and-JSON workflow is not the intended Tidegate
experience. The menu bar app is now the product surface, with the command-line
tool kept as its engine test harness and diagnostics interface. The new
direction is recorded in [`07-menu-bar-app.md`](07-menu-bar-app.md).

The enforcement service still stays independent of the app. Quitting or
deleting a user interface must not silently end a locked session. A voluntary
quick pause, on the other hand, deliberately behaves like an ordinary one-click
toggle. Keeping those two session types distinct provides a Caffeine-like
default without pretending commitment mode is easy to switch off.

**The verification advantage.** On macOS the enforcer and the blocked machine
are the same computer, so unlike the Tidegate box the self-test can genuinely
prove packets stop. Combined with `pfctl -n -f` parse-checking rules without
root, this layer can be held to a higher standard than the nftables one from
the start.

- [x] Shared conformance fixtures so the Swift and Python implementations of
      the policy schema cannot drift apart silently.
      `shared/conformance/schedule-cases.json` (27 cases, 9 policies) and
      `policy-errors.json` (16 refusals), hand-written from the spec.
- [x] `pf` ruleset generation, validated against real `pfctl` in tests.
      Every generated ruleset is fed to `pfctl -n -f`, which parse-checks
      without root.
- [x] Enforcement self-test that actually tries to reach the network.
      `tidegatectl selftest` probes before, during and after, so
      "unreachable" is only reported as success when reachability actually
      changed. Written and unit-tested; **never run with `--commit`**, which
      needs root.
- [x] Root daemon, plist, install script. `tidegatectl run` (refuses to
      start without `--commit` or `--dry-run`), `ops/tidegate.daemon.plist`,
      `ops/install.sh` / `uninstall.sh`, both dry-run by default.

**Two mechanisms were added that the original plan did not call for, because
without them the fixtures and the sweep prove less than they appear to:**

#### Third round, found while answering "how do I install this safely?"

Re-reading Phase 3 against its own research doc, before touching a real
machine. Four of these were live defects, not polish:

1. **pf was never enabled after the first reboot.** The research doc already
   said the agent must hold its own `pfctl -E` reference; only `install.sh`
   did, and that reference is kernel state that dies at reboot. So every
   reboot left the rules loaded, the anchor referenced, `doctor` all green —
   and nothing filtered. `MacAgent.apply` now enables pf on every tick, and
   `doctor` checks `Status: Enabled` as a check of its own. This was the
   project's forbidden failure mode sitting in the code.
2. **The block could be overridden by a later `pass`.** `block drop out all`
   without `quick` is only the last match *so far*, and pf.conf warns that
   system services insert anchors at runtime. The ruleset is now first-match
   with `block drop out quick all` last (research doc, *`quick` is final
   across anchors*).
3. **The installer called a half-install healthy.** It searched pf.conf for
   the substring `anchor "tidegate"`, which also matches the `load anchor`
   line — so a config that loaded our rules at boot but never evaluated them
   passed as complete. Both lines are now matched separately and anchored to
   the start of the line, the same way `Pfctl.swift` already did it.
4. **Nothing checked who could edit the files we obey as root.** A policy, an
   anchor file or a plist writable by the blocked person's own account is an
   unlock with no password, no wait and no ledger entry — the cheapest bypass
   in the system, and invisible. Both layers now check ownership and mode of
   every path *and its parent directories* (`FileTrust.swift`,
   `files.trust_problems`), the daemon refuses to enforce an untrusted policy,
   and the installer refuses to install into a directory root alone cannot
   control. Intel Homebrew leaving `/usr/local` owned by the admin user is
   exactly this case.

And three smaller ones:

5. The box's `write_atomic` used a **fixed** temp name, so the scheduler and a
   CLI unlock could write it at once — one renaming the other's half-written
   lock state — and a symlink planted at that name would redirect root's
   write. Now per-process, `O_EXCL|O_NOFOLLOW`, with an explicit mode.
6. `uninstall.sh` was an ungated, unrecorded unlock: the same defect as
   `tidegate clear` in the second round, in the other layer. Now gated on
   the live rules, with `--force` written to the log.
7. The self-test only probed its own sockets, which cannot see the reported
   macOS 15 bug where pf's block-all was ignored for *some processes*. It now
   also asks `curl`, and a leak from either counts.

**Added for the first install on a machine you care about:** `install.sh
--trial MINUTES` arms a job that removes enforcement again at a deadline, so a
mistake costs minutes rather than an evening. `doctor` **fails** while it is
armed — a countdown to remove enforcement must never read as health. The whole
staged procedure is `docs/03-installing-safely.md`.

- `shared/conformance/mutation_check.py` breaks each implementation 17
  plausible ways and checks the fixtures notice. A fixture file that passes
  proves nothing until it has been shown it can fail. All 17 are caught.
- `shared/conformance/parity_sweep.py` compares the two layers at every half
  hour over three 8-day spans, two of them across a DST transition — 2304
  comparisons, full agreement. The fixtures say what the spec *means*; the
  sweep catches disagreement at moments nobody wrote a case for.

**What `pf` forced into the design.** Rules live in a named anchor, and an
anchor the main ruleset does not reference is *loaded but never evaluated* —
`pfctl -a tidegate -sr` lists the rules while nothing is filtered. That is
this project's forbidden failure mode arriving by accident, via `pfctl -F all`
or an OS update rewriting `pf.conf`. So `doctor` checks the reference in both
the live ruleset and the file, and reports "cannot check" as `skip`, never
`pass`. Separately, a *missing* anchor file makes the whole of `pf.conf` fail
to load, Apple's anchors included; the installer's ordering is built around
that and it refuses to create the state. Both verified — research doc, macOS
section.

*Done when:* the Mac blocks on schedule even off the home network, and the
self-test proves it rather than asserting it.

#### Fourth round, found while preparing the VM to install into

Seven more, found by asking "what else stops this blocking without anyone
deciding to?" rather than by re-reading the same code again.

1. **A missing policy file was a silent unblock.** `rm
   /etc/tidegate/policy.json` made the daemon throw on startup, and
   `KeepAlive` then crash-looped it forever: nothing blocked, everything still
   looking installed, and no error anyone would see. A policy we cannot read
   is not permission to stop blocking — the daemon now loads the panic ruleset
   and keeps retrying, and recovers by itself when the file comes back. It
   still refuses to start for a path somebody *typed*, because blocking a
   machine over a command-line typo would be its own disaster.
2. **A flushed ruleset stayed flushed.** `pfctl -F all` removes the anchor
   *reference* from the live ruleset without touching any file, which leaves
   our rules loaded in an anchor nothing evaluates — and the previous code
   reported it and carried on. The daemon now reloads `/etc/pf.conf` to put
   the reference back, but *only* in that exact state (on disk yes, live no),
   because the main ruleset has already been flushed there and a reload can
   only restore anchor points rather than destroy the ones other services
   insert at runtime.
3. **Every window started up to 30 seconds late.** The loop slept a fixed
   interval, so a block beginning at 09:00 began at 09:00:28 — a hole that
   repeats daily and closes itself before anyone notices. It now wakes for
   whichever comes first, the interval or the next boundary, landing one
   second after it.
4. **"Blocked" was only ever tested on new connections.** pf lets packets
   matching an existing state entry skip rule evaluation, and "I just keep the
   tab open" is the first thing anyone tries. `selftest` now also holds a
   connection open across the block and tries to use it, as a third
   independent axis alongside our own fresh sockets and curl's.
5. **One switch plus a reboot was an unblock.** macOS boots with pf disabled,
   and a system LaunchDaemon can be turned off in System Settings > Login
   Items & Extensions, possibly without a password. A second job
   (`tidegate.watchdog`, every five minutes) now enforces whenever the
   daemon is not running, so that takes two switches. It stands down while a
   `--trial` expiry is armed, and the trial script removes it outright —
   a safety mechanism the watchdog could out-vote would not be one.
6. **The box's countdown was an hour wrong twice a year.** Found by porting
   the same function to Swift and asking why the two disagreed. Python adds a
   `timedelta` to a zone-aware datetime by moving the *wall clock*, and
   subtracts two datetimes that share a tzinfo the same way, so any span
   crossing a DST change counted an hour nobody lives through. On fall-back
   night it told the owner a block ends an hour before it does. Both layers
   now do the arithmetic in absolute time; `shared/conformance` asserts the
   countdown in 17 cases and sweeps it at 4608 moments across both
   transitions, and the negative control confirms the old bug would now be
   caught.
7. **The printed recovery card did not work.** It said to flush the rules and
   then stop the daemon — in that order, the daemon reloads them on its next
   tick, so the flush achieved nothing. The watchdog made it worse. Every copy
   of those instructions now stops the jobs first and says that the order
   matters, and says that `bootout` leaves the jobs to return after a reboot.

#### Fifth round, found while porting the commitment layer to the Mac

Until now the Mac only followed a schedule: there was no way to ask for an
unlock, so the only ways out were waiting, `uninstall.sh`, or single-user mode.
`Lock.swift` + `LockStore.swift` + `LockKeeper.swift` port the box's state
machine (`request → waiting → confirmable → confirm → granted → expiry`), and
`tidegatectl unlock status|request|confirm|cancel|emergency` mirrors
`tidegate unlock` action for action. Four things surfaced while doing it:

1. **Two copies of the clock rules, and one of them masked bugs in the other.**
   `reconcile` decided whether a grant had expired or a reboot had invalidated
   it; `phase_of` then decided the same thing again, defensively. They agreed,
   so nothing was wrong *yet* — but `mutation_check.py` proved the duplication
   was already costing us: breaking `reconcile` outright (reboot no longer ends
   an unlock; the confirm window never closes) changed no observable answer,
   because the second copy covered for it. Both layers now reconcile inside
   every read and derive the phase from presence alone, so there is one
   implementation of "what did the clocks do to this record" — and no caller
   has to remember to reconcile first to get a true answer, which was a trap
   the conformance runner had already fallen into once.
2. **An unlocked Mac looked identical to an unblocked one.** An `allow` anchor
   is an empty file; nothing in it, in `status`, or in the daemon log said
   whether that came from the schedule or from spending an emergency. All three
   now carry the reason, and `status` prints what the schedule *would* have
   said. An enforcement system that cannot tell you why it stopped enforcing is
   not auditable.
3. **The lifetime emergency allowance lives in a writable file.** It has to:
   root owns it and root is the user. So `audit.jsonl` is append-only beside
   it, `doctor` compares the two, and `unlock status` prints a warning when the
   ledger has seen more emergencies than the state admits to. `uninstall.sh`
   deliberately leaves both — an uninstall that erased the ledger would be the
   quietest bypass in the system. `BYPASS:` tagged in `LockStore.swift`.
4. **A stale binary failed cryptically.** `install.sh` reads every path from
   `tidegatectl paths` so the two can't drift, and dies on an *unexpected*
   key — but a *missing* one (an old `.build/release` that predates
   `LOCK_STATE`) surfaced forty lines later as `LOCK_STATE: unbound variable`.
   It now checks that every key it needs arrived and says "rebuild it".

#### Sixth round, found by auditing the commitment layer against itself

Three defects and two holes in the test rig, all in code written the same day —
which is the argument for auditing new code rather than trusting that it was
written carefully.

1. **Nothing serialized read-change-write, in either layer.** Two processes
   write the lock state: the scheduler/daemon reconciles it on every tick, and
   the CLI transitions it on every `unlock` command. Both did load → change →
   save with nothing in between, so a lost update was a matter of timing. One
   direction costs a confirmed unlock the user was *told* they had; the other
   refunds a spent lifetime emergency, which is a bypass someone who
   understood it could trigger on purpose. Both layers now run the change
   INSIDE an exclusive `flock`, on a sentinel file beside the state — not on
   the state file itself, because an atomic save replaces that file and a lock
   on its inode would guard something nobody will read again.
2. **Deleting or damaging the state file refilled the lifetime emergency
   allowance.** The ledger existed to make that *detectable*; it now
   *prevents* it. The count in force is the higher of the two records, and the
   corrected number is written back on the next transition. The box's
   `load()` deliberately degrades a corrupt record to "idle" rather than
   crashing the enforcer, which is right — but that degradation was also
   reading "no emergencies used", so the resilience and the bypass were the
   same line of code.
3. **The daemon rewrote a root-owned file every tick** whether anything had
   changed or not. Found while fixing (1): the transaction saved
   unconditionally. It now writes only on a real change.
4. **A mutation that did not mutate.** The first negative control for (1)
   passed `LOCK_NB` instead of removing the lock — which still *takes* a free
   lock, so it changed no behaviour, survived, and looked exactly like a test
   blind spot. A negative control has to actually remove the property it
   claims to remove, and the way to tell is that a bad one looks like good
   news about your tests.
5. **The mutation tool only exercised the shared fixtures**, so properties
   that belong to one layer — file locking, the ledger floor — had no negative
   control at all. Mutations can now declare that the whole suite must catch
   them; 37 mutations, 29 against the fixtures and 8 against everything.

**Left open on purpose.** pf consults its state table before its rules, so a
connection with a state entry skips the block entirely. Apple's `/etc/pf.conf`
holds no filter rules — only anchor points — so in allow mode nothing creates
state and a block should bite connections that are already open. That is an
argument, not a measurement, and the measurement needs root: it is step 13 of
the VM procedure in `docs/03`. Nothing is built against it yet, deliberately —
a `doctor` check would have to parse `pfctl -s state` output that nobody here
has seen, and the fix of last resort (`pfctl -F states`) is global and would
tear down other software's connections, which is not something this project
should do quietly.

#### Seventh round — Layer 0's first contact with a real kernel

Until today, Layer 0's 6,300 lines had a firewall interface that only ever met
a stub: `nft.py` shells out to `nft`, every test substituted a fake, and the
development machine is a Mac where `nft` does not exist. So the generated
rulesets had never been read by nftables, and `nft.py`'s apply and list paths
had never run. A container runtime closed that gap — `nft -c` parses without
committing, and a container gets its own network namespace, so none of this
can reach the host.

What that turned up, in order of value:

1. **Packets actually stop.** `ops/verify-in-containers.sh` stands up a box
   with IP forwarding and a client routed through it, with a fixed MAC and IP
   so a policy can name it. A raw IP and a DNS name both go unreachable while
   the status page stays up, and a confirmed unlock makes the internet
   reachable again. This is the first evidence in the whole project that
   anything is blocked — every number before it described arithmetic and rule
   *generation*.
2. **The control probe matters more than the result.** The script fails loudly
   if the client cannot reach the internet *before* the block, because a
   broken route is indistinguishable from a working block. The first version
   of this test would have "passed" on a misconfigured network.
3. **Every nft match expression is now checked by nft**, not by us. `ether
   saddr`, `ip saddr`, `ip6 saddr`, `ip daddr`, `ip6 daddr` and the panic
   ruleset were hand-written strings validated only against our own
   expectations — the same author checking their own spelling.
   `tests/test_nft_syntax.py` runs nine of them through the real binary, and
   skips with instructions rather than silently when no runtime is present.
4. **`verify-from-client.sh` gave a confidently wrong diagnosis.** An
   unreachable status page was reported as over-blocking — "the rules should
   only filter the forward hook, never input" — when the real cause was that
   nothing was serving the page. It sent me looking for a firewall bug that
   did not exist. It now separates a refused connection (the box answered;
   the service is down) from a timeout (filtered), using curl's exit code,
   and says which.
5. **A missing timezone database is handled well.** A minimal Alpine has no
   zoneinfo, and `validate` failed with the right error and the right fix,
   naming `opkg install zoneinfo-core` for OpenWrt. That path had never
   executed either.
6. **`doctor` already catches the changed-MAC failure.** I had this down as a
   gap — a device whose MAC rotates silently falls out of the block — and it
   is not: there is a `devices visible` check that warns when a client the
   policy names is not on the network, with the static-lease remedy. Worth
   recording because I nearly built a second one.
7. **The box's CLI layer had no tests at all** — ~550 lines of dispatch
   deciding which command runs, with which paths, committing or not.
   Everything underneath it was covered, which is the comfortable half.
   `box/tests/test_cli.py` now pins the property that matters: the
   read-only commands cannot write, and the preview equals what would load.
8. **The first two tests I wrote for it were blind, and I only know because I
   tried to break them.** One asserted `rules` never shells out to `nft` —
   impossible to fail on a Mac, where `nft` does not exist, so every path
   fails closed long before trying. The other compared the preview against
   the real apply using a policy that blocked nothing at that hour, so a
   deliberately wrong derivation printed the same empty ruleset and passed.
   Both are now registered as mutations, and the fix for the second was to
   make the fixture block for real and assert the drops are present before
   comparing. **A new test is worth nothing until a mutation has failed it** —
   that is now the habit, not an afterthought, and it is the second time this
   project has caught itself writing a test that could not fail.

#### Eighth round — tampering with the live rules is now recorded

Found by measurement, not by reading: with the box blocking and the daemon
running on a 2-second tick, `nft delete table inet tidegate` gave the client
internet **immediately**, the block came back **within one tick**, and the
audit log held **nothing at all**. Killing the daemon, by contrast, left the
block fully in force — the kernel keeps the rules, so the adversary's first
instinct fails.

That silence contradicted this project's own design. `enforcer.py` already
said of the sanctioned bypass that "taking the hard path leaves a line in the
ledger" — and the hardest path left none.

Both layers now ask the kernel what it is holding *before* they overwrite it,
because a load is a full replacement: afterwards the rules look correct
whether or not they had been removed. When rules were written down and the
live ruleset has none, that is recorded (`enforcement_restored`) in the
append-only ledger, logged loudly, and counted by `doctor` as a **warning,
never a failure** — by the time anyone reads it the rules are back, so a red
line would be wrong and would train the owner to ignore red lines.

Three things this round turned on getting right:

1. **The two false positives matter as much as the true positive.** On the Mac
   an `allow`-mode ruleset contains no rules at all, only comments, so an
   empty anchor is correct — and at an `allow` → `block` change the anchor is
   legitimately still empty. A check comparing the live anchor against the
   ruleset about to load would have cried wolf on every window boundary. It
   compares against the *persisted file* instead, which holds the last thing
   written down, and both cases go quiet. There is a mutation for each.
2. **The message names no culprit.** A crash or an unlucky boot produces the
   same observation as a flush, so both layers report what was seen and list
   the possible causes. The first draft said "someone with root cleared them",
   which the code cannot know.
3. **What is still unmeasured is written down.** Whether a plain reboot makes
   the Mac's check fire is a real open question — it depends on whether the
   boot path populates the anchor before the daemon's first tick, which needs
   root to answer. It is step 14 of the VM procedure, and the GOTCHA in
   `MacAgent.swift` points there rather than pretending.

A side effect worth noting: the test helper for "the actual rules, comments
dropped" existed only in `PfRulesetTests`, and production needed the same
question. It moved to `PfRuleset.ruleLines` with the test calling it — one
definition, as §3 asks.

**A related measurement, with no code change.** A broken `policy.json` makes
the box's daemon refuse to start (exit 2, naming the line and column) while
the kernel keeps the rules it already had. So editing the policy to escape a
block does not work — but nothing ticks afterwards either, so a block that
should end at noon does not, and the status page is gone because the same
process serves it. `doctor` cannot help, because it reads the policy too. The
right fix was documentation, not code: a new fail-closed path here would mean
blocking a household's TV and printer over a typo, which is why the box
defaults to `policy accept` in the first place. Recovery is in the box README.

The Mac differs on purpose and should stay different: `PfRuleset.buildPanic()`
takes no policy and blocks everything but loopback, because the blast radius
is one machine whose owner asked for this. The box's `build_panic(policy)` can
only block clients the policy names. Same principle, different proportionality
— worth stating, because it looks like an inconsistency until you ask who else
is on the network.

**What this does not buy.** The flush still works; it is a bypass, not a
blocked hole. What changed is that it costs a permanent line in an append-only
file instead of nothing, and the gap is one tick wide (30 s by default). The
box's `doctor` says so, and says to lower `--tick` to narrow it.

#### Ninth round — soft mode had never worked

The last subsystem on the box that had never executed was `dns.py`: every test
substitutes a fake, and the development Mac has no dnsmasq. Run against a real
dnsmasq 2.93 for the first time, the result was unambiguous — the apply wrote
the blocklist, printed `soft: c` with **no warning**, and the blocked domain
kept resolving normally.

The cause is a documented rule the code had never met. dnsmasq's man page:

> "SIGHUP does NOT re-read the configuration file."

The blocklist is a file of `address=` lines in `/etc/dnsmasq.d/` — it *is*
configuration — so the ladder's last rung, `killall -HUP dnsmasq`, could never
apply it, and succeeded loudly while doing nothing. That also condemns
`systemctl reload dnsmasq`, whose `ExecReload` is a SIGHUP on at least some
distributions. Both rungs now use `restart`, and no signal is sent at all. The
cost is a sub-second DNS gap for the network at a window boundary; the
alternative was reporting success while filtering nothing.

The module's own header had warned about exactly this:

> "writing the file changes nothing on its own... without that the list sits
> inert until something restarts the service, and soft mode silently does
> nothing at all."

It was right, and it had been right for as long as the file existed. A warning
in a comment is not a test.

A second thing fell out of the same session. The code said
`address=/domain/` "answers with 0.0.0.0". It does not: with the address
omitted the answer is **NXDOMAIN**, for the domain and all its subdomains, and
`address=/domain/#` is the 0.0.0.0 form. Verified: `reddit.com` and
`www.reddit.com` both NXDOMAIN from one line, `example.org` untouched.
NXDOMAIN is the better answer anyway — a resolution failure reads as
"blocked", where a connection to 0.0.0.0 reads as "broken". Both findings are
in docs/01, §6 and §7, with the dated source.

`ops/soft-mode-check.sh` now runs this against a real resolver as part of
`verify-in-containers.sh`, with its own control probe (a resolver with no
upstream looks exactly like a working sinkhole). Restoring the old SIGHUP
ladder makes it fail with the right diagnosis, which is how the check was
confirmed to be worth having. Three unit tests pin the narrower rule: no rung
may send a signal, none may say "reload", and the ladder may not be empty.

One more gap closed in the same area, with no change to the rules. `dns.py`'s
header has always said soft mode is worth little unless the box also refuses
outbound DNS it does not serve, and `ops/firewall-dns-notes.md` gives the
rules — correctly placed in the **router's** nat and forward chains, because
tidegate rewrites `table inet tidegate` on every apply and would wipe
anything added there. So the operator is told to add them by hand, and nothing
checked that they had. A client that simply points itself at 8.8.8.8 skipped
the sinkhole entirely, no DNS-over-HTTPS required, and no output said so.
`doctor` now reads the *whole* live ruleset and warns when the port-53
redirect or the 853 refusal is missing — a WARN, never a FAIL, and skipped
outright for a policy that never uses soft mode, because a check that nags
about irrelevant things gets ignored. Verified both ways against a real
kernel.

**None of this makes soft mode enforcement.** DNS-over-HTTPS still defeats it
entirely, by design, and the `BYPASS:` note at the top of `dns.py` stands. What
changed is that soft mode now does the modest thing it claims to do, and says
so honestly when it cannot.

#### Tenth round — the direction nobody tests

Everything above asks whether the block works. The worse failure is the other
one: a block that does not **stop**. That makes this a trap rather than a
tool, and no unit test can tell you the daemon's own loop reaches the firewall
when the clock moves — the schedule arithmetic is pinned by 4,608 parity
comparisons, and none of them touches nftables.

Measured: with a window expiring two minutes out and a 2-second tick, the
client was blocked inside the window and had internet again eight seconds
after it ended, with nothing pressed and no command run. The drop rules in the
kernel went to zero on their own.

It is now a step in `verify-in-containers.sh` rather than a one-off, and it
runs by default despite costing up to eighty seconds of waiting: an optional
check for a trap-level property is a check nobody runs. It fails loudly in
both directions — if the client has internet while the window is in force,
nothing after that would mean anything.

The first attempt at this measured nothing at all. Policy times are `HH:MM`,
and the window I computed had already expired by the time the daemon read it,
so "the block lifted" was really "there was never a block". Minute granularity
is now handled explicitly: the window ends at the next minute boundary unless
that is less than twenty seconds away, which leaves time to observe the
blocked state first.

**A trap in the tooling, worth knowing before it fools you.**
`mutation_check.py` edits source files in place and restores them afterwards,
so anything else run against the tree while it is working reads a deliberately
broken codebase. A parity sweep run alongside it reported the two layers
disagreeing at a specific timestamp — a convincing-looking failure in the most
safety-critical check in the project, caused entirely by the mutation then in
flight. Run it alone, and re-run anything that overlapped with it.

**What is still not proven about Layer 0:** OpenWrt specifically, real Wi-Fi,
a device actually rotating its MAC mid-block, surviving a reboot, and the DNS
sinkhole (dnsmasq is absent from the test image, so soft mode's reload path
logs its warning and is deliberately not fail-closed).

**Still not done:** every claim above stops at the root boundary. Nothing has
been installed, no packet has been dropped, and `selftest --commit` has never
run. The next action on this layer is `sudo ops/install.sh --commit` followed
by `selftest --commit`, in a throwaway VM first, per `docs/03-installing-safely.md`.

### Phase 4 — iOS app

- **The entitlement application is drafted and ready to submit**:
  `docs/04-family-controls-entitlement.md`. It cannot be submitted from here —
  the form needs the Account Holder's Apple ID — and it has prerequisites:
  a paid membership, and a registered App ID for the app *and one per Screen
  Time extension*, because Apple requires the same request for each.
- Screen Time blocking and schedules (needs the Phase 0 entitlement).
- NFC unlock.
- `NEURLFilterManager` + PIR server only if Phases 1–3 aren't enough. Decide
  with real usage data; it's a large, ongoing infrastructure cost.

*Done when:* the phone is covered when you're away from the box.

---

## 5. Open questions

Decide these as they come up; don't block Phase 0 on them.

- Is a single box enough, or does it need to sit *behind* the house
  router so other people's devices aren't affected?
- Where does policy live when devices disagree — box as master, or sync?
- Does the iOS app ever get built, or is Screen Time with a partner's passcode
  plus the box enough? **Honest answer: possibly yes, and that's a good
  outcome.** Phase 4 exists to be cut.
- Throughput ceiling on the chosen hardware — measure in Phase 0, before the
  box is load-bearing.

---

## 6. Start here

Phases 0–3 are built. To use it, start at the README; for what is true now
and what comes next, `docs/05-roadmap.md`.
