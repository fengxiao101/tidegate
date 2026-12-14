# Verification

This document records what Tidegate's checks demonstrate and where their
evidence stops. It exists to keep short summaries in the README and roadmap
accurate.

## Most recent local verification

**Date:** 2026-12-14

**Tested code revision:** `0b49f60`; the documentation commit that adds this
record changes no runtime code

**Host:** Apple silicon, macOS 27.2

**Toolchain:** Python 3.12.7 and Swift 6.4.2 for the suite and mutations;
Docker 29.10.1 with Colima 0.10.3 for the container proofs

The normal suite and the mutation proof ran in a clean checkout of `0b49f60`
(a separate `git worktree`), so uncommitted work elsewhere could not affect
them. The container proofs ran from an unchanged temporary copy because macOS
privacy controls prevented Colima from mounting the repository's Desktop
directory; `box/` in that copy matched `0b49f60`, and the proof scripts were
not modified.

## Normal project suite

Command:

```bash
./check-all.sh
```

This suite runs:

- the Python unit and conformance tests;
- a warning-free Swift build and the Swift unit/conformance tests;
- a Python/Swift schedule parity sweep;
- the malformed-policy sweep;
- a check that every registered mutation still points to exactly one source
  location;
- documentation link validation;
- the Mac VM proof's physical-hardware refusal guard; and
- shell parsing with each script's declared shell.

The suite passed locally. It does **not** apply firewall rules to the host,
install a service, run every mutation, or prove physical router behavior.

## Router packet-path proof

Command:

```bash
box/ops/verify-in-containers.sh
```

The script creates a router container and a client container in their own
network. Before applying Tidegate, it requires the client to reach a public IP;
otherwise a later failure to connect would prove nothing.

Observed sequence:

```text
CONTROL: client reached the internet before any block
block_all: 1.1.1.1 unreachable
block_all: example.com unreachable
local Tidegate status page reachable
confirmed unlock: internet reachable again
scheduled window: blocked while active, reachable after it ended
soft mode: configured domains returned NXDOMAIN; unrelated domain resolved
```

This proves, in the container network used by the test, that:

- the generated `nftables` rules stop forwarded internet traffic;
- the local status page remains reachable during a block;
- a confirmed unlock reaches the firewall and restores access;
- the scheduler removes a block when its window ends; and
- the soft-mode domain list reaches a real `dnsmasq` resolver.

It does not prove behavior on physical Wi-Fi, a real router, a device that
rotates its MAC address, or a different network topology.

## Router installation and reboot proof

Command:

```bash
box/ops/verify-install.sh
```

The script boots OpenWrt with `procd` and Debian with `systemd` in separate
containers and uses each platform's real service manager.

Both paths completed the following checks:

```text
dry run changed nothing
install started the service and enforced the block
unsupported policy upgrade stopped before changing installed state
tighter policy accepted during a block; weaker policy refused
damaged policy plus reboot stayed blocked using the last good copy
uninstall refused during a block, even after the live table was deleted
forced uninstall was recorded and removed the installed service cleanly
```

This proves the installation, service, fallback, gating, and removal paths in
those container environments. It does not prove a firmware upgrade, physical
switch/Wi-Fi behavior, flash wear, or recovery on router hardware.

## Cross-implementation evidence

The current source contains:

| Evidence | Count | How the count is defined |
|---|---:|---|
| Hand-written conformance cases | 142 | Sum of the top-level `cases` arrays in the six conformance JSON files that define cases |
| Generated malformed policies | 583 | Number yielded by `shared/conformance/parser_fuzz.py` |
| Threat-model scenarios | 50 | Data rows in the bypass table in `docs/02-architecture-and-plan.md` |
| Registered mutations | 132 | Entries built by `shared/conformance/mutation_check.py` |

These numbers describe different things and should not be added together into
a single “test count.” Swift and Python test runners may exercise one fixture
case through more than one assertion, so runner test totals are also not used
as fixture counts.

## Mutation proof

Command:

```bash
python3 shared/conformance/mutation_check.py
```

The checker changes one source location at a time, runs the relevant suite,
and restores the file. A mutation is successful only when the suite fails for
the introduced defect. Merely confirming that all 132 source anchors exist is
not the same as running this proof.

On 2026-12-14 the proof ran twice, first from an isolated temporary copy and
then as `./check-all.sh --mutations` in the clean checkout described above.
Both runs caught all 132 registered mutations; none survived or hung. The
deliberate edits happened only in those copies, never in the working tree.

## Mac proof boundary

The normal suite builds the Swift implementation, runs its tests, and asks the
real macOS `pfctl` parser to validate generated rules. That is evidence that
the rules are syntactically acceptable and that the pure logic behaves as
specified.

It does not show that an installed root service can:

- enable `pf` after boot;
- make the current Mac lose network access;
- preserve the required local traffic;
- repair a flushed or replaced live ruleset; or
- recover safely after reboot and uninstall.

Those checks belong to `macos/ops/vm-proof.sh`, which must run in a disposable
virtual Mac. The normal test suite explicitly confirms that this destructive
proof refuses to run on physical hardware.

## Still unverified

- A physical OpenWrt or Debian router installation.
- Real Wi-Fi clients and MAC-address rotation.
- The privileged Mac installation and end-to-end network proof.
- Safe Mode behavior for the Mac service.
- The effect of a macOS update rewriting firewall configuration.
- Any iPhone implementation; none exists.
- The macOS menu bar app, which is in development and not part of this
  release.

These gaps are tracked in the [roadmap](05-roadmap.md). They should remain
visible in release notes and installation guides until the corresponding proof
has been run and recorded here.
