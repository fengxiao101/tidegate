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

. "$(dirname "$0")/lib.sh"               # say, run, the platform, PREFIX

# The installed code answers here, not the checkout's: it is what is being
# removed, and what wrote the ledger.
installed_code() { PYTHONPATH=$PREFIX python3 -m tidegate "$@"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --commit) COMMIT=1; shift ;;
        --force)  FORCE=1; shift ;;
        -h|--help) echo "usage: $0 [--commit] [--force]"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done
require_root_for_commit
[ "$COMMIT" -eq 1 ] || say "DRY RUN - add --commit to apply."
detect_platform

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
    if table_drops; then BLOCKING=1; fi
    if [ -d "$PREFIX/tidegate" ] && says_blocking installed_code; then BLOCKING=1; fi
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
        installed_code record-forced uninstall --commit >/dev/null \
            || echo "  warning: could not write the ledger" >&2
    fi
fi

# --- 1. the service, first -----------------------------------------------------------

say "1. stopping and disabling the service (before the table, or it comes back)"
case "$PLATFORM" in
    openwrt)
        if [ -x /etc/init.d/tidegate ]; then
            run $(service_command stop)
            run $(service_command disable)
            run rm -f /etc/init.d/tidegate /etc/hotplug.d/ntp/30-tidegate
        fi ;;
    systemd)
        if [ -f /etc/systemd/system/tidegate.service ]; then
            run $(service_command stop)
            run $(service_command disable)
            run rm -f /etc/systemd/system/tidegate.service
            run systemctl daemon-reload
        fi ;;
    none) say "  no service manager found; stop any \`tidegate run\` yourself" ;;
esac

# --- 2. the rules ------------------------------------------------------------------------

say "2. removing the nftables table"
# $TABLE unquoted: it is two words, family and name.
if nft list table $TABLE >/dev/null 2>&1; then
    run nft delete table $TABLE
else
    say "  not loaded"
fi

# --- 3. soft mode's blocklist ---------------------------------------------------------

say "3. removing the DNS blocklist, wherever it was written"
FOUND=0
for list in $BLOCKLISTS; do
    [ -f "$list" ] || continue
    FOUND=1
    run rm -f "$list"
done
if [ "$FOUND" -eq 1 ]; then
    if [ "$PLATFORM" = none ]; then say "  restart dnsmasq yourself, or it keeps the old list"
    else run $(restart_dnsmasq_command)
    fi
else
    say "  none found"
fi

# --- 4. the program ------------------------------------------------------------------------

say "4. removing $PREFIX and the tidegate command"
run rm -rf "$PREFIX"
[ -z "$COMMAND" ] || run rm -f "$COMMAND"

say ""
say "Left in place on purpose:"
say "  /etc/tidegate/       your policy, and the ledger (audit.jsonl)"
say "  /var/lib/tidegate/   the lock state"
[ "$PLATFORM" = openwrt ] && say "  /lib/upgrade/keep.d/tidegate   keeps the above across OpenWrt upgrades"
say "The ledger is kept so that reinstalling does not refill the emergency"
say "allowance. To remove them anyway:"
say "  rm -rf /etc/tidegate /var/lib/tidegate /lib/upgrade/keep.d/tidegate"
