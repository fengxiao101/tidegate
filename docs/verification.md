# Verification

This document records what Tidegate's checks demonstrate and where their
evidence stops. It exists to keep short summaries in the README and roadmap
accurate.

## Most recent runs (2026-12-19)

### CI: every check, every mutation and the container proofs

**Run:** [GitHub Actions run 50435884338](https://github.com/fengxiao101/tidegate/actions/runs/50435884338),
started by hand, 03:09 to 05:05 UTC

**Tested code revision:** `4b81c81`

**Runners:** Ubuntu 24.04 with Python 3.11.18 and 3.13.18; macOS 26.7.3
with Swift 6.3.3

Every job passed:

| Job | What it showed |
|---|---|
| box tests (Python 3.11 and 3.13) | The router service's unit and conformance tests |
| tests, parity and fuzz (macOS) | `./check-all.sh`: both implementations, parity, malformed policies, docs and shell checks |
| real nftables, OpenWrt and systemd installs | The two container proofs below, from a CI machine |
| every box test can fail (mutations) | 77 of 77 Python mutations caught |
| every Mac test can fail (mutations) | 209 of 209 Swift mutations caught |

Both mutation jobs ended with "no surviving mutants": all 286 registered
mutations were caught.

### Mac app: VM run 11

**Tested code revision:** `926de1f` (the build with M14's fix, and the
proof with the A10 and G2 checks)

**Machine:** a disposable macOS 27.2 VM. The app replaced the previous
install through its own setup, then `macos/ops/vm-app-proof.sh` ran as root.

**Result:** 53 of 54 checks passed. In that VM the proof showed that:

- a pause blocks the public internet by address and by name, while
  localhost and the gateway still answer and the Mac keeps its network
  address, and a timed pause ends on time (1 s after its deadline);
- with the gate on, the internet is open while you are present, and closes
  once you are away: a download you started from Terminal still connected
  (in 1 s), the same download from a launchd job was refused, and so was a
  launchd job reaching Apple's network (G14);
- the daily report names the refused program and who started it (A9), and
  records no download you started as refused (A10);
- "Stopped recently" lists the refused launchd job, counts connections
  rather than retries (A11), and offers no Allow for a tool built into
  macOS;
- in the watch week the launchd job's connection goes through and is listed
  as would-have-stopped, and the gate closes again when the week ends;
- remote access and the DHCP server get their rule tables filled and
  emptied as expected, and the service recognises a trusted network by its
  router (G2);
- in Strict, the gate is closed while you are present, a Terminal download
  connects (its first connection took 1 s) and a launchd job is refused;
- a replaced anchor is noticed within one tick and Tidegate's rules are put
  back, with no false alarm before anything changed; and
- three selftests pass with the service running.

The one failure: "public internet reachable again", a single 5 s try right
after a resume. The same check passed 18 times in runs 1 to 10, the timed
pause that followed ended on time with the internet back, and the check now
retries for up to 15 s and prints how long the internet took to return. It
has not yet run in that form. Runs 1 to 10 and the overnight soak are in
[docs/09](09-open-gaps.md).

## Local verification of 2026-12-14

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

The source at `4b81c81` (2026-12-19) contains:

| Evidence | Count | How the count is defined |
|---|---:|---|
| Hand-written conformance cases | 145 | Sum of the top-level `cases` arrays in the six conformance JSON files that define cases |
| Generated malformed policies | 583 | Number yielded by `shared/conformance/parser_fuzz.py` |
| Threat-model scenarios | 50 | Data rows in the bypass table in `docs/02-architecture-and-plan.md` |
| Registered mutations | 286 | Entries built by `shared/conformance/mutation_check.py` |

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
the introduced defect. Merely confirming that every source anchor exists is
not the same as running this proof.

On 2026-12-19 CI ran it on `4b81c81` and caught all 286 registered
mutations (see the run above). On 2026-12-14, when 132 were registered, it
ran twice, first from an isolated temporary copy and then as
`./check-all.sh --mutations` in the clean checkout described above. Both
runs caught all 132; none survived or hung. The deliberate edits happened
only in those copies, never in the working tree.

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

Those checks belong to the VM proofs, `macos/ops/vm-app-proof.sh` and
`macos/ops/vm-proof.sh`, which must run in a disposable virtual Mac. The
normal test suite explicitly confirms that the destructive one refuses to
run on physical hardware.

VM run 11 (above) showed, in a VM, that the installed service cuts the
Mac off during a pause, keeps the local traffic it must, and restores a
replaced ruleset; it also uninstalled the previous version cleanly first.
It did not reboot the VM. Enabling `pf` after boot and recovering after a
reboot belong to `vm-proof.sh`, which has never run (docs/09, E2).

## Still unverified

- A physical OpenWrt or Debian router installation.
- Real Wi-Fi clients and MAC-address rotation.
- The Mac service and app on a physical Mac, on Wi-Fi, or running for
  days; so far they have run only in a VM.
- The Mac service after a reboot (`vm-proof.sh` has never run).
- Safe Mode behavior for the Mac service.
- The effect of a macOS update rewriting firewall configuration.
- Any iPhone implementation; none exists.
- The macOS menu bar app is not part of the v0.1.0 release; it has run
  only from builds in the VM.

These gaps are tracked in the [roadmap](05-roadmap.md). They should remain
visible in release notes and installation guides until the corresponding proof
has been run and recorded here.
