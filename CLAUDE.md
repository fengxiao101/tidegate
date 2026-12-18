# CLAUDE.md — Tidegate

Instructions for Claude Code working in this repository.

---

## 1. What this project is

**An on-demand internet gate for security** (purpose decided 2026-12-14).
When Tidegate is **on**, the Mac's internet is closed by default, opens the
moment something the user is doing needs it, and closes again once that is
finished. It should feel like normal internet, but most of the time nothing
can reach the Mac and background software (malware included) cannot reach
the internet. Incoming connections stay blocked while it is on. **Off** means
normal internet. **On does NOT mean "internet off"**: a pause switch was only
the first step. The design, threat model and phases are in
`docs/08-on-demand-gate.md`. Read it before any gate, UI or engine work.

Tidegate began as a **self-control blocker**: schedules, locked sessions, an
unlock that costs a wait, emergencies, a ledger, a router box. Those features
**stay in the engine, tested, and hidden from the app**. Do not delete them,
and keep docs honest that they exist. They are designed in
`docs/02-architecture-and-plan.md`.

The key platform finding from `docs/01-research-findings.md`:

> On iOS, no app can disconnect the device from the internet — Apple exposes no
> API to turn off Wi-Fi or cellular. Every on-device blocker is a *filter* the
> user can switch off in Settings. Enforcement that survives a moment of
> weakness must live **outside** the device, or behind a credential the user
> doesn't hold.

The engine has three enforcement layers:

| Layer | Name | Runs on | Strength |
|-------|------|---------|----------|
| 0 | **Box** | Small Linux box between devices and internet | Strongest — off-device |
| 1 | **macOS app + service** | The Mac | Strong — root packet filter |
| 2 | **iOS app** | The iPhone | Weakest — user-revocable by design |

The product is a simple macOS menu bar app, Caffeine-like: one On/Off
switch, a one-password setup, and no terminal or JSON in ordinary use. The
command-line tool is the engine's test and diagnostic interface.

**Anything that can turn protection off is a security boundary.** A
user-level process must not be able to flip the switch or weaken the rules.
`docs/08` §7 covers this.

Read `docs/08-on-demand-gate.md` before gate work,
`docs/07-menu-bar-app.md` before UI work and
`docs/02-architecture-and-plan.md` before enforcement work. Build in the
phase order of `docs/08` §8.

---

## 2. Comments

The owner is learning these systems while building them. Comment for a reader
who is smart but doesn't yet know `pf`, `nftables`, or NetworkExtension.

**Concise, not exhaustive.** A comment earns its space by saying something the
code can't. One or two lines. If you're writing a paragraph, the information
probably belongs in `docs/` with a one-line pointer here.

### Four rules

**1. Explain why, never what.**

```swift
// Bad — restates the code
// Set the enabled flag to true
manager.isEnabled = true

// Good — explains the system
// Only arms after saveToPreferences(). Reloads as false until the user
// approves the extension in Settings, so re-read before trusting it.
manager.isEnabled = true
```

**2. Define each domain term on first use in a file.** One line. The reader
opened *this* file, so don't assume an earlier file taught them.

```python
# nftables "forward" hook: packets routed *through* this box (device ->
# internet), not packets addressed to the box. That's our authority.
```

**3. Justify magic values where they're defined.** Include the unit and what
breaks if it changes.

```python
UNLOCK_DELAY_SECONDS = 900  # 15 min: long enough for an impulse to pass.
                            # Tuned by feel — revisit with real usage data.
```

**4. Tag the holes.** This project's adversary is the user ten minutes from
now. Make weaknesses greppable:

- `BYPASS:` a way around the block that we knowingly accept
- `GOTCHA:` surprising platform behaviour
- `TODO(phase-N):` deferred work, tied to a phase in the plan

```python
# BYPASS: a device can skip our DNS via DoH to 1.1.1.1. We blackhole known
# resolver IPs, but that list is incomplete by nature. The firewall DROP is
# the real defence — never present DNS filtering as enforcement.
```

### File headers

Short. What it does, why it exists this way, and the one thing that will bite
you. Skip any line that would be filler.

```swift
// PfRuleWriter — turns a BlockPolicy into pf rules and loads them via the
// privileged helper. pf is the only way to drop traffic for every process
// without Apple's gated NetworkExtension entitlement (research doc 3.1).
//
// WATCH OUT: pf rules are global state. A crash mid-session leaves them
// loaded; recovery is in HelperWatchdog.swift.
```

### Data shapes

Comment fields only where the type doesn't already say it — units, ranges,
invariants, surprises.

```swift
struct BlockPolicy {
    /// Punycoded already. Apple's URL filter Punycodes the requested URL
    /// before matching, so a raw dataset silently misses IDN domains.
    let blockedDomains: [String]

    /// Stored, not computed, so a restart can't shorten the lock.
    let unlockableAt: TimeInterval
}
```

---

## 3. Clean code

Comments explain code; they don't excuse it. If a comment is needed to make
something followable, try restructuring first.

- **No copy-paste.** Second occurrence of a pattern, extract it. The three
  layers will *want* to duplicate schedule arithmetic, policy translation, and
  unlock logic — don't let them. Shared concepts get one definition.
- **One source of truth per concept.** A policy, a schedule, a session state
  exists in exactly one place and is derived everywhere else. Parallel copies
  drift, and here drift means the block silently stops.
- **Watch for structural repetition,** not just identical lines: near-identical
  branches, parallel `if`/`switch` arms over the same cases, config duplicated
  between a file and the code that reads it. Collapse to a table or a loop.
- **Prefer obvious over short.** No chained ternaries or clever one-liners.
  Name intermediate values even when used once — the name is free
  documentation.
- **Small functions that read top to bottom.** If you can't describe one in a
  sentence, it's doing two things.
- Delete dead code and stale comments in passing. A wrong comment is worse
  than none.

---

## 4. Working agreements

**Research before building.** Anything touching a system API: check current
Apple/OpenWrt docs and record findings in `docs/01-research-findings.md` with a
dated link. These APIs change between OS releases. Don't code from memory.

**Platform truths — settled by research, don't re-litigate.** If you think one
is wrong, verify and update the research doc.

- `FamilyControls` / `ManagedSettings` / `DeviceActivity` are **iOS/iPadOS
  only** — not native macOS.
- `NEURLFilterManager` needs **iOS 26 / macOS 26** and a **PIR server we host**.
- `NEFilterDataProvider` needs a **supervised** device on iOS.
- `NEPacketTunnelProvider` used to block rather than VPN is **not supported by
  Apple** and risks App Review rejection.
- The Family Controls *distribution* entitlement is **gated**, approval takes
  days to months. Apply before you need it.

**Never silently weaken enforcement.** If a block can't be applied, fail closed
and surface an un-dismissable error. A blocker that quietly stops blocking is
worse than none, because it's trusted.

**Destructive operations need a dry run.** Firewall and network changes can
strand the machine offline. Each one gets a `--dry-run` that prints what it
would apply, a recovery procedure in the file header, and rules that expire
unless renewed where feasible. Test on the Pi first — it can be reflashed.

**No secrets in the repo.** Removal passwords, Screen Time passcodes, unlock
keys. Reference where they live, never the value.

---

## 5. Layout and conventions

```
CLAUDE.md
docs/01-research-findings.md     what's possible, with sources
docs/02-architecture-and-plan.md the design and build phases
docs/03-installing-safely.md     how to install Layer 1 without stranding a Mac
docs/07-menu-bar-app.md          the menu bar app's UI and app/service boundary
docs/08-on-demand-gate.md        the gate: purpose, threat model, design, phases
docs/09-open-gaps.md             every known unfixed gap; update it when one closes
docs/10-concepts.md              the technologies used, in plain words, to learn from
docs/11-the-engine.md            the self-control engine under the gate, for readers
box/                             Layer 0 — hardware box (Phase 1)
macos/                           Layer 1 — menu bar app + helper
ios/                             Layer 2 — Screen Time app
```

Directories appear as their phase begins; don't scaffold empty ones.

- **Box**: Python 3.11+, standard library first — it runs unattended, so
  dependencies are liabilities. Shell out to `nft` rather than binding a lib.
- **macOS / iOS**: Swift, SwiftUI, `async`/`await`. No third-party deps without
  a note in the plan doc explaining why.
- Four-space indent. Wrap comments at 80 columns.
- Test non-trivial logic, especially schedule arithmetic and policy
  translation. Network enforcement gets a documented manual test procedure —
  it can't be unit tested honestly.
