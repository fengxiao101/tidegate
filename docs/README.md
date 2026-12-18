# Tidegate documentation

The project README explains what Tidegate is and why it is designed this way.
This page points to the detailed document for a particular task or question.

## Start here

| You want to… | Read |
|---|---|
| Understand the project | [Project README](../README.md) |
| Understand what Tidegate is for now: the on-demand gate | [The on-demand gate](08-on-demand-gate.md) |
| Understand the engine: schedules, locks, the router box, the threat model | [The engine](11-the-engine.md) |
| Learn the technologies it is built from (pf, DNS, launchd, code signing…) | [Concepts](10-concepts.md) |
| See every known gap that is not fixed yet | [Open gaps](09-open-gaps.md) |
| See what has actually been tested | [Verification](verification.md) |
| Try or install the Mac engine safely | [Installing safely](03-installing-safely.md) |
| Set up the router implementation | [Setting up the box](06-setting-up-the-box.md) |
| Write or review a policy | [Policy reference](policy.md) |
| Contribute code | [Contributing](../CONTRIBUTING.md) |
| Report a possible bypass | [Security policy](../SECURITY.md) |

## Understand the system

### [The on-demand gate](08-on-demand-gate.md)

What Tidegate is for: an internet connection that is closed until something
you are doing needs it. Why the project changed purpose, which self-control
features stay in the engine, what the gate protects against and what it does
not, how it is built on pf and a root daemon rather than Apple's Network
Extension, and the build phases.

### [Concepts](10-concepts.md)

Every technology Tidegate is built from, in plain words: networking basics,
pf, launchd and daemons, XPC, code signing, the Swift and Python tooling and
the box's Linux pieces. Each section has read-only commands to see it on your
own Mac, and the page ends with a suggested learning order.

### [Architecture, threat model, and design history](02-architecture-and-plan.md)

The complete system design: where enforcement lives, the 50-row bypass
analysis, the router and Mac layers, implementation phases, and failures that
changed the architecture. This is the deepest technical overview.

### [Research findings](01-research-findings.md)

The platform research behind the design, including the limits of iOS,
macOS firewall behavior, OpenWrt constraints, DNS filtering, existing focus
products, and links to primary sources.

### [Verification](verification.md)

What each test path proves, the exact commands most recently run, summarized
observations, and what remains unverified. Use this when evaluating a claim in
the README or roadmap.

### [Roadmap and decision log](05-roadmap.md)

Current priorities, hardware-dependent work, known gaps, and dated design
decisions. Future product work belongs here rather than being presented as a
current feature.

## Configure and operate Tidegate

### [Policy reference](policy.md)

Every field in the shared JSON policy: clients, schedules, modes, permitted
destinations, time zones, and unlock settings. It also explains how a policy
may be changed while a block is active.

### [Installing the Mac engine safely](03-installing-safely.md)

A staged path from an unprivileged build to a disposable VM trial and eventual
installation. Includes the recovery card and the checks required before
relying on the Mac layer.

### [Setting up the router box](06-setting-up-the-box.md)

Network topology, supported OpenWrt/Debian environments, installation, proof,
and recovery for the off-device enforcement layer.

### Component references

- [`macos/README.md`](../macos/README.md): commands, installer behavior,
  `pf` integration, recovery, and Mac-specific proof boundaries.
- [`box/README.md`](../box/README.md): router CLI, service operation, status
  page, installation, recovery, and container verification.
- [`shared/conformance/README.md`](../shared/conformance/README.md): the
  hand-written cross-language behavior contract, parity sweep, fuzzer, and
  mutation checker.

## Planned work

### [Family Controls entitlement request](04-family-controls-entitlement.md)

Research and application material for a possible iPhone layer. No iPhone app
is currently implemented.

## Project records

- [Changelog](../CHANGELOG.md): released behavior and compatibility notes.
- [Contributing](../CONTRIBUTING.md): checks and safety rules for changes.
- [Security](../SECURITY.md): private reporting for possible bypasses.
- [License](../LICENSE): all rights reserved; use needs written permission.

## Documentation rule

Use the narrowest accurate claim. “The generated rules parse” is not the same
as “a real device lost internet access”; “proven in containers” is not the
same as “proven on router hardware.” When a test closes a gap, update
[Verification](verification.md) first and then update summaries that link to
it.
