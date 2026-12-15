# Concepts: what Tidegate is built from

Every technology Tidegate uses, from the network up to the tools, in plain
words. Each entry says what the thing is and where Tidegate uses it. Each
section ends with commands to see it on your own Mac. They only read; none of
them changes anything.

For how the pieces work together, read
[The on-demand gate](08-on-demand-gate.md). This page is the vocabulary for it.

---

## 1. Networking basics

Learn these first: everything else assumes them.

| Thing | What it is | In Tidegate |
|---|---|---|
| **IP address** | A device's number on a network. IPv4 looks like `192.168.1.20`; IPv6 is the newer, longer kind (`fe80::1`). | Rules match on these. `Destination.of` in [Gate.swift](../macos/Sources/TidegateCore/Gate.swift) sorts addresses into loopback, local, Apple or internet. |
| **Port** | A number that picks which program on a machine a connection is for. Web is 443, DNS is 53. | Each connection the gate opens is pinned to exact ports. |
| **TCP / UDP** | The two ways to send data. TCP opens a connection first, with a handshake (SYN, SYN-ACK, ACK), and is reliable. UDP just sends packets. | A blocked TCP connection waits in **SYN_SENT** ("I said hello, no reply yet") and retries. That retry is what lets the gate open it about a second later. |
| **Loopback** (`127.0.0.1`, `lo0`) | The Mac talking to itself. | Always allowed, so `localhost` dev servers keep working. |
| **Private addresses** (`10.x`, `192.168.x`, `172.16–31.x`) | Addresses that exist only inside a home or office network. | "The local network": open only on trusted networks. |
| **Link-local** (`169.254.x`, `fe80::`) | Addresses for talking to devices on the same cable or Wi-Fi, with no router involved. | Always allowed out. |
| **DHCP** | How the Mac gets its IP address from the router when it joins a network. | Always allowed, or the Mac loses its address. |
| **DNS** | The internet's phone book: turns `apple.com` into an IP address. The server that answers is a **resolver**. | Lookups may go only to the resolvers macOS is set to use. Malware can smuggle data out through its own DNS server ("DNS tunnelling"). |
| **mDNS / Bonjour** | DNS for the local network, with no server: how AirPlay and printers find each other. | Always allowed. |
| **ARP / Neighbour Discovery** | How a device finds the hardware (MAC) address that goes with a nearby IP address. | Tidegate recognises a network partly by its router's MAC address. |
| **Incoming vs outgoing** | Who started the connection. | Incoming from the internet is always blocked while Tidegate is on. |

**Try it:**

```bash
ifconfig en0
```

```bash
scutil --dns | head -20
```

```bash
lsof -i -n -P | head -30
```

The last one lists every open connection on this Mac: the program, its
addresses and ports, and states such as `ESTABLISHED`.

---

## 2. The firewall: pf

The heart of the Mac side.

| Thing | What it is | In Tidegate |
|---|---|---|
| **pf** ("packet filter") | The firewall built into macOS, from OpenBSD. For each packet it checks a list of rules and decides pass or block. | All enforcement. [PfRuleset.swift](../macos/Sources/TidegateCore/PfRuleset.swift) writes the rules. |
| **`pfctl`** | The command-line tool that controls pf. | Run only from [Pfctl.swift](../macos/Sources/TidegateCore/Pfctl.swift). |
| **`/etc/pf.conf`** | The main ruleset macOS loads at boot. | Tidegate adds two lines to it ([PfConf.swift](../macos/Sources/TidegateCore/PfConf.swift)). |
| **Anchor** | A named sub-section of rules. | Tidegate's rules live in the `tidegate` anchor; single-connection openings in `tidegate/tidegate_away`. |
| **Table** | A named list of addresses that can change instantly, without reloading the rules. | Open vs closed is just filling or emptying `<tidegate_open>`. |
| **`quick`** | "If this rule matches, stop here." Without it, the *last* matching rule wins. | Every gate rule has it, so the rules read top to bottom. |
| **`keep state`** | pf remembers an allowed connection, so its later packets skip the rules. | Why closing the gate never cuts a download or call already running. |
| **`log` / `pflog0`** | Copies matching packets to a virtual network interface that carries only logged packets. | How the daemon hears about blocked attempts; also the data for the daily report. |
| **BPF** (Berkeley Packet Filter) | The kernel's interface for reading raw packets, as `tcpdump` does. | The daemon reads `pflog0` through it ([BlockedAttempts.swift](../macos/Sources/TidegateCore/BlockedAttempts.swift)). |

**Try it** (these read pf's state and change nothing):

```bash
sudo pfctl -s info
```

```bash
sudo pfctl -sr
```

```bash
man pf.conf
```

`man pf.conf` is long, but it is *the* reference. The sections on packet
filtering, tables and anchors are the ones that matter here. Then read
`PfRuleset.buildGate` beside it: that one function is the gate's firewall.

---

## 3. macOS system pieces

| Thing | What it is | In Tidegate |
|---|---|---|
| **Process, pid, parent** | Every running program is a process with a number (pid). The process that started it is its parent. | "Work you started" means one of its parents is an app you were using. |
| **root** | The all-powerful administrator account. Only root can change pf. | The daemon runs as root; the menu app does not. |
| **Daemon** | A background program with no window that runs all the time. | `tidegatectl run` ([Daemon.swift](../macos/Sources/tidegatectl/Daemon.swift)). |
| **launchd** | The macOS program that starts and supervises every other program. It is process 1. | Starts the daemon at boot and restarts it if it crashes (`KeepAlive`). |
| **LaunchDaemon vs LaunchAgent** | A LaunchDaemon runs as root, for the whole system. A LaunchAgent runs as a user, inside their login. | Tidegate is a LaunchDaemon. Malware often hides as a LaunchAgent, which is why a program nobody opened is denied. |
| **plist** | Apple's XML settings-file format. | The launchd job files in [`macos/ops/`](../macos/ops/). |
| **libproc** | A C library for asking the kernel about processes and their open files and sockets. | [SocketScanner.swift](../macos/Sources/TidegateCore/SocketScanner.swift) finds who owns a blocked connection. |
| **XPC** | Apple's way for two processes to send each other messages. | Menu app ↔ daemon ([Control.swift](../macos/Sources/TidegateCore/Control.swift)). |
| **IOKit, HIDIdleTime** | IOKit talks to hardware. HIDIdleTime is the time since the last key press or mouse movement. | "Are you here?", ten times a second ([Presence.swift](../macos/Sources/TidegateCore/Presence.swift)). |
| **Power assertions** | An app's request to stop the display or the Mac from sleeping, such as during a video. | Counts as attention, so the gate stays open during a film. |
| **CoreAudio, CoreMediaIO** | The audio and camera frameworks. | Detect a microphone or camera in use: a call. |
| **SystemConfiguration** | The framework for the current network settings. | Which DNS resolvers to allow, and which network this is. |

**Try it:**

```bash
ioreg -c IOHIDSystem | grep HIDIdleTime
```

```bash
pmset -g assertions
```

```bash
launchctl list | grep -i tidegate
```

```bash
ps -axo pid,ppid,user,command | head -40
```

Run the first one, wait a few seconds without touching anything, and run it
again: the number grows (it is in nanoseconds). The last one shows each
process's pid next to its parent's.

---

## 4. Identity and security

| Thing | What it is | In Tidegate |
|---|---|---|
| **Code signing** | A cryptographic stamp on a program saying who made it, which macOS checks as it runs. | The main way the gate tells known from unknown ([CodeIdentity.swift](../macos/Sources/TidegateCore/CodeIdentity.swift)). |
| **Developer ID, Team ID** | A signature from a developer Apple has registered (a paid account). The Team ID names the company. | An app and its helpers are linked by sharing a Team ID. |
| **Ad-hoc signature** | A signature with no identity behind it, as Xcode makes for your own builds. | Treated as "unvouched". Tidegate itself is ad-hoc signed today, so it pins its exact code hash instead. |
| **Notarization** | Apple scanning a Developer ID app before release. | Needed only if Tidegate is shared publicly. |
| **Threat model** | A written list of who the attacker is and what they can do. | [The on-demand gate](08-on-demand-gate.md) §4 and §8. Anything with root is out of scope. |
| **Fail closed** | When unsure, block; never quietly allow. | The panic ruleset; the menu shows only states the daemon has verified. |
| **Network Extension** | Apple's official framework for per-app network filters. | *Not* used: it needs a paid Developer ID. pf and libproc stand in for it, which is why connections are opened one at a time while you are away. |
| **SMAppService** | The modern, Apple-approved way for an app to install its own daemon. | Planned: replaces today's password-prompt setup once Tidegate is signed. |

**Try it:**

```bash
codesign -dv --verbose=4 /Applications/Safari.app 2>&1 | grep -E "Identifier|Authority|TeamIdentifier"
```

```bash
codesign -dv /usr/bin/curl 2>&1 | grep -E "Identifier|Authority"
```

Compare them with a third-party app such as Chrome. `curl` is Apple-signed
too, which is why the gate trusts Apple programs by identifier and folder,
not just by "signed by Apple".

---

## 5. Languages and tooling

| Thing | What it is | In Tidegate |
|---|---|---|
| **Swift** | Apple's programming language. | All of `macos/`. |
| **Swift Package Manager** | Swift's build tool; [Package.swift](../macos/Package.swift) defines the parts. | Three targets: `TidegateCore` (the logic), `tidegatectl` (daemon and CLI), `TidegateMenuBar` (the app). |
| **SwiftUI, `MenuBarExtra`** | Apple's UI framework; `MenuBarExtra` makes a menu bar app. | [TidegateMenuBarApp.swift](../macos/Sources/TidegateMenuBar/TidegateMenuBarApp.swift). |
| **XCTest** | Swift's unit-test framework. | `macos/Tests/`. |
| **FoundationModels** | Apple's on-device AI model. | Writes the daily report's summary paragraph ([DailyReport.swift](../macos/Sources/TidegateMenuBar/DailyReport.swift)). |
| **Python** | The box's language. | `box/tidegate/`. |
| **Conformance tests** | Shared JSON test cases that the Swift and Python code must both answer the same way. | [`shared/conformance/`](../shared/conformance/README.md), so the Mac and the box cannot drift apart. |
| **Mutation testing** | Breaking the code on purpose to check that the tests notice. | `shared/conformance/mutation_check.py`. |
| **A macOS virtual machine** | A Mac running inside your Mac, safe to break. | `macos/tools/vm/`, and the planned run as root ([The on-demand gate](08-on-demand-gate.md) §11). |

**Try it**, from the repository's top folder:

```bash
(cd macos && swift test)
```

```bash
./check-all.sh
```

---

## 6. The box (Layer 0, Linux)

| Thing | What it is | In Tidegate |
|---|---|---|
| **Linux, Raspberry Pi** | A small, cheap computer running Linux. | Sits between your devices and the internet. |
| **OpenWrt** | A Linux system made for routers. | One way to run the box. |
| **nftables (`nft`)** | Linux's firewall; it plays the part pf plays on the Mac. | [ruleset.py](../box/tidegate/ruleset.py) and [nft.py](../box/tidegate/nft.py). |
| **conntrack** | Linux's list of open connections, like pf's state table. | Cuts existing connections when a block starts ([conntrack.py](../box/tidegate/conntrack.py)). |
| **dnsmasq** | A small DNS and DHCP server. | DNS filtering on the box ([dns.py](../box/tidegate/dns.py)). |
| **systemd** | Linux's equivalent of launchd. | Keeps the box's service running. |

---

## A suggested learning order

1. **Networking basics (§1).** Spend an evening with `lsof -i -n -P` and
   `scutil --dns` until IP, port, TCP and DNS feel concrete.
2. **pf (§2).** Read `man pf.conf`, then `PfRuleset.buildGate` beside it.
3. **Processes, root, launchd and daemons (§3).**
4. **Code signing (§4).** Run `codesign` on a dozen apps.
5. **[Gate.swift](../macos/Sources/TidegateCore/Gate.swift):** about 250 lines
   that decide who gets through.
6. The rest of the Mac code, in the order a dropped packet travels:
   BlockedAttempts → SocketScanner → CodeIdentity → Gate → AwayGate.
7. The box last: it is hidden from the app today.
