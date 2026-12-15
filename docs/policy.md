# The policy file

One JSON file says which devices exist, when each is blocked, and what an
unlock costs. Both layers read the same file and are tested to agree on every
answer it gives (`shared/conformance/`).

**Always validate an edit before installing it.** A policy that does not parse
is never loaded. The Mac fails closed — it blocks everything — until it is
fixed. The box keeps enforcing the last policy that loaded cleanly (it keeps a
copy, `policy.last-good.json`) and says so in its log and in every command.

```bash
# From the repository root:
macos/.build/debug/tidegatectl validate --policy my-policy.json
(cd box && python3 -m tidegate --policy ../my-policy.json validate)
# On a box where Layer 0 is installed:
tidegate --policy my-policy.json validate
```

**Validation is strict, on both layers.** A key the file does not define is
refused, anywhere in it: a typo such as `unlock_delay_minute` used to mean the
default silently. JSON has no comments, so keys starting with `_` are the
comments, and are skipped. `null` is refused too — leave a key out to get its
default. `validate` also warns about things that are legal but probably not
meant (no timezone, a client with no MAC, an exempt range, no unlock delay),
with the same wording on both layers.

## A complete example

[`shared/example-policy.json`](../shared/example-policy.json): a laptop blocked
on weekday mornings, everything blocked overnight, a soft evening.

## Top-level fields

| Field | Required | Meaning |
|---|---|---|
| `version` | yes | Always `1`. |
| `timezone` | no, default `"UTC"` | Exactly `"UTC"`, or an Area/Location name under one of the tz database's areas (`Africa`, `America`, `Antarctica`, `Arctic`, `Asia`, `Atlantic`, `Australia`, `Europe`, `Indian`, `Pacific`), spelled with its capitals, such as `"Europe/London"`. Abbreviations and offsets (`EST`, `PST`, `GMT-8`), `Etc/*`, `SystemV/*` and aliases such as `US/Eastern` are refused: they are fixed offsets that ignore summer time, so windows would drift an hour for half the year. Every time in the file is wall-clock time *here*, so a block stays at 9am whatever the machine's own clock setting. On OpenWrt this needs `zoneinfo-core` and your region's `zoneinfo-*` package. |
| `clients` | yes | The devices, by a short key you choose. |
| `windows` | yes | When blocks happen. May be empty. |
| `blocked_domains` | no | The list `soft` mode filters. |
| `exempt_destinations` | no | Addresses reachable even during a block. |
| `lock` | no | What an unlock costs. Defaults below. |

## `clients`

```json
"clients": {
  "laptop": {"label": "MacBook", "mac": "11:22:33:44:55:66"},
  "phone":  {"label": "iPhone",  "mac": "aa:bb:cc:dd:ee:ff", "ip": "192.168.1.120"}
}
```

- **The key** (`laptop`, `phone`) is what the Mac's `--client` names. Letters,
  digits, `_`, `.` and `-`, starting with a letter or digit, up to 32
  characters: it ends up on command lines and in generated rules, where a
  stray newline once turned the rest of a key into a firewall rule.
- **`label`** is for display; defaults to the key.
- **`mac`** and/or **`ip`** are how the *box* recognises the device. At least
  one is required. `ip` is a single IPv4 or IPv6 address — a range is refused
  (blocking a whole subnet by accident is a bad surprise; ranges belong in
  `exempt_destinations`).
- **On a Mac-only setup** the Mac is told which client it is (`--client
  laptop`) and does not use the address at all, but one is still required.
  Use the Mac's own: `ifconfig en0 | awk '/ether/{print $2}'`.
- **Give every device a `mac` if you can.** A MAC address is matched below
  IP, so it covers IPv4 *and* IPv6. A client known only by an IPv4 address is
  blocked only on IPv4 — and phones and laptops use IPv6 automatically when
  the network offers it (OpenWrt does by default), so most of their traffic
  would pass. IPv6 addresses are no better on their own: devices rotate them
  for privacy. `validate` and `doctor` both warn about a client matched by one
  address family only.
- **GOTCHA for the box:** phones and Macs use a different "Private Wi-Fi
  Address" per network, and can change it. If a device's address changes, the
  box no longer recognises it and it is not blocked. A static DHCP lease does
  not help: the lease is tied to the old address, so the device gets a new IP
  too. Turn off Private Wi-Fi Address for the box's network on every device
  the policy names. `doctor` warns when a named device is not on the network,
  and when devices the policy does not list are (they are never blocked).

## `windows`

```json
{"name": "sleep", "mode": "block_all", "days": ["everyday"],
 "start": "23:00", "end": "06:30", "clients": ["phone"]}
```

| Field | Meaning |
|---|---|
| `name` | Required. Shown by `validate` on both layers, and by the box's `status`. The Mac's `status` shows only the mode. |
| `mode` | `block_all`, `soft` or `allow` — see below. |
| `days` | Any of `mon tue wed thu fri sat sun`, or `weekdays`, `weekends`, `everyday`. A window that crosses midnight belongs to the day it **starts**: `"days": ["fri"], "start": "23:00", "end": "02:00"` runs Friday night into Saturday morning. |
| `start`, `end` | 24-hour `HH:MM` in the policy's timezone. The start minute is included and the end minute is not, so back-to-back windows never overlap. |
| `clients` | Optional. Omit it (or use `["*"]`) for every client. |

- **A whole day is `"00:00"` to `"24:00"`.** `24:00` means "until midnight" and
  is accepted only as an end. (Before it existed, the longest window was
  `00:00`–`23:59`, which leaves the last minute of every day unblocked.)
- **End before start crosses midnight**: `23:00`–`06:30` is overnight.
- **Equal start and end is refused** — it could mean "nothing" or "all day".
- **Overlapping windows: the strictest wins.** `block_all` beats `soft` beats
  `allow`, for whichever clients both windows cover.

## Modes, and what each one does on each layer

| Mode | On the box | On the Mac |
|---|---|---|
| `allow` | Nothing. | Nothing. |
| `soft` | The device's DNS lookups of `blocked_domains` (and their subdomains) fail. **Not enforcement:** DNS-over-HTTPS, which browsers use by default, walks straight past it. See `box/ops/firewall-dns-notes.md` for making it a little harder. | **Nothing at all.** The Mac has no DNS layer yet, and `status` says so rather than implying otherwise. |
| `block_all` | Drops everything the device sends through the box, except to `exempt_destinations`. The box itself stays reachable, so its status page and SSH still work. | Blocks all outgoing traffic except loopback, DHCP, link-local addresses and `exempt_destinations`. |

## `blocked_domains`

```json
"blocked_domains": ["reddit.com", "x.com"]
```

Used only in `soft` mode, only by the box. Hostnames only — letters, digits,
`-` and dots; an international name in its `xn--` form. One entry covers its
subdomains:
`reddit.com` also stops `www.reddit.com`.

## `exempt_destinations`

```json
"exempt_destinations": ["192.168.1.20", "10.0.0.5"]
```

Addresses or ranges (IPv4 or IPv6) that stay reachable during `block_all` —
your printer, a NAS. **Prefer single devices.** Everything you exempt can be
reached on every port, and any device that can reach the internet can pass
it back to you: a phone running a proxy app, another computer and `ssh -D`.
Exempting the whole LAN hands that to every device on it — on the Mac it is
the easiest way round the block, and `validate` warns about any range. (On
the box it matters less when every device is a blocked client, because the
relay is blocked too.) Exempting anything on the internet is a hole you made
yourself.

- **A range has no host bits.** `192.168.1.0/24`, not `192.168.1.5/24` —
  that is refused rather than guessed at, because the lenient reading once
  turned `192.168.8.1/0` into "the whole internet".
- **No wider than `/8` (IPv4) or `/16` (IPv6).** Anything wider is a typo, or
  an exception so large that the block means little.

## `lock` — what an unlock costs

```json
"lock": {"unlock_delay_minutes": 15, "confirm_window_minutes": 5,
         "unlock_duration_minutes": 30, "emergency_allowance": 5}
```

| Field | Default | Meaning |
|---|---|---|
| `unlock_delay_minutes` | 15 | How long you must wait after asking. The point: long enough for the impulse to pass. `0` is allowed, but then unlocking is a toggle, and `doctor` says so. |
| `confirm_window_minutes` | 5 | After the wait, how long you have to confirm. Miss it and you start again. At least 1. |
| `unlock_duration_minutes` | 30 | How long an unlock lasts. Always bounded: an open-ended unlock is just "off". At least 1. |
| `emergency_allowance` | 5 | Unlocks that skip the wait — **for the lifetime of the install**, not per day. Each one is counted in an append-only record, and deleting the state file does not refill them. |

The wait is measured on a clock that does not move when you change the time,
and a reboot restarts it — so neither changing the clock nor rebooting gets you
out sooner.

## Changing the schedule after installing

Edit a **copy**, validate it, then install it the same way you installed the
first one — the installer validates again before replacing anything.

On the Mac:

```bash
cp /etc/tidegate/policy.json ~/policy.json      # then edit ~/policy.json
/usr/local/libexec/tidegatectl validate --policy ~/policy.json
sudo macos/ops/install.sh --client laptop --policy ~/policy.json --commit
```

On the box, as root, from the directory you installed from. The installer
validates the file, copies it into place and restarts the service:

```sh
cp /etc/tidegate/policy.json ~/policy.json      # then edit ~/policy.json
tidegate --policy ~/policy.json validate
sh box/ops/install.sh --policy ~/policy.json            # dry run
sh box/ops/install.sh --policy ~/policy.json --commit
```

During a block, both installers take a new policy only if it is at least as
strict at every minute of the week — `tidegate --policy CURRENT compare NEW`
(or `tidegatectl compare NEW --policy CURRENT` on the Mac) shows the answer
and names each loosening. Anything looser is an unlock with no wait, refused
unless you pass `--force`, which is recorded in the ledger. Don't copy the
file into `/etc/tidegate` and restart by hand: that skips the check, though a
looser policy loaded that way is still recorded when the daemon starts.

Both daemons keep the policy they started with, on purpose: if they re-read
the file every tick, editing it would be an unlock with no wait.

Loosening the schedule this way needs root — which, on a well-set-up machine,
is exactly what the person being blocked does not have.
