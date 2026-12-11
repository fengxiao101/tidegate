#!/bin/sh
# Install Layer 0 on the box: the Python package, the policy, and the service
# that runs it at boot. OpenWrt (procd) or Debian / Raspberry Pi OS (systemd).
#
#   sh ops/install.sh --policy my-policy.json            # dry run: the plan
#   sh ops/install.sh --policy my-policy.json --commit   # do it
#
# DRY RUN BY DEFAULT. POSIX sh on purpose: OpenWrt ships busybox ash, not bash.
#
# Replaces "copy the package to /opt/tidegate", which was ambiguous: the
# service runs `python3 -m tidegate` with /opt/tidegate on its path, so the
# PACKAGE must end up at /opt/tidegate/tidegate/. Copying it to
# /opt/tidegate itself gives a service that cannot start.
#
# RECOVERY if the box strands you: this script prints the steps before it
# changes anything (search for RECOVERY below), and box/README.md, "If the box
# strands you offline", explains them. Stop the service FIRST: it restores a
# deleted table within a tick.
set -eu

# Python 3.11+: never import from the current directory. Without this, a root
# run from someone else's directory imports any tidegate/ or argparse.py
# planted there — the keyholder's sudo, running the owner's code.
export PYTHONSAFEPATH=1

HERE=$(cd "$(dirname "$0")" && pwd)
SOURCE=$(cd "$HERE/.." && pwd)          # holds the tidegate/ package
PREFIX=/opt/tidegate
ETC=/etc/tidegate
POLICY=$ETC/policy.json

COMMIT=0
FORCE=0
NEW_POLICY=""

die() { echo "error: $*" >&2; exit 2; }
say() { echo "$*"; }
step() { echo "  $*"; }
run() {
    if [ "$COMMIT" -eq 1 ]; then "$@"; else echo "  would run: $*"; fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --policy) NEW_POLICY="${2:-}"; shift 2 ;;
        --commit) COMMIT=1; shift ;;
        --force)  FORCE=1; shift ;;
        -h|--help) echo "usage: $0 [--policy FILE] [--commit] [--force]"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

[ "$COMMIT" -eq 0 ] || [ "$(id -u)" -eq 0 ] || die "--commit needs root"

# --- which platform -----------------------------------------------------------

# Where the `tidegate` command goes: on PATH for that platform. OpenWrt's
# PATH has no /usr/local/bin; on Debian /usr/bin belongs to the package
# manager.
if [ -f /etc/openwrt_release ]; then
    PLATFORM=openwrt
    COMMAND=/usr/bin/tidegate
elif [ -d /run/systemd/system ]; then
    PLATFORM=systemd
    COMMAND=/usr/local/bin/tidegate
else
    die "neither OpenWrt nor a running systemd. The service files are
       ops/tidegate.init (procd) and ops/tidegate.service (systemd);
       install by hand, and run doctor afterwards."
fi
STATE_DIR=/var/lib/tidegate

say "Installing Tidegate Layer 0 on $PLATFORM"
[ "$COMMIT" -eq 1 ] || say "DRY RUN - nothing will change. Add --commit to apply."
say ""

# --- what it needs, checked before anything ----------------------------------

say "checks"
command -v python3 >/dev/null || die "python3 is not installed"
python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' \
    || die "Python 3.11 or newer is needed; this is $(python3 -V 2>&1)"
# The modules OpenWrt splits into separate packages. Measured: python3-light
# alone cannot run tidegate.
MODULES='import logging, email, urllib.parse, zoneinfo, http.server'
if ! python3 -c "$MODULES" 2>/dev/null; then
    if [ "$PLATFORM" = openwrt ]; then
        die "Python modules are missing. On OpenWrt 25.12:
       apk add python3-light python3-logging python3-email python3-urllib zoneinfo-core zoneinfo-<your region>
     On older OpenWrt, and GL.iNet's stock firmware, the same packages with:
       opkg update && opkg install <the packages above>"
    fi
    die "Python's standard library is incomplete: $(python3 -c "$MODULES" 2>&1 | tail -1)"
fi
command -v nft >/dev/null || die "nft is not installed (nftables)"
command -v dnsmasq >/dev/null || step "note: no dnsmasq, so soft mode will have nothing to feed"
step "python3 $(python3 -c 'import platform; print(platform.python_version())'), nft, and the package at $SOURCE/tidegate"

# The ledger's location is the package's default (audit.py), asked rather
# than copied: one definition, so this script and the CLI cannot disagree.
LEDGER=$(PYTHONPATH=$SOURCE python3 -c 'from tidegate import audit; print(audit.DEFAULT_PATH)')

if [ -n "$NEW_POLICY" ]; then
    [ -f "$NEW_POLICY" ] || die "no such policy: $NEW_POLICY"
elif [ ! -f "$POLICY" ]; then
    die "no --policy given and none installed at $POLICY"
fi
POLICY_NOW=${NEW_POLICY:-$POLICY}

# The code being installed answers, not the installed code: it is what runs
# after this, and it may refuse what the old version accepted. (uninstall.sh
# asks the installed code, which is what it is removing.)
new_code() { PYTHONPATH=$SOURCE python3 -m tidegate "$@"; }

# Whichever policy will be in force, checked by the code being installed —
# including the one already installed, when only the code is upgraded. A
# newer version can refuse what an older one accepted (docs/05 D17), and the
# last-good copy is the same text, so the daemon would have nothing to load:
# no enforcement after the next reboot. Refused here, before anything changes.
# GOTCHA: under `set -e` a failing command inside `{ ...; die; }` exits before
# die can say why, so the second run, which shows the error, is `|| true`.
if ! new_code --policy "$POLICY_NOW" validate >/dev/null 2>&1; then
    new_code --policy "$POLICY_NOW" validate || true
    die "the policy does not validate with this version (above). Fix it and pass it with --policy"
fi
step "policy validates with this version: $POLICY_NOW"

# --- what committing does right now ------------------------------------------

say ""
say "Right now, $POLICY_NOW says:"
new_code --policy "$POLICY_NOW" --audit-log /dev/null \
    --lock-store /dev/null status 2>/dev/null | sed 's/^/    /' || true

# Replacing the policy while a block is in force is an unlock with no wait:
# the restarted daemon simply obeys the new file. Same rule as the Mac's
# uninstaller: refused unless --force, and a forced one is recorded.
# A block is in force if the live table drops, or if the installed policy and
# lock say one should be: `nft delete table` empties the first, not the second.
BLOCKING=0
if nft list table inet tidegate 2>/dev/null | grep -q ' drop'; then BLOCKING=1; fi
if [ -f "$POLICY" ]; then
    # 0 yes, 1 no; anything else (it could not tell) counts as a block.
    SAYS=0
    new_code --policy "$POLICY" blocking >/dev/null 2>&1 || SAYS=$?
    [ "$SAYS" -eq 1 ] || BLOCKING=1
elif [ -n "$NEW_POLICY" ] && [ -d "$PREFIX/tidegate" ]; then
    # Installed, but its policy is gone: deleting it must not open the gate
    # (third review). Nothing to compare with, so any new policy is looser.
    BLOCKING=1
fi
# What the scheduler enforces: the installed policy, or its last-good copy
# when the installed one is damaged.
CURRENT=$POLICY
if [ -f "$POLICY" ] && ! new_code --policy "$POLICY" validate >/dev/null 2>&1 \
   && [ -f "$(dirname "$POLICY")/policy.last-good.json" ]; then
    CURRENT="$(dirname "$POLICY")/policy.last-good.json"
fi
# During a block, a new policy goes through only if `compare` shows it at
# least as strict at every minute of the week (strictness.py; the Mac asks
# the same question). A tightening needs no --force; a loosening does.
LOOSER=""
if [ "$BLOCKING" -eq 1 ] && [ -n "$NEW_POLICY" ] && ! cmp -s "$NEW_POLICY" "$CURRENT" 2>/dev/null; then
    if [ -f "$CURRENT" ]; then
        LOOSER=$(new_code --policy "$CURRENT" compare "$NEW_POLICY" 2>&1) \
            && LOOSER=""
    else
        LOOSER="the installed policy is missing, so the new one cannot be shown to be as strict"
    fi
    [ -n "$LOOSER" ] || say "A block is in force; the new policy is at least as strict everywhere, so it goes ahead."
fi
if [ -n "$LOOSER" ]; then
    if [ "$FORCE" -eq 0 ]; then
        echo "" >&2
        echo "REFUSING: a block is in force right now, and the new policy would loosen it:" >&2
        printf '%s\n' "$LOOSER" | sed 's/^/  /' >&2
        echo "That is an unlock without the wait. Wait for the window to end, use" >&2
        echo "\`tidegate unlock\`, or pass --force, which is recorded." >&2
        exit 1
    fi
    say "FORCED: loosening the policy while a block is in force - recording it."
    if [ "$COMMIT" -eq 1 ]; then
        mkdir -p "$(dirname "$LEDGER")"
        PYTHONPATH=$SOURCE python3 -c '
import sys
from datetime import datetime, timezone
from tidegate import audit
audit.AuditLog(sys.argv[1]).record(
    audit.ENFORCEMENT_CLEARED, datetime.now(timezone.utc),
    forced=True, by="install", reason="policy replaced during a block")
' "$LEDGER"
    fi
fi
say ""

# Printed before anything changes, because the box has no --trial: the way
# back has to be known first. It needs a shell on the box — check you can log
# in (ssh root@<box>) BEFORE committing. Order matters: the service re-applies
# within a tick, so stop it before deleting the table (README "If the box
# strands you offline").
say "RECOVERY - write this down now. As root on the box:"
case "$PLATFORM" in
    openwrt) say "  /etc/init.d/tidegate stop && /etc/init.d/tidegate disable" ;;
    *)       say "  systemctl disable --now tidegate" ;;
esac
say "  nft delete table inet tidegate"
say "  rm -f /etc/dnsmasq.d/tidegate-blocklist.conf /tmp/dnsmasq*.d/tidegate-blocklist.conf"
case "$PLATFORM" in
    openwrt) say "  /etc/init.d/dnsmasq restart" ;;
    *)       say "  systemctl restart dnsmasq" ;;
esac
say "Or, for good: sh $SOURCE/ops/uninstall.sh --commit --force (recorded)."
say ""

# --- 1. the package -------------------------------------------------------------

say "1. package -> $PREFIX/tidegate/"
step "root-owned: the daemon runs this code as root, so whoever can edit it"
step "can switch enforcement off without a trace"
run mkdir -p "$PREFIX/tidegate"
run rm -f "$PREFIX/tidegate/"*.py
for file in "$SOURCE"/tidegate/*.py; do
    run cp "$file" "$PREFIX/tidegate/"
done
run chown -R 0:0 "$PREFIX"
run chmod -R go-w "$PREFIX"

# A command on PATH. Without it every documented command failed after
# installing — the package is not on Python's path — including the one for
# recovering from a damaged policy.
step "and a \`tidegate\` command at $COMMAND"
if [ "$COMMIT" -eq 1 ]; then
    printf '#!/bin/sh\n# Installed by box/ops/install.sh. Runs the installed package.\nPYTHONPATH=%s exec python3 -P -m tidegate "$@"\n' \
        "$PREFIX" > "$COMMAND"
    chown 0:0 "$COMMAND"; chmod 755 "$COMMAND"
else
    echo "  would write $COMMAND"
fi

# --- 2. policy and state --------------------------------------------------------

say "2. policy -> $POLICY, ledger -> $LEDGER"
run mkdir -p "$ETC" "$STATE_DIR" "$(dirname "$LEDGER")"
# The ledger used to default to /var/lib/tidegate (RAM on OpenWrt, so it is
# gone there anyway). Where it survived — Debian, a Pi — carry it forward: a
# fresh ledger beside an old one would refill the emergency allowance the
# moment the lock state was lost. Appended, never replaced.
OLD_LEDGER=/var/lib/tidegate/audit.jsonl
if [ -s "$OLD_LEDGER" ] && [ "$OLD_LEDGER" != "$LEDGER" ]; then
    step "carrying the old ledger forward: $OLD_LEDGER -> $LEDGER"
    if [ "$COMMIT" -eq 1 ]; then
        cat "$OLD_LEDGER" >> "$LEDGER" && mv "$OLD_LEDGER" "$OLD_LEDGER.migrated"
    else
        echo "  would append $OLD_LEDGER to $LEDGER and rename the old one"
    fi
fi
run chmod 755 "$ETC"
run chmod 700 "$STATE_DIR"
if [ -n "$NEW_POLICY" ]; then
    run cp "$NEW_POLICY" "$POLICY"
    run chown 0:0 "$POLICY"
    run chmod 644 "$POLICY"
fi

# --- 3. the service ---------------------------------------------------------------

say "3. service"
if [ "$PLATFORM" = openwrt ]; then
    run cp "$HERE/tidegate.init" /etc/init.d/tidegate
    run chmod 755 /etc/init.d/tidegate
    # So doctor can tell whether NTP has set the clock since boot: the
    # schedule follows it, and a router has no battery to keep it.
    run cp "$HERE/tidegate-ntp.hotplug" /etc/hotplug.d/ntp/30-tidegate
    # An OpenWrt upgrade (sysupgrade) keeps only what /etc/sysupgrade.conf
    # and /lib/upgrade/keep.d/* list. Without this, upgrading erased the
    # ledger, and reinstalling refilled the lifetime emergency allowance
    # (docs/06 §6). The package and the service still need reinstalling
    # after an upgrade; the state that must not reset is kept.
    step "and keeps /etc/tidegate across OpenWrt upgrades (/lib/upgrade/keep.d/tidegate)"
    if [ "$COMMIT" -eq 1 ]; then
        mkdir -p /lib/upgrade/keep.d
        printf '/etc/tidegate/\n' > /lib/upgrade/keep.d/tidegate
    fi
    run /etc/init.d/tidegate enable
    # stop-then-start rather than restart: restart on a first install asks
    # procd to delete a service it has never heard of, and prints an error.
    if [ "$COMMIT" -eq 1 ]; then /etc/init.d/tidegate stop 2>/dev/null || true; fi
    run /etc/init.d/tidegate start
else
    run cp "$HERE/tidegate.service" /etc/systemd/system/tidegate.service
    run systemctl daemon-reload
    run systemctl enable tidegate
    run systemctl restart tidegate
fi

# --- 4. is it actually working ------------------------------------------------------

say "4. verifying"
# "Installed" is not "running". A service that crashes on start installs
# without complaint and enforces nothing — that happened on OpenWrt, where the
# status page needed a codec python3-light lacks and took the daemon with it.
service_running() {
    if [ "$PLATFORM" = openwrt ]; then
        ubus call service list '{"name":"tidegate"}' 2>/dev/null | grep -q '"running": true'
    else
        systemctl is-active --quiet tidegate
    fi
}
if [ "$COMMIT" -eq 1 ]; then
    sleep 6
    if ! service_running; then
        echo "" >&2
        echo "FAILED: the service is installed but NOT RUNNING, so nothing is enforced." >&2
        if [ "$PLATFORM" = openwrt ]; then
            echo "Its last words:  logread | grep tidegate | tail -20" >&2
        else
            echo "Its last words:  journalctl -u tidegate -n 20" >&2
        fi
        exit 1
    fi
    step "the service is running"
    "$COMMAND" --policy "$POLICY" doctor || true
else
    step "would check the service is running, then run doctor"
fi

say ""
say "Then prove packets stop, from a device the policy blocks:"
say "  sh ops/verify-from-client.sh <this box's LAN address>"
say "Until that says 'Blocked correctly', assume nothing is enforced."
