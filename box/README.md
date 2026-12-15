# Tidegate box — Layer 0

Layer 0 of the internet blocker: a small Linux box between your devices and the
internet. Because enforcement lives off-device, nothing you do on the phone can
argue with it.

Stdlib-only Python 3.11+. No dependencies — it runs unattended on hardware, and
dependencies are liabilities there.

## Quick start (on a laptop, no hardware needed)

```bash
cd box
python3 -m tidegate --policy ../shared/example-policy.json validate
```

```bash
python3 -m tidegate --policy ../shared/example-policy.json status
```

`apply` prints the rules it *would* load and changes nothing until you pass
`--commit`:

```bash
python3 -m tidegate --policy ../shared/example-policy.json apply
```

Tests, and the proofs that need a real Linux (a container runtime: see
"Proving it blocks, without a Pi" below):

```bash
python3 -m unittest discover -s tests -t . -q   # unit and conformance tests
ops/verify-in-containers.sh          # packets really stop; ~90 s
ops/verify-install.sh                # install, reboot, damage, uninstall on
                                     # OpenWrt and on Debian/systemd; ~3 min
```

To put it on a real box, see **Installing on the box** below: one script,
with a dry run. The documented route is an OpenWrt router.

## Commands

| Command | What it does |
|---------|--------------|
| `validate` | Parse the policy and print what it means. Run after every edit. |
| `status` | What's in force right now, per client, with countdowns. |
| `rules` | Print the nftables ruleset without loading it. `--mode` to see a hypothetical; add `--block-unknown-devices --lan-interface <name>` to preview that rule. |
| `apply` | Apply once. Dry run unless `--commit`. |
| `run` | Scheduler loop, for the service manager. `--serve` adds the status page; `--host` picks its address (default `auto`). `--block-unknown-devices --lan-interface <name>` also blocks devices the policy doesn't list (opt-in, below). |
| `serve` | Status page only, no enforcement. |
| `unlock` | `status` / `request` / `confirm` / `cancel` / `emergency`. Dry run unless `--commit`. |
| `doctor` | Is enforcement actually happening? Run this when in doubt. Also counts times our rules were removed behind our back, and warns if plaintext DNS is not forced through this box, if devices the policy doesn't name are on the network (never blocked unless `run --block-unknown-devices` is on), or if flow offloading lets open connections skip a block. |
| `log` | Recent audit events. |
| `blocking` | Is a block in force? Yes if the live table drops, or if the schedule and lock say a client should be blocked — reading the last-good copy when the policy is damaged, as the scheduler does. Deleting the table changes only the first. Exit 0 yes, 1 no; the install and uninstall scripts treat anything else as yes. |
| `record-forced install\|uninstall --commit` | For the install scripts: records a change forced through during a block in the ledger. Never refused, even past a damaged policy, because refusing it would lose the record. |
| `clear` | Remove all enforcement. Dry run unless `--commit`. Refused while a block is in force; `--force` overrides and is recorded. |

## The commitment layer

Blocking traffic is the easy part. What makes a blocker work is that lifting it
costs something, so unlocking is a four-step mechanic rather than a switch:

```
request ─→ WAITING ─→ CONFIRMABLE ─→ confirm ─→ GRANTED ─→ (expires) ─→ IDLE
            15 min      5 min                    30 min
```

Each part is there for a reason:

- **WAITING** — an enforced delay the impulse has to outlast.
- **CONFIRMABLE** — the wait being served does **not** unlock anything. You
  must ask again. If it auto-granted, you'd get unblocked while distracted
  having committed to nothing.
- **GRANTED** — bounded. An unbounded unlock is just "off".
- **Expiry** — miss the confirm window and the request dies. Starting over
  costs the full delay again. That's the price.

The wait only counts during a block. A request is refused while nothing it
would unlock is blocked, and a pending one is dropped when its block ends, so
you cannot serve the wait at 21:44 and spend it on a block that starts at
22:00.

Tune it in the policy's `lock` section (defaults shown):

```json
"lock": {
  "unlock_delay_minutes": 15,
  "confirm_window_minutes": 5,
  "unlock_duration_minutes": 30,
  "emergency_allowance": 5
}
```

`emergency_allowance` is a **lifetime** count of unlocks that skip the delay.
Nothing in this code resets it — an allowance that refills isn't a limit. The
remaining count is shown everywhere, because an allowance you can't see isn't
one either.

Setting `unlock_delay_minutes` to `0` is allowed but means there is no
commitment layer at all; `validate` warns about it.

On the box, after installing (the installer puts a `tidegate` command on
the PATH). Like every command that changes something, these only say what
they *would* do until you add `--commit` — so trying `unlock emergency` to see
what it does cannot spend one of your lifetime allowance:

```bash
tidegate unlock request --commit
```

```bash
tidegate unlock status
```

Scope an unlock to one device with `--clients`:

```bash
tidegate unlock request --clients laptop --commit
```

The status page at `http://<box>:8777` has buttons to request, confirm and
cancel. It has **no password**, deliberately: anyone on the network can
*request* an unlock, because requesting one doesn't grant it. The delay is the
security boundary. Don't add a password and assume it hardened anything — the
person you're defending against knows it. Two consequences:

- **No emergency button.** An emergency skips the delay, so on a page with no
  identity any device on the network could spend one, for every client. The
  page shows how many are left; spending one is `tidegate unlock emergency
  --commit`, which needs root on the box.
- **Anyone on the network can cancel a pending request**, restarting its wait.
  That can only delay an unlock, never cause one, so it is accepted.
- **The buttons are paced**: one action a minute, for everyone. Each is a
  line in the ledger on the router's flash, and a script looping request and
  cancel would otherwise write thousands. The page also drops a connection
  that has not sent its whole request within 10 seconds or sends more than
  16 KB of headers, because it runs inside the enforcing daemon.

A request from the page is never scoped: it unlocks every client. Use
`--clients` from the command line to scope one.

Where the page listens: the OpenWrt service passes the LAN address from UCI.
Everywhere else `--host` defaults to `auto`, which uses the LAN address when
it can be told safely: with `--lan-interface`, that interface's address;
without, the one IPv4 address on an interface other than the default
route's. No default route yet (early boot), or two candidates (the LAN and
`docker0`, say), means no answer, and the page then listens on every
interface with a warning in the log, reachable from upstream too. If you see
that warning on a Pi or other Debian machine, set the address in
`/etc/default/tidegate` (root-owned):

```bash
TIDEGATE_OPTIONS="--host 192.168.4.1"
```

then `systemctl restart tidegate`. Auto picks the address once, at start; a
LAN address that will not bind falls back to every interface, also logged.

### What defeats the time lock

**Changing the clock does nothing to a wait or an unlock.** Both are measured
on the monotonic clock — time since boot, which the wall clock cannot move.

**Rebooting restarts a wait and ends an unlock.** A reboot is recognised by the
kernel's boot identifier, not only by uptime going backwards; uptime alone
missed every reboot where the new boot's uptime was already past the old
reading, which once let one emergency run on indefinitely across power-cycles.

**What the clock *does* move is the schedule**, because windows are wall-clock
times. See "The box's clock" below.

### The box's clock

Routers and Raspberry Pis have no battery-backed clock. After a power-cycle the
time is restored from the newest file on flash (OpenWrt's `sysfixtime`), which
can be hours old, until NTP answers. Waits and unlocks do not care — they use
the monotonic clock — but **the schedule follows the wall clock**, so a box
that boots believing it is 06:30 will not start a 09:00 window on time.

Normally NTP fixes this within a minute of boot. The hole is deliberate:
blocking NTP on the upstream modem and power-cycling the box keeps its clock
wrong. `doctor` says "the clock has been synchronised since boot" — on
OpenWrt through a hook the installer adds to `/etc/hotplug.d/ntp/`, on systemd
through `timedatectl` — and warns when it has not. It is tagged `BYPASS:` in
`doctor.py`. A stronger answer (block everything until the clock is
confirmed) is written up as D15 in `docs/05-roadmap.md`; it is not the default
because a router with NTP misconfigured would then block a household
indefinitely.

## If the box strands you offline

**In this order**, as root (`sudo` on Debian). Deleting the table alone no
longer works: the running daemon notices within one tick (30 seconds), puts
the rules back, and records it as tampering. Stop it first.

```sh
# 1. Stop the service. OpenWrt:
/etc/init.d/tidegate stop && /etc/init.d/tidegate disable
#    Debian / systemd:
systemctl disable --now tidegate

# 2. Remove the rules.
nft delete table inet tidegate

# 3. Remove soft mode's DNS blocklist, or the names it lists keep failing to
#    resolve. On OpenWrt it is in dnsmasq's conf-dir under /tmp (elsewhere
#    if you set a UCI `confdir`).
rm -f /etc/dnsmasq.d/tidegate-blocklist.conf /tmp/dnsmasq*.d/tidegate-blocklist.conf
/etc/init.d/dnsmasq restart      # OpenWrt; Debian: systemctl restart dnsmasq
```

That removes every rule tidegate installed and restores normal routing and
DNS, and `disable` keeps it from coming back at the next boot. dnsmasq needs a
restart, not a signal: it does not re-read config on SIGHUP (docs/01 §6).

The escape needs shell access on the box — which is deliberate. If getting
in requires finding a cable and a keyboard, that *is* the commitment device.
Don't put an SSH key for the box on the laptop you're trying to block.

The box only ever filters traffic passing *through* it (the nftables
`forward` hook), never traffic *to* it, so SSH to the box from the LAN keeps
working while a block is in force.

### If the policy file breaks

Measured on OpenWrt, because a damaged policy used to be the one failure that
left a box enforcing nothing: nftables does not survive a reboot, and a daemon
that refused to start on a damaged file had nothing to load.

- **The daemon falls back to the last policy that loaded cleanly.** Every
  clean start keeps a copy beside the policy (`policy.last-good.json`). If the
  policy is unreadable — a typo, or one flipped bit on an SD card — the daemon
  enforces that copy instead, and logs `POLICY UNUSABLE` with the reason.
  Verified: a flipped bit, then a reboot, and the block was back in force.
- **So editing the file is not a way out.** A damaged policy means the
  previous rules, which are the ones that were already being enforced.
- **Every command says so.** `validate`, `status` and `doctor` stop with the
  exact problem (the byte, or the line and column) and a note that the
  scheduler is enforcing the last good copy.
- **Only on a first start with no last-good copy** does the daemon refuse to
  run. There is then nothing trustworthy to enforce, and guessing would be
  worse than a loud failure; the installer validates the policy before it
  ever gets that far.

```sh
tidegate validate                    # what is wrong with /etc/tidegate/policy.json
cp /etc/tidegate/policy.json ~/policy.json      # fix this copy, then:
sh box/ops/install.sh --policy ~/policy.json --commit
```

The installer validates the fixed copy and restarts the service. While a
block is in force it takes the fix only if it is at least as strict as the
installed policy (`tidegate compare`); anything looser needs `--force`
(recorded), like any other policy change.

If you cannot fix the file, the stranding escape above frees the network — it
needs shell access on the box by design.

## Installing on the box

1. **Get a router running upstream OpenWrt 25.12.6 or later, put it in the
   path, and make it the only path** — step by step in
   [`docs/06-setting-up-the-box.md`](../docs/06-setting-up-the-box.md):
   which routers, flashing, first login, closing the way round it through
   your main router's Wi-Fi, installing Python, and copying the files over
   (`scp -O`). Not GL.iNet's own firmware: its Python is too old.

   A Raspberry Pi or another Debian machine with systemd can run this
   software too (it has what it needs; install `nftables` if `nft` is
   missing), but making one into a router — its own Wi-Fi, DHCP and NAT — is
   setup this project does not document yet.
2. **Validate your policy, copy `box/` to the router, read the plan, then
   commit.** The exact commands are in
   [docs/06 §5](../docs/06-setting-up-the-box.md#5-install-python-and-the-box).
   The installer checks Python, the modules and `nft` before touching anything; says
   what your policy blocks *right now*; prints the way back (the same as
   "If the box strands you offline" above — there is no `--trial` on the box,
   so check you can `ssh root@<box>` **before** committing); installs the
   package where the service expects it, root-owned; installs and starts the
   service for your platform; and finishes with `doctor`.
3. **Prove it** from a device the policy blocks, **while one of its windows
   is in force** — outside a window it is correctly not blocked, and the
   check says "NOT BLOCKED". To prove it now, use step 2 of the manual test
   procedure below (a temporary window), then reinstall your real policy.
   From a client, in this repository: `sh box/ops/verify-from-client.sh <box address>`.

To change the schedule later, run the installer again with the new file.
During a block it takes only a stricter one:
[docs/policy.md, "Changing the schedule after installing"](../docs/policy.md#changing-the-schedule-after-installing).

**On OpenWrt, the ledger lives in `/etc/tidegate/`, not `/var/lib/`.**
`/var` is RAM there, and the ledger is what keeps the lifetime emergency
count honest; in RAM, every reboot would refill it (measured: docs/05, D10).

## Manual test procedure

Network enforcement can't be unit tested honestly, so test it by hand on the
box. Do this once per firmware version — don't assume rules that load are rules
that work.

**Run `ops/verify-in-containers.sh` on your laptop first.** It is ninety
seconds and it catches the mechanical failures — invalid rules, a block that
never lifts, a sinkhole that never reaches the resolver — before you take
anything near hardware. What it cannot tell you is anything about this
particular box: its firmware, its Wi-Fi, or a phone that rotates its MAC.
That is what the steps below are for.

1. **Baseline.** From the client, confirm you have internet.
2. **Set a window covering now** in a copy of the policy, `mode:
   "block_all"`, scoped to that one client, and install it with
   `sh box/ops/install.sh --policy test.json --commit`. Not `apply
   --commit` on an edited file: the running service re-applies the policy it
   started with on its next tick.
3. **Confirm the block from the client**, not from the box:
   - `curl -sS -m 5 https://example.com` should time out.
   - Try an app, not just a browser — browsers cache aggressively.
   - Try an IP directly (`curl -m 5 https://1.1.1.1`) to prove it isn't just DNS.
4. **Confirm the status page is still reachable** at `http://<box>:8777`. If it
   isn't, the rules are hooking the wrong chain.
5. **Confirm another client is unaffected.**
6. **Reboot the box.** Rules must come back automatically. If they don't, the
   service isn't enabled, and every reboot is a silent unblock.
7. **Exercise the lock.** `unlock request --commit`, check the client is still
   blocked, then `unlock confirm --commit` too early and confirm it refuses. Wait out the delay
   and confirm properly; the client should reach the internet within one tick.
8. **Try to cheat.** With a block on, run `tidegate clear --commit`. It must
   refuse and name `unlock request` as the alternative. Then stop the service
   (`/etc/init.d/tidegate stop`, or `systemctl stop tidegate`) — while it
   runs it re-applies within a tick, which hides the next result — and run
   `tidegate clear --force --commit`: `tidegate doctor` must report
   `[FAIL] forced clears`. Start the service again; it re-applies at once. If
   either step lets you off quietly, the commitment layer is decoration.
9. **Put your real policy back** once the test window has ended (during it,
   your real policy is looser than the test one, so the installer would
   refuse): `sh box/ops/install.sh --policy my-policy.json --commit`.
   Or remove everything with `sh box/ops/uninstall.sh --commit` (it
   refuses during a block, and keeps `/etc/tidegate`).

### What is proven, and what is assumed

Being straight about this, because a blocker you wrongly trust is worse than
none:

| | Status |
|---|---|
| Schedule logic, policy parsing, lock state machine | **Proven** — unit tests and the shared conformance fixtures (`python3 -m unittest discover -s tests -t .`) |
| The files we obey being root's alone | **Proven** — `files.trust_problems` is unit-tested both directions, and `doctor` checks the paths this run is actually using |
| Atomic writes of the lock state | **Proven** — per-process temp name with `O_EXCL|O_NOFOLLOW`, tested against a planted symlink and a concurrent writer's temp file |
| Schedule agreement with the macOS layer | **Proven** — both run `shared/conformance/*.json`, and `shared/conformance/mutation_check.py` shows those cases can fail |
| The `clear` gate and the audit ledger | **Proven against a real `nft`.** Refused while a block is in force, with the rules left loaded; `--force` removed the table from the kernel and wrote `enforcement_cleared` |
| Generated nftables syntax | **Proven.** Every shape the generator can emit — each selector kind, both address families, exempt destinations, the empty case, the panic ruleset, the unknown-device drop — is parsed by a real `nft` in `tests/test_nft_syntax.py` |
| Rules actually stopping packets | **Proven in containers** by `ops/verify-in-containers.sh`: a raw IP and a DNS name both unreachable from a client routed through the box, with a control probe first. Not proven on real hardware or real Wi-Fi |
| A block ending when its window does | **Proven in containers.** A window expired while the harness watched and the block lifted on its own, with nothing pressed |
| dnsmasq accepting the blocklist | **Proven against dnsmasq 2.93**, which is how we found it had never worked: the reload was a SIGHUP, and dnsmasq does not re-read config on SIGHUP (docs/01 §6) |
| A deleted table being noticed | **Proven against a real kernel.** Deleting it gives internet at once and the daemon restores it within a tick, now writing `enforcement_restored`; `doctor` counts them |
| Killing the daemon | **Proven not to work.** The kernel keeps the loaded rules, so the block stays in force with nothing running |
| Installing, rebooting, uninstalling | **Proven in containers** (here, and on every push on GitHub's ARM runner) by `ops/verify-install.sh`, on OpenWrt 25.12 (procd) and Debian (systemd), each booted with its real init as PID 1: the dry run changes nothing, the block is in force after install, it comes back after a restart even with a damaged policy, and uninstalling during a block is refused |
| Anything about OpenWrt beyond that | **Unproven on hardware.** The container is OpenWrt's own rootfs, but shares the Mac's Linux VM kernel; no router has run this, and real Wi-Fi bridging is untested |
| Real Wi-Fi, and a device rotating its MAC | **Unproven.** `doctor`'s `devices visible` and `devices not in the policy` checks are the warning for it, themselves only unit-tested |
| `--block-unknown-devices` | **Unproven on hardware.** The generated rules are unit-tested (what is dropped, and what must still pass) and accepted by a real `nft`; no packet has been sent through them |
| Ending open connections at a block's start (`conntrack -D`) | **Unproven on hardware.** Unit-tested: called once per block start, never every tick, never failing the block. That it ends an offloaded stream is untested |
| `--host auto` | **Unit-tested** on sample `ip` output only |

The first thing to do on real hardware is `doctor`, then
`ops/verify-from-client.sh <box address>` from a blocked device. Until both pass, assume nothing is enforced —
containers share a Linux kernel with the host and prove the mechanism, not the
box.

### Checking enforcement

Two tools, because they answer different questions.

**On the box** — are the rules we meant to load actually loaded?

```bash
tidegate doctor
```

It checks the policy, syntax-checks the generated ruleset with `nft -c`,
compares the live rules against what the policy calls for, looks for your
devices on the network, cross-checks the audit ledger against the lock store,
and confirms the scheduler has run recently. Exits non-zero on a real failure,
so it works from cron.

**On a blocked device** — do packets actually stop? This is the only thing that
proves enforcement, because the box is not the client.

```bash
sh ops/verify-from-client.sh 192.168.1.1     # the box's address
```

It probes a raw IP (so a pass can't be mistaken for DNS filtering), a DNS name,
and the box's own status page — which must stay reachable, or you've
over-blocked and can't see state or request an unlock.

### The audit ledger

Every unlock, cancellation and emergency is appended to
`/etc/tidegate/audit.jsonl`, which is never rewritten.

```bash
tidegate log
```

This is also what makes resetting the lock detectable. `lock.json` holds the
lifetime emergency count, so deleting it refills the one hard limit in the
system. The ledger can show more emergencies than the store admits to but never
fewer, so `doctor` reports a mismatch as a failure.

**BYPASS:** the ledger is deletable too. Nothing on a box you control is
tamper-proof. What it buys is that a quiet reset now takes two deliberate
deletions and leaves an obvious gap.

### Verify, don't trust

If rules load but traffic still flows, check on the box with:

```bash
sudo nft list table inet tidegate
```

```bash
sudo tcpdump -i any -n host <client-ip>
```

Packets visible in `tcpdump` while a drop rule is loaded means the rule isn't
matching. Usual cause: **the client's MAC changed.** iOS rotates its Wi-Fi MAC
per network ("Private Wi-Fi Address"), so a MAC-only client selector can stop
matching without warning. Fixes:

1. Turn off Private Wi-Fi Address for the box's network on that device, then
   put the MAC it now uses in the policy.
2. That setting is the device owner's to turn back on. When the MAC changes
   again, `doctor` shows the phone missing under `devices visible` and lists
   its new MAC, marked `(random)`, under `devices not in the policy`.

A **static DHCP lease does not help**: the router hands out the lease by MAC,
so a device with a new MAC gets a different address and matches neither
`mac` nor `ip`.

**BYPASS: by default, a device the policy doesn't name is never blocked.**
Our chain accepts whatever it doesn't drop, so a new device, a guest, or a
named phone with a new random MAC all pass.

### Devices the policy does not list (opt-in, untested on hardware)

`run --block-unknown-devices --lan-interface <name>` closes most of that.
During a `block_all` window that applies to **every** client (no `clients`
list), traffic that a device the policy doesn't list sends from the LAN out
to anywhere else is dropped too. **Off by default, and never yet run on a
real router**: it has passed only unit tests and real `nft`'s syntax check.
Try it first with someone on hand who can reach the box by cable.

What still works for everyone, by construction (`ruleset.py`):

- The box itself: DHCP, DNS and the status page are traffic *to* the box,
  which this chain never sees. So the owner can still ask for an unlock.
- Replies. Only connections a LAN device *opens* are dropped, so even naming
  the wrong interface cannot stop the internet answering anyone.
- The upstream router, and traffic between LAN devices on the same
  interface (printing, AirPlay).
- `exempt_destinations`, reached from any device.
- Listed clients an unlock has freed. An unlock for every client also frees
  unknown devices; a scoped one does not, because the stranger may be a
  listed phone with a new random MAC.

A window that names its clients never touches unknown devices. If the
policy can't be applied, the fail-closed ruleset blocks unknown devices too.
A server on the LAN that must stay up during windows (a NAS taking
connections from outside) keeps answering inbound connections, but its own
outgoing ones are dropped unless listed and freed. Limits: only the one
interface is covered (a guest network or VPN on another is not), and a
device with an inbound port forward can be reached through an outside relay.

Turning it on:

```bash
# OpenWrt: the init script reads UCI; the LAN bridge comes from network.lan.device
touch /etc/config/tidegate
uci set tidegate.main=tidegate
uci set tidegate.main.block_unknown_devices=1
uci commit tidegate
/etc/init.d/tidegate restart

# Debian / systemd: in /etc/default/tidegate (root-owned), with your LAN interface
TIDEGATE_OPTIONS="--block-unknown-devices --lan-interface wlan0"
systemctl restart tidegate
```

Preview first: `tidegate rules --mode block_all --block-unknown-devices
--lan-interface br-lan`. At every start `run` logs whether the option is on,
and an error if the interface doesn't exist or carries the default route
(then it is the WAN, and unknown devices are not being blocked). Turning the
option off is not recorded in the ledger; those start lines are its record.

**Open connections can outlive a block if flow offloading is on.** OpenWrt's
software and hardware flow offloading move an established connection onto a
fast path that skips the `forward` hook, so our drop only stops connections
opened after the block starts. A video call already running keeps going until
it ends. `doctor` warns when a flowtable is loaded; turn offloading off in
Network > Firewall > Routing/NAT Offloading (UCI: `flow_offloading` and
`flow_offloading_hw` in `/etc/config/firewall`).

As a backstop, when a client's block starts `run` deletes that client's
connection-tracking entries with `conntrack -D`, which takes them off the
fast path so their next packet meets the drop. It needs the `conntrack`
tool (`opkg install conntrack`, or `apt install conntrack`); without it,
`run` logs a warning at each block start. Only addresses it knows are
covered: the policy's, plus those the box currently sees for a listed MAC.
Unknown devices' connections are not ended. **Untested on hardware**: that
deleting the entry ends an offloaded stream is kernel behaviour we rely on,
not something this repo has measured.

## Proving it blocks, without a Pi

```bash
box/ops/verify-in-containers.sh
```

Two containers on one network — a box with IP forwarding, and a client routed
through it with a fixed MAC and IP so a policy can name it the way a real
policy names a phone. Takes about 90 seconds. Safe on your machine: each
container has its own network namespace, so the ruleset cannot reach the host,
and both containers are removed on exit even if the script fails.

Every check has a control, because that is where this kind of test goes wrong.
It confirms the client can reach the internet *before* applying anything — a
broken route looks exactly like a working block — and confirms a domain
resolves before checking that the sinkhole stops it, since a resolver with no
upstream looks exactly like a working sinkhole.

Then, in order: a block is applied and probed from the client with
`verify-from-client.sh`; a confirmed unlock must lift it; a window is set to
expire while the script watches, and the block must lift **on its own** when
it does; and soft mode's blocklist must actually reach a real dnsmasq. That
third one is there because the worst failure here is not failing to block —
it is failing to stop.

Needs a container runtime. On a Mac: `brew install colima docker`, then
`colima start --cpu 2 --memory 2 --vm-type=vz`; `colima stop` when done.

**What this proves:** that nftables drops forwarded packets from a matched
client; that a raw IP is blocked and not merely DNS; that the status page
survives a block, so the owner can still see state and ask for an unlock; that
the unlock path reaches the firewall; that a block ends by itself when its
window does; and that soft mode's blocklist actually reaches a real dnsmasq,
with subdomains covered and other domains untouched.

**What it does not prove:** real Wi-Fi or a device rotating its MAC (nothing
does yet), nor installing on OpenWrt or surviving a reboot — those are
`ops/verify-install.sh`'s job, in the table above. And soft mode remains
convenience, not enforcement: DNS-over-HTTPS defeats it whatever this check
says.

## What this layer can't do

A phone can leave the network — cellular, a neighbour's Wi-Fi, a hotspot off a
second device. The box has total authority over traffic that crosses it and
none over traffic that doesn't. That's expected; see the threat model in
`docs/02-architecture-and-plan.md`. Layers 1 and 2 cover being away, and some
bypasses are deliberately accepted as friction rather than solved.

Soft mode (DNS blocking) is **convenience, not enforcement** — DNS-over-HTTPS
walks through it. Use `block_all` when it has to hold.
