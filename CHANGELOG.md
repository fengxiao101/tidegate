# Changelog

Versions follow [semantic versioning](https://semver.org). Before 1.0, any
release may change the policy format or the install layout; each such change
will be listed here.

## 0.1.0 — 2026-12-11

The first public release.

### Status

- **Box (Layer 0):** proven in containers on OpenWrt 25.12 (procd) and Debian
  (systemd), on every push: packets stop, an unlock or the end of a window
  lifts the block, installs and uninstalls are gated, and a damaged policy
  plus a reboot still blocks. Not yet run on router hardware.
- **Mac (Layer 1):** tests pass on macOS, and the generated rules are accepted
  by the real `pfctl`. **Never installed, and never run as root.** Do not
  install it on a Mac you rely on until the VM proof in
  [docs/03](docs/03-installing-safely.md) has run.
- **iPhone (Layer 2):** not started.

### What it does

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
  place. `tidegate --version` and `tidegatectl --version` print the release.

### Known limits

- Anyone with root or admin rights on a device can undo that device's layer.
  That is why the box exists, and why the Mac layer is meant for a daily
  account without admin rights.
- A device can leave your network (mobile data, another Wi-Fi), and the box
  cannot follow it.
- Soft mode is DNS filtering, which DNS-over-HTTPS bypasses. `block_all` is
  the real block.
- Every known way around the block is tagged `BYPASS:` in the code. To report
  a new one: [SECURITY.md](SECURITY.md).
