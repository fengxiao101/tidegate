# Menu bar app: product and engineering brief

> **Superseded in part, 2026-12-14.** The app's main switch is now the
> on-demand gate, [`08-on-demand-gate.md`](08-on-demand-gate.md): On means
> "closed until needed", not "internet off". The rest of this brief still
> holds: the app/service boundary, verified status, setup and the state
> table. Quick pause and locked sessions below describe engine features that
> stay in the engine but leave the app's main menu.

> **Layout, 2026-12-18.** The menu is one status card (an icon, a word, a
> line, the switch), then "Stopped recently" and "Today's report"; every
> other option is in a Settings menu (`macos/Sources/TidegateMenuBar/MenuView.swift`).
> The sketches in §2 predate it.

This document describes the intended Tidegate experience on macOS. It is the
starting point for UI work. The command-line tool remains useful for tests and
diagnostics, but it is not the intended user interface.

## 1. Product promise

Tidegate should feel like Caffeine for internet access:

- it lives in the menu bar;
- its current state is understandable at a glance;
- pausing or resuming normally takes one click;
- first launch explains and performs the only administrator setup;
- no terminal or hand-edited settings file is part of ordinary use;
- it does not turn off Wi-Fi, quit apps, close windows, or disturb local files;
- a locked session is available, but only when the user deliberately asks for
  one.

The app is a control surface over the existing blocking engine. It does not
reimplement firewall, schedule, or unlock decisions in the UI process.

## 2. The basic menu

### Internet available

```text
Tidegate                         Internet available

        [ Pause Internet ]

Duration                         Until I turn it off  ›
Lock this session                Off
Schedule                         Off

Settings…                        Quit Tidegate
```

### Quick pause active

```text
Tidegate                         Internet paused

        [ Resume Internet ]

Active for                       24 min
Ends                             When I resume it
Local network                    Available

Settings…                        Quit Tidegate
```

### Locked session active

```text
Tidegate                         Locked · 42 min left

        [ Request early unlock ]

Ends                             3:30 PM
Unlock wait                      15 min
Emergency unlocks               4 left

Settings…                        Quit Tidegate
```

The menu should use words as well as color. A grey icon means available, a
filled icon means paused, a small clock means locked, and an exclamation mark
means Tidegate cannot verify enforcement. Color alone is not accessible and a
binary on/off icon cannot express a pending or failed change.

## 3. Two session types

### Quick pause

Quick pause is the default and behaves like a normal toggle.

1. Click **Pause Internet**.
2. The label becomes **Pausing…** while the background service applies and
   verifies the rule.
3. The menu reports **Internet paused** only after verification succeeds.
4. Click **Resume Internet** to stop immediately.

The user may optionally choose a duration such as 25 minutes, one hour, or a
specific end time. Expiry is automatic. There is no unlock delay.

### Locked session

Locking is an explicit checkbox or secondary action. Before starting, the app
shows the end time and the early-unlock delay in one confirmation sheet. Once
started, the primary control becomes **Request early unlock** rather than
**Resume Internet**.

An early unlock follows the existing state machine:

1. request the unlock;
2. wait for the configured delay;
3. confirm during a short confirmation window;
4. receive a bounded period of internet access.

The app explains this in ordinary language. Terms such as monotonic clock,
ledger, and fail-closed belong in Diagnostics, not the normal menu.

## 4. What “does not disturb normal activity” means

Tidegate changes packet filtering, not the rest of the desktop.

While a quick pause is active:

- Wi-Fi remains associated with the current network;
- apps, windows, audio, timers, and local files remain untouched;
- loopback traffic used by local development servers keeps working;
- DHCP and link-local traffic keep working so the Mac retains its address;
- local printers, shared folders, and other local devices should keep working;
- public internet destinations are unreachable;
- networked apps stay open and display their own ordinary offline behavior.

Keeping the local network available creates an easy bypass through another
device acting as a proxy. That is acceptable for a voluntary quick pause. A
locked session defaults to the existing stricter rules and allows only local
destinations the user explicitly selected. The UI must state that tradeoff
when a user changes it.

Tidegate should send at most one notification when a timed session starts and
one when it ends. Routine state changes should not open windows or steal focus.

## 5. First launch

The first launch has three short steps:

1. **Explain:** “Tidegate uses a small background service to pause internet
   traffic for this Mac. It does not turn off Wi-Fi or close apps.”
2. **Install:** request an administrator password once to install and start the
   service. Do not ask again for each toggle.
3. **Prove:** briefly apply a trial rule, check that a known public address
   becomes unreachable and then reachable again, and show the result.

If proof fails, the app returns to the uninstalled state and gives a clear
recovery action. It never says “Ready” based only on a successful file copy.

Schedule, lock settings, router pairing, and domain lists are skipped. They are
available later in Settings.

## 6. States the UI must represent

The service owns the truth. The app renders one of these service-reported
states:

| State | Meaning | Primary action |
|---|---|---|
| Needs setup | The privileged service is not installed | Set Up Tidegate |
| Available | Internet is not paused | Pause Internet |
| Pausing | A block was requested but is not yet verified | None; show progress |
| Quick pause | A voluntary pause is verified | Resume Internet |
| Locked | A locked pause is verified | Request early unlock |
| Unlock waiting | The early-unlock delay is running | Cancel request |
| Confirmable | The wait finished | Confirm unlock |
| Resuming | Removal was requested but is not yet verified | None; show progress |
| Scheduled | A schedule currently owns the block | Show schedule details |
| Problem | Desired and observed enforcement disagree | Open Diagnostics |

Quitting the menu bar app does not stop a session. The background service owns
the session and continues enforcing it. Reopening the app reconstructs the UI
entirely from service state.

## 7. Programmer's mental model

The macOS implementation has three process boundaries:

```text
┌─────────────────────┐      narrow local messages      ┌─────────────────────┐
│ Menu bar app        │ ──────────────────────────────▶ │ Privileged service  │
│ Runs as the user    │ ◀────────────────────────────── │ Runs as root        │
│ Displays state only │       verified state/events     │ Owns all decisions  │
└─────────────────────┘                                 └──────────┬──────────┘
                                                                  │
                                                                  ▼
                                                       ┌─────────────────────┐
                                                       │ TidegateCore + pf   │
                                                       │ Rules and checking  │
                                                       └─────────────────────┘
```

- The **menu bar app** is a normal SwiftUI app using `MenuBarExtra`. It never
  runs firewall commands and never edits root-owned state.
- The **privileged service** is the existing launchd-managed background
  process, extended with a small request API. It validates every request,
  persists sessions, applies rules, and verifies the live result.
- **TidegateCore** remains the only place that decides the effective mode,
  session transition, and generated rules.

The implemented quick-pause channel is deliberately smaller than XPC. The app
writes a bounded request in its Application Support directory and posts a
payload-free Darwin notification to wake the service. The service treats that
request only as a minimum: it can add a voluntary block, but a false “resume”
can never weaken a schedule or locked session. A root-owned status file sends
the verified result back to the app.

Locked-session actions are different because they can weaken a block. Those
should use a macOS XPC connection exposed by the service. XPC is Apple's
process-to-process messaging system. Before accepting a state-changing locked
request, the service must verify that the caller is the installed Tidegate
app. Without caller verification, any program running as the user could resume
a locked session.

The exact signing and caller-verification design needs a focused prototype
before UI implementation. It is a security boundary, not plumbing to improvise
at the end.

## 8. Service API shape

Keep the API about user intent, not firewall operations:

```swift
func status() async throws -> ServiceStatus
func startQuickPause(until: Date?) async throws -> ServiceStatus
func resumeQuickPause() async throws -> ServiceStatus
func startLockedSession(until: Date, settings: LockSettings) async throws -> ServiceStatus
func requestEarlyUnlock() async throws -> ServiceStatus
func cancelEarlyUnlock() async throws -> ServiceStatus
func confirmEarlyUnlock() async throws -> ServiceStatus
```

There is intentionally no `loadRules(String)` or `setMode(allow)` request.
The caller supplies a bounded user action; the privileged service decides
whether it is legal and which rules follow from it.

`ServiceStatus` needs both desired and observed state. For example, a pause may
be desired while the live firewall check says traffic is still allowed. That
is **Problem**, not **Internet paused**.

## 9. Saved settings and migration

The UI should own friendly preferences such as the last selected duration and
whether to launch at login. Enforcement settings and active session state must
remain root-owned so another ordinary process cannot edit them into an unlock.

The existing JSON policy remains an import/export and advanced configuration
format. The normal Settings screens edit a typed model and ask the service to
validate and save it. They do not expose raw JSON.

The first app release should support Mac-only settings. Router settings remain
separate until the Mac experience works end to end.

## 10. Implementation slices

Each slice should be usable and testable on its own:

1. **Done — native menu:** `MenuBarExtra` renders every state in §6 except
   the locked-session ones. `MenuState` in TidegateCore derives the state from
   the service's status alone, and is unit-tested; a request unconfirmed after
   10 s, or a status older than 90 s, shows **Not responding**.
2. **Done for quick pause — narrow service channel:** a bounded user request,
   immediate wake-up notification, and root-owned verified status. Caller
   authentication remains required before locked actions use this boundary.
3. **Code complete, root proof pending — quick pause:** start, verify,
   immediate resume, 25-minute or one-hour expiry, and local-network-preserving
   rules. A dry-run daemon picks up a click within a second (libnotify; the
   first CFNotificationCenter version never fired without a run loop).
4. **Setup done, root proof pending; uninstall and recovery to do:**
   `ops/app-setup.sh` installs with a trial self-destruct armed, proves the
   block with `selftest`, then keeps the install or removes it. One password
   prompt. Uninstall and a visible recovery path are still terminal-only.
5. **Locked sessions:** reuse the existing request/wait/confirm state machine.
6. **Settings and schedules:** replace routine policy-file editing.
7. **Done (2026-12-15), root proof pending — diagnostics:** "Check
   Tidegate…" in the menu lists, in plain words, whether Tidegate is set up,
   whether the service is checking in, whether protection is confirmed, and
   what changes it (watch week, Strict, remote access, open at login), with
   Copy. Built from what the app can read without root
   (`TidegateCore/Diagnostics.swift`, tested for jargon); `doctor` remains
   the technical check. The same slice added **Open at Login** (switched on
   by Set Up) and a notification when a timed pause ends by itself.

The first release does not need router pairing, iPhone support, domain-only
blocking, statistics, accounts, or cloud sync.

## 11. Acceptance checks for the first release

- A new user can install, pause, and resume without opening Terminal.
- After setup, pause and resume do not request an administrator password.
- The menu never reports a pause until a live check confirms it.
- Quitting and reopening the app does not change or lose the active session.
- A timed quick pause ends within one second of its displayed deadline.
- Wi-Fi stays connected and a local development server on `localhost` stays
  reachable throughout a quick pause.
- The public internet becomes unreachable during the pause and returns after
  resume.
- A failed service or firewall operation produces a visible Problem state and
  a recovery action.
- VoiceOver can identify the state and primary action without relying on icon
  color.
- The VM recovery procedure still works if the app itself will not launch.
