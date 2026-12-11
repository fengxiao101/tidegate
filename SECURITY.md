# Security

Tidegate's adversary is its own owner, ten minutes from now. So for this
project a security problem is mostly **a way around the block**, plus the
usual kind: something that harms the machine it runs on.

## What to report

- Getting traffic out during a block in a way that is not already accepted.
  Accepted bypasses are tagged `BYPASS:` in the code and listed in the threat
  model, [docs/02 §2](docs/02-architecture-and-plan.md#2-threat-model).
  Reports that close one cheaply are still welcome.
- Shortening an unlock's delay, getting extra emergency unlocks, or removing
  something from the ledger (the record of unlocks and tampering).
- Any way the block stops **silently**. The project's rule is to fail closed
  and say so; a quiet failure is a bug even when it needs root to trigger.
- Another device, or a web page, changing the lock through the box's status
  page (port 8777 on the box's network, unauthenticated by design; see the
  header of `box/tidegate/ui.py`).
- An installer or uninstaller that changes the system without a dry run, or
  that can leave a machine offline with no written way back.

## How to report

Use GitHub's private vulnerability reporting on this repository (the
**Security** tab, then **Report a vulnerability**) for anything that would
help someone defeat their own block, or that could break a machine. Use an
ordinary issue for everything else.

Please include the layer (box or Mac), the platform and version, and the
smallest steps that show it. This is a small project with no bounty and no
promised response time.
