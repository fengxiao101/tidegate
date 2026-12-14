# Changelog

Versions follow [semantic versioning](https://semver.org). Before 1.0, any
release may change the policy format or the install layout; each such change
will be listed here.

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
