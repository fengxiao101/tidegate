#!/bin/bash
#
# First-launch setup for the menu bar app: install, prove, keep or roll back.
# The app runs this once, as root, behind the macOS administrator prompt; it
# is the "one password" in docs/07 §5.
#
#   1. install.sh with a --trial self-destruct armed, so even a crash halfway
#      through this script cannot leave the Mac stranded for long;
#   2. selftest: load a block, check a public address really stops answering,
#      lift it again. A file copy is not evidence; this is;
#   3. proven -> disarm the trial and keep the install.
#      not proven -> uninstall.sh, so the app is back to "Set Up Tidegate".
#
# Safe on a fresh Mac because the bundled policy has no schedule: once
# installed, nothing is blocked until someone clicks Pause.
#
# Prints one plain-English line for the app; the full transcript goes to
# SETUP_LOG below. --dry-run prints the installer's plan and changes nothing.
#
# RECOVERY if it is interrupted: the trial removes enforcement within
# TRIAL_MINUTES by itself; to remove the rest,
#   sudo /usr/local/libexec/tidegate-uninstall --commit

set -euo pipefail
# Root: trust nothing from the caller's environment (docs/01 §22).
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
unset BASH_ENV ENV CDPATH

TRIAL_MINUTES=15   # Covers this script's worst case (~2 min) many times over;
                   # short enough that a stranded Mac recovers over a coffee.
TICK_WAIT_SECONDS=45  # The daemon ticks on start and every 30 s after.
SETUP_LOG=/var/log/tidegate-setup.log

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESOURCES="$(cd "$HERE/.." && pwd)"
DRY_RUN=0
# The app this script was packaged in: Resources/ops/ -> the .app. When the
# menu app runs it, this is a root-only copy already checked against the
# running app (AdminCommand.swift), not the bundle in /Applications.
APP="$(cd "$RESOURCES/../.." && pwd)"
# The running app's own code requirement: what gets pinned (docs/09, M2).
REQUIREMENT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --requirement) REQUIREMENT="${2:?--requirement needs a value}"; shift 2 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

INSTALL_ARGS=(
    --client this-mac
    --policy "$RESOURCES/default-policy.json"
    --binary "$RESOURCES/tidegatectl"
    --trial "$TRIAL_MINUTES"
)
if [[ $DRY_RUN -eq 1 ]]; then
    "$HERE/install.sh" "${INSTALL_ARGS[@]}"
    echo ""
    "$RESOURCES/tidegatectl" pin-app "$APP" || true   # says why, if it would refuse
    echo "DRY RUN. With root, setup would then wait for the service's first"
    echo "report, run \`selftest --commit\` (up to twice), and either disarm the"
    echo "$TRIAL_MINUTES-minute self-destruct or run the uninstaller."
    exit 0
fi
[[ $EUID -eq 0 ]] || { echo "setup must run as root" >&2; exit 2; }
[[ -n "$REQUIREMENT" ]] \
    || { echo "setup needs --requirement: run it from the Tidegate app" >&2; exit 2; }

: > "$SETUP_LOG"
chmod 644 "$SETUP_LOG"
log() { printf '%s  %s\n' "$(date -u +%FT%TZ)" "$*" >> "$SETUP_LOG"; }
# The app shows stderr when this exits non-zero, so a failure is one line
# there and the detail stays in the log.
fail() { log "FAILED: $*"; echo "$* Details: $SETUP_LOG" >&2; exit 1; }

# One value from `tidegatectl paths`, the single source of every path.
path_of() {
    "$RESOURCES/tidegatectl" paths | sed -n "s/^$1=//p"
}
BINARY="$(path_of BINARY)"
PLIST="$(path_of PLIST)"
LABEL="$(path_of LABEL)"
SERVICE_STATUS="$(path_of SERVICE_STATUS)"
TRIAL_DEADLINE="$(path_of TRIAL_DEADLINE)"
TRIAL_LABEL="$(path_of TRIAL_LABEL)"
TRIAL_PLIST="$(path_of TRIAL_PLIST)"
TRIAL_SCRIPT="$(path_of TRIAL_SCRIPT)"
UNINSTALLER="$(path_of UNINSTALLER)"
# These are handed to `rm` as root, so refuse anything but an absolute path.
for key in BINARY PLIST SERVICE_STATUS TRIAL_DEADLINE TRIAL_PLIST TRIAL_SCRIPT UNINSTALLER; do
    [[ "${!key}" == /* && "${!key}" != *..* ]] || fail "Bad $key path from tidegatectl: '${!key}'."
done
for key in LABEL TRIAL_LABEL; do
    [[ "${!key}" =~ ^[A-Za-z0-9._-]+$ ]] || fail "Bad $key from tidegatectl: '${!key}'."
done

# Set Up is for a Mac without Tidegate. Over an existing install it would
# swap that install's policy for the empty default, without the ledger.
[[ ! -e "$PLIST" ]] \
    || fail "Tidegate is already installed here. Uninstall it first, then set up again."

# GOTCHA: the daemon re-applies the schedule's rules every tick, and a tick
# during selftest lifts its block and reads as NOT ENFORCED (SelfTest.swift).
# The status file is rewritten each tick, so start right after one.
wait_for_tick() {
    local before="$1" waited=0 now
    while (( waited < TICK_WAIT_SECONDS )); do
        now="$(stat -f %m "$SERVICE_STATUS" 2>/dev/null || echo none)"
        [[ "$now" != "none" && "$now" != "$before" ]] && return 0
        sleep 1
        waited=$(( waited + 1 ))
    done
    return 1
}

# Says only what is true: the uninstaller refuses while a block is loaded,
# and then the trial self-destruct (if it was armed) is what remains.
rollback() {
    log "rolling back: $1"
    if "$UNINSTALLER" --commit --binary "$BINARY" >> "$SETUP_LOG" 2>&1; then
        fail "$1 Tidegate has been removed again."
    elif [[ -f "$TRIAL_DEADLINE" ]]; then
        fail "$1 It could not be removed right away; its self-destruct removes it within $TRIAL_MINUTES minutes."
    fi
    fail "$1 It could not be removed: run sudo $UNINSTALLER --commit --force"
}

# Any status file belongs to an earlier install; it must not be mistaken for
# a tick of the one we are about to start.
rm -f "$SERVICE_STATUS"

log "1. installing, with a $TRIAL_MINUTES-minute self-destruct armed"
if ! "$HERE/install.sh" "${INSTALL_ARGS[@]}" --commit >> "$SETUP_LOG" 2>&1; then
    # The installer copies the uninstaller first, so a half-install can be
    # undone; with no uninstaller, nothing was changed.
    if [[ -x "$UNINSTALLER" ]]; then
        rollback "The installer stopped before finishing."
    fi
    fail "The installer stopped before changing anything."
fi



log "2. allowing only this app to control the service: $REQUIREMENT"
"$BINARY" pin-app "$APP" "$REQUIREMENT" --commit >> "$SETUP_LOG" 2>&1 \
    || rollback "This copy of Tidegate failed its signature check, so it was not trusted."

log "3. waiting for the service's first report"
wait_for_tick none || rollback "The background service never started."

# Two attempts: a single false NOT ENFORCED from a racing tick should not undo
# a good install, but two in a row is a real failure.
verdict=1
for attempt in 1 2; do
    log "4. selftest, attempt $attempt"
    set +e
    "$BINARY" selftest --client this-mac --commit >> "$SETUP_LOG" 2>&1
    verdict=$?
    set -e
    [[ $verdict -eq 1 && $attempt -eq 1 ]] || break
    wait_for_tick "$(stat -f %m "$SERVICE_STATUS" 2>/dev/null)" || true
done

case $verdict in
    0) ;;
    3) rollback "Setup could not test the block because this Mac is offline. Connect to the internet and try again." ;;
    *) rollback "The test block did not stop internet traffic, so Tidegate would not have worked." ;;
esac

# The deadline is wall-clock: a Mac asleep mid-setup can wake to a fired
# trial, which removed the daemon while selftest still passed on its own.
[[ -f "$TRIAL_DEADLINE" ]] \
    || fail "The self-destruct fired during setup (was the Mac asleep?), so Tidegate was removed. Set up again."

log "5. proven; disarming the trial self-destruct"
rm -f "$TRIAL_DEADLINE"
launchctl bootout "system/$TRIAL_LABEL" 2>/dev/null || true
rm -f "$TRIAL_PLIST" "$TRIAL_SCRIPT"

log "6. checking the service is still running and reporting"
launchctl print "system/$LABEL" >/dev/null 2>&1 \
    || rollback "The background service is not loaded after setup."
before="$(stat -f %m "$SERVICE_STATUS" 2>/dev/null)"
notifyutil -p app.tidegate.quick-pause.changed   # wake it now, not in 30 s
wait_for_tick "$before" \
    || rollback "The background service stopped reporting after setup."

log "done"
echo "Tidegate is installed, and a test pause was proven to block the internet."
