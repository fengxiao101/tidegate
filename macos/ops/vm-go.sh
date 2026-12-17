#!/bin/sh
#
# vm-go.sh — the whole VM test as one line in the guest's Terminal, with one
# password (sudo's). Staged in the shared folder as `go`:
#
#   sh ~/Desktop/V*/t*/go
#
# Copies the shared folder to /var/tmp/tg, runs vm-upgrade-and-prove.sh there
# with sudo, then copies its logs back into the shared folder under runs/ so
# the host can read them.
# GOTCHA: root cannot read VirtualBuddy's shared folder (2026-12-15), so the
# copy has to happen as you, before sudo. Writing back works for the same
# reason: this part runs as you, not root.

SHARE="$(cd "$(dirname "$0")" && pwd)"
WORK=/var/tmp/tg
OUT="$SHARE/runs/$(date -u +%Y%m%dT%H%M%SZ)"

rm -rf "$WORK" && cp -R "$SHARE" "$WORK" || { echo "could not copy the shared folder" >&2; exit 1; }
rm -rf "$WORK/runs"
# Marks the start, so the host can tell a run is under way and keep the VM
# in use: 5 idle minutes and the gate counts you away (Presence.swift).
mkdir -p "$OUT" && date -u > "$OUT/started"
sudo "$WORK/vm-upgrade-and-prove.sh"
result=$?

mkdir -p "$OUT"
cp "$WORK"/*.log "$WORK"/*.txt "$WORK"/*.json "$OUT"/ 2>/dev/null
echo "logs copied to $OUT (exit $result)"
exit $result
