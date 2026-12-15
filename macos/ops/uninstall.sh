#!/bin/bash
#
# Remove Layer 1. Dry run by default.
#
# GATED, for the same reason `tidegate clear` is on the Linux box: running
# this while a block is in force IS an unlock, and an ungated one makes the
# whole commitment layer decoration. It refuses unless you pass --force, and
# a forced removal is written to the log.
#
# REVERSE ORDER of install.sh, and for the same reason: pf.conf must stop
# referencing the anchor file BEFORE the file is deleted. Deleting it while
# pf.conf still has the `load anchor` line leaves a machine that cannot load
# pf at all on its next boot - Apple's anchors included.

set -euo pipefail
# Root: trust nothing from the caller's environment (docs/01 §22).
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
unset BASH_ENV ENV CDPATH

COMMIT=0
FORCE=0
BINARY_SOURCE=""

die() { echo "error: $*" >&2; exit 2; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --commit) COMMIT=1; shift ;;
        --force)  FORCE=1; shift ;;
        --binary) BINARY_SOURCE="${2:-}"; shift 2 ;;
        -h|--help)
            echo "usage: $0 [--commit] [--force] [--binary FILE]"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

# The installed binary, or one named explicitly. Never a silent fallback to a
# build directory: this runs as root, and .build/ belongs to whoever built it.
[[ -n "$BINARY_SOURCE" ]] || BINARY_SOURCE=/usr/local/libexec/tidegatectl
[[ -x "$BINARY_SOURCE" ]] || die "no tidegatectl at $BINARY_SOURCE; pass --binary FILE"

# Only the keys this script uses are set. `printf -v` with a name from
# outside would let a line like "PATH=/tmp" or "IFS=..." reset the shell under
# a root process, and a pattern like ^[A-Z_]+$ admits both — so it is a list.
# Any other key is skipped, not fatal: this is the recovery path, and a binary
# from a newer build must not stop it. InstallerGateTests ties these lists to
# InstallPaths.shellTable.
while IFS='=' read -r key value; do
    case "$key" in
        LABEL|TRIAL_LABEL|WATCHDOG_LABEL)
            [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] || die "bad label from \`paths\`: $value" ;;
        BINARY|POLICY|ANCHOR_FILE|PF_CONF|PLIST|LOG|TRIAL_DEADLINE|TRIAL_SCRIPT|TRIAL_PLIST|WATCHDOG_PLIST|LOCK_STATE|SERVICE_STATUS|QUICK_PAUSE|APP_REQUIREMENT|TRAFFIC_DIRECTORY|GATE_SETTINGS|KNOWN_APPS|UNINSTALLER)
            [[ "$value" == /* && "$value" != *..* ]] || die "bad path from \`paths\`: $value" ;;
        *) continue ;;
    esac
    printf -v "$key" '%s' "$value"
done < <("$BINARY_SOURCE" paths)
for key in BINARY POLICY ANCHOR_FILE PF_CONF PLIST LABEL LOG TRIAL_DEADLINE \
           TRIAL_SCRIPT TRIAL_PLIST TRIAL_LABEL WATCHDOG_PLIST WATCHDOG_LABEL \
           LOCK_STATE SERVICE_STATUS QUICK_PAUSE APP_REQUIREMENT UNINSTALLER; do
    # ${!key}: the value of the variable NAMED by $key (bash indirection).
    [[ -n "${!key:-}" ]] || die "\`$BINARY_SOURCE paths\` did not report $key; pass a matching --binary"
done

if [[ $COMMIT -eq 1 && $EUID -ne 0 ]]; then
    die "--commit needs root"
fi
[[ $COMMIT -eq 1 ]] || echo "DRY RUN - add --commit to apply."

run() {
    if [[ $COMMIT -eq 1 ]]; then "$@"; else printf '  would run: %s\n' "$*"; fi
}

# Into the ledger, not only the log: the log can be deleted by the person it
# is meant to inform; the ledger is append-only and is what `log` reads after
# a reinstall. Written by the binary, the ledger's only writer, so its format
# cannot drift between bash and Swift.
record_forced_removal() {
    if [[ $COMMIT -eq 1 ]]; then
        "$BINARY_SOURCE" record-forced uninstall --commit >/dev/null
        printf '%s  UNINSTALL FORCED while blocking\n' "$(date -u +%FT%TZ)" >> "$LOG"
    else
        echo "  would record a forced removal in the ledger and $LOG"
    fi
}

# --- the gate ---------------------------------------------------------------
#
# `blocking` answers from the live anchor AND the daemon's persisted rules
# file (its last decision from the schedule and lock), so flushing the live
# rules first does not get past this. The binary answers, so this script and
# the installer share one definition (PfRuleset.blockInForce).
LIVE_BLOCK="$("$BINARY_SOURCE" blocking 2>/dev/null)" || true
[[ "$LIVE_BLOCK" == "yes" || "$LIVE_BLOCK" == "no" ]] || LIVE_BLOCK="unknown"
# As root, "unknown" means the block's state could not be read at all: not a
# reason to lift it unrecorded. The same rule as install.sh's gate.
if [[ "$LIVE_BLOCK" == unknown && $COMMIT -eq 1 ]]; then
    echo "cannot read whether a block is loaded, even as root - treating it as loaded." >&2
    LIVE_BLOCK=yes
fi

case "$LIVE_BLOCK" in
    yes)
        if [[ $FORCE -eq 0 ]]; then
            echo "" >&2
            echo "REFUSING: a block is loaded right now, so removing Layer 1" >&2
            echo "would lift it. That is an unlock, and this is not the door." >&2
            echo "" >&2
            echo "  - wait for the window to end, then run this again, or" >&2
            echo "  - pass --force, which is recorded in $LOG" >&2
            exit 1
        fi
        echo "FORCED while a block was in force - recording it."
        record_forced_removal
        ;;
    no)  echo "nothing is blocked right now; proceeding." ;;
    unknown)
        echo "note: cannot tell whether a block is loaded without root."
        echo "      Re-run with sudo to get the real check."
        ;;
esac

# Work out the new pf.conf FIRST, while nothing has been removed: a pf.conf
# this cannot process (not UTF-8, say) used to stop the uninstall at step 4,
# after the jobs were deleted and the rules flushed, with the anchor file
# still referenced. Now it stops here, with the machine as it was.
# Not `mktemp -t`: as root under `do shell script` or sudo, $TMPDIR can be
# the user's own /var/folders/.../T, where they could swap this file before
# it is installed as /etc/pf.conf. /private/tmp is sticky: theirs to read, not
# to replace.
CANDIDATE="$(mktemp /private/tmp/pf.conf.tidegate.XXXXXX)"
trap 'rm -f "$CANDIDATE"' EXIT
"$BINARY_SOURCE" pfconf remove "$PF_CONF" > "$CANDIDATE" \
    || die "cannot work out $PF_CONF without our lines; nothing has been changed"
if ! cmp -s "$PF_CONF" "$CANDIDATE" && ! pfctl -n -f "$CANDIDATE" >/dev/null 2>&1; then
    die "$PF_CONF would not parse without our lines; nothing has been changed"
fi

echo "1. disarming any trial self-destruct"
run rm -f "$TRIAL_DEADLINE"
if launchctl print "system/$TRIAL_LABEL" >/dev/null 2>&1; then
    run launchctl bootout "system/$TRIAL_LABEL"
fi
run rm -f "$TRIAL_PLIST" "$TRIAL_SCRIPT"

# Both jobs before the flush below: the watchdog exists to reload the rules
# whenever the daemon is not running, which is the state the next line creates.
echo "2. stopping the daemon and its watchdog"
for job in "$LABEL:$PLIST" "$WATCHDOG_LABEL:$WATCHDOG_PLIST"; do
    label="${job%%:*}"
    plist="${job#*:}"
    if launchctl print "system/$label" >/dev/null 2>&1; then
        run launchctl bootout "system/$label"
    else
        echo "  $label: not loaded"
    fi
    run rm -f "$plist"
done

echo "3. dropping the live rules"
run pfctl -a tidegate -F rules

echo "4. taking our lines out of $PF_CONF (before deleting the file)"
# Computed and checked before step 1. The binary removes exactly what the
# installer added (PfConf), so "our lines" has one definition.
if cmp -s "$PF_CONF" "$CANDIDATE"; then
    echo "  no tidegate lines found"
else
    [[ $COMMIT -eq 1 ]] || diff "$PF_CONF" "$CANDIDATE" | sed 's/^/    /' || true
    BACKUP="$PF_CONF.tidegate-backup.$(date +%Y%m%d%H%M%S)"
    run cp "$PF_CONF" "$BACKUP"
    # -S: fsync before the rename. A crash just after must not leave a
    # half-written pf.conf behind.
    run install -S -m 644 -o root -g wheel "$CANDIDATE" "$PF_CONF"
    echo "  reloading $PF_CONF. GOTCHA: a reload drops pf rules that Internet"
    echo "  Sharing or a VPN added while running - reconnect them afterwards."
    run pfctl -f "$PF_CONF"
fi

echo "5. now the anchor file is safe to delete"
run rm -f "$ANCHOR_FILE"

echo "6. removing the programs themselves"
run rm -f "$BINARY" "$UNINSTALLER" "$SERVICE_STATUS" "$QUICK_PAUSE" "$APP_REQUIREMENT"
# The recorded traffic is a browsing history, and the gate's settings and
# the apps it learned are about the people here: they leave with the
# program. Optional keys: a binary from before them does not name them.
case "${TRAFFIC_DIRECTORY:-}" in
    /var/db/tidegate/traffic) run rm -rf "$TRAFFIC_DIRECTORY" ;;
    "") ;;
    *) echo "  not removing unexpected traffic path: $TRAFFIC_DIRECTORY" >&2 ;;
esac
run rm -f /etc/newsyslog.d/tidegate.conf   # the log's rotation (install.sh)
for gate_file in "${GATE_SETTINGS:-}" "${KNOWN_APPS:-}"; do
    if [[ -n "$gate_file" ]]; then run rm -f "$gate_file"; fi
done

# No `pfctl -X`: releasing pf's enable reference needs the token `pfctl -E`
# printed, and that token died at the last reboot. pf stays enabled with none
# of our rules in it - which filters nothing - until the next boot, when macOS
# starts it disabled as usual.
echo ""
echo "Done. pf itself stays enabled until the next reboot, with none of our"
echo "rules in it, so it filters nothing."
echo ""
echo "Left in place on purpose:"
echo "  $POLICY                your schedule"
echo "  $(dirname "$LOCK_STATE")/          the unlock history and the emergency count"
echo "  $LOG          what the daemon did (root-only: it names servers"
echo "                                 the gate opened or refused)"
echo "  $PF_CONF.tidegate-backup.*   copies of pf.conf from each change"
echo "The history is kept so that reinstalling does not refill the emergency"
echo "allowance - an uninstall that erased it would be the quietest bypass in"
echo "the system. To remove them anyway:"
echo "  sudo rm -rf $(dirname "$POLICY") $(dirname "$LOCK_STATE") $LOG $PF_CONF.tidegate-backup.*"
