#!/bin/sh
# Remove Layer 0 from the box. Dry run by default; POSIX sh for busybox.
#
#   sh ops/uninstall.sh            # the plan
#   sh ops/uninstall.sh --commit   # do it
#
# GATED, like `tidegate clear` and the Mac's uninstaller: removing this
# while a block is in force IS an unlock. Refused without --force, and a
# forced removal is written to the ledger.
#
# ORDER MATTERS. The service first: while it runs it puts a deleted table
# back within one tick and records that as tampering. Then the table. Then
# soft mode's blocklist and a dnsmasq restart — or the sinkhole outlives the
# uninstall, on Debian until someone notices, on OpenWrt until a reboot.
set -eu

# Python 3.11+: never import from the current directory. Without this, a root
# run from someone else's directory imports any tidegate/ or argparse.py
# planted there — the keyholder's sudo, running the owner's code.
export PYTHONSAFEPATH=1

PREFIX=/opt/tidegate
COMMIT=0
FORCE=0

die() { echo "error: $*" >&2; exit 2; }
say() { echo "$*"; }
run() {
    if [ "$COMMIT" -eq 1 ]; then "$@"; else echo "  would run: $*"; fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --commit) COMMIT=1; shift ;;
        --force)  FORCE=1; shift ;;
        -h|--help) echo "usage: $0 [--commit] [--force]"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done
[ "$COMMIT" -eq 0 ] || [ "$(id -u)" -eq 0 ] || die "--commit needs root"
[ "$COMMIT" -eq 1 ] || say "DRY RUN - add --commit to apply."

if [ -f /etc/openwrt_release ]; then PLATFORM=openwrt
elif [ -d /run/systemd/system ]; then PLATFORM=systemd
else PLATFORM=none; fi

# --- the gate ------------------------------------------------------------------
#
# Twin of install.sh's gate, asking the installed code rather than the new.
# A block is in force if the live table drops, or if the policy and lock say
# one should be: `nft delete table` first used to empty the only thing this
# looked at, and the uninstall then went ahead unrecorded.
BLOCKING=0
if [ "$(id -u)" -ne 0 ]; then
    say "note: without root this dry run cannot see whether a block is in force."
    say "      A real run refuses to lift a live block without --force."
else
    if nft list table inet tidegate 2>/dev/null | grep -q ' drop'; then BLOCKING=1; fi
    if [ -d "$PREFIX/tidegate" ]; then
        # 0 yes, 1 no; anything else (it could not tell) counts as a block.
        SAYS=0
        PYTHONPATH=$PREFIX python3 -m tidegate blocking >/dev/null 2>&1 || SAYS=$?
        [ "$SAYS" -eq 1 ] || BLOCKING=1
    fi
fi
if [ "$BLOCKING" -eq 1 ]; then
    if [ "$FORCE" -eq 0 ]; then
        echo "" >&2
        echo "REFUSING: a block is in force right now, so removing Layer 0 would" >&2
        echo "lift it. That is an unlock, and this is not the door. Wait for the" >&2
        echo "window to end, use \`tidegate unlock\`, or pass --force (recorded)." >&2
        exit 1
    fi
    say "FORCED while a block is in force - recording it in the ledger."
    if [ "$COMMIT" -eq 1 ] && [ -d "$PREFIX/tidegate" ]; then
        # The package's own writer, so the ledger has exactly one.
        PYTHONPATH=$PREFIX python3 -c '
from datetime import datetime, timezone
from tidegate import audit
audit.AuditLog().record(audit.ENFORCEMENT_CLEARED, datetime.now(timezone.utc),
                        forced=True, by="uninstall")
' || echo "  warning: could not write the ledger" >&2
    fi
fi

# --- 1. the service, first -----------------------------------------------------------

say "1. stopping and disabling the service (before the table, or it comes back)"
case "$PLATFORM" in
    openwrt)
        if [ -x /etc/init.d/tidegate ]; then
            run /etc/init.d/tidegate stop
            run /etc/init.d/tidegate disable
            run rm -f /etc/init.d/tidegate /etc/hotplug.d/ntp/30-tidegate
        fi ;;
    systemd)
        if [ -f /etc/systemd/system/tidegate.service ]; then
            run systemctl disable --now tidegate
            run rm -f /etc/systemd/system/tidegate.service
            run systemctl daemon-reload
        fi ;;
    none) say "  no service manager found; stop any \`tidegate run\` yourself" ;;
esac

# --- 2. the rules ------------------------------------------------------------------------

say "2. removing the nftables table"
if nft list table inet tidegate >/dev/null 2>&1; then
    run nft delete table inet tidegate
else
    say "  not loaded"
fi

# --- 3. soft mode's blocklist ---------------------------------------------------------

say "3. removing the DNS blocklist, wherever it was written"
# Its name is fixed; where it lands is not: /etc/dnsmasq.d on Debian, the
# dnsmasq instance's conf-dir in /tmp on OpenWrt (docs/01 §8).
FOUND=0
for list in /etc/dnsmasq.d/tidegate-blocklist.conf /tmp/dnsmasq*.d/tidegate-blocklist.conf; do
    [ -f "$list" ] || continue
    FOUND=1
    run rm -f "$list"
done
if [ "$FOUND" -eq 1 ]; then
    if [ -x /etc/init.d/dnsmasq ]; then run /etc/init.d/dnsmasq restart
    elif [ "$PLATFORM" = systemd ]; then run systemctl restart dnsmasq
    fi
else
    say "  none found"
fi

# --- 4. the program ------------------------------------------------------------------------

say "4. removing $PREFIX and the tidegate command"
run rm -rf "$PREFIX"
run rm -f /usr/bin/tidegate /usr/local/bin/tidegate

say ""
say "Left in place on purpose:"
say "  /etc/tidegate/       your policy, and the ledger (audit.jsonl)"
say "  /var/lib/tidegate/   the lock state"
[ "$PLATFORM" = openwrt ] && say "  /lib/upgrade/keep.d/tidegate   keeps the above across OpenWrt upgrades"
say "The ledger is kept so that reinstalling does not refill the emergency"
say "allowance. To remove them anyway:"
say "  rm -rf /etc/tidegate /var/lib/tidegate /lib/upgrade/keep.d/tidegate"
