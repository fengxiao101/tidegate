# The Tidegate box — Layer 0 of the internet blocker.
#
# Runs on a small Linux box that sits between your devices and the internet.
# Because it's off-device, nothing you do on the phone can argue with it. See
# docs/02-architecture-and-plan.md section 3.
#
# Module map, in dependency order (each imports only modules above it):
#   errors     exception types
#   files      atomic writes, and checking that what we obey is root's alone
#   heartbeat  "the scheduler ran at" — how doctor knows it is alive
#   proc       runs external commands (bar one dev-only sysctl in lock)
#   audit      append-only event ledger
#   policy     the schedule + blocklist file: parse and validate
#   schedule   "is this client blocked right now?" — the core arithmetic
#   strictness is a new policy at least as strict as the old, everywhere?
#   lock       the commitment layer: time-locked unlocks (this is the product)
#   ruleset    policy -> nftables rule text (pure, no side effects)
#   dns        policy -> dnsmasq blocklist, and reloading it
#   nft        loads, checks and reads back nftables rules
#   enforcer   ties it together, owns fail-closed behaviour
#   doctor     is enforcement actually happening? (not: should it be)
#   ui         status page and unlock buttons
#   __main__   CLI

#: One number for both layers: macos/Sources/TidegateCore/Release.swift and the
#: app's Info.plist carry the same, and tests/test_conformance.py checks they
#: agree.
__version__ = "0.2.0"
