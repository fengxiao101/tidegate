#!/bin/sh
#
# Trial self-destruct. install.sh fills in the placeholders and installs
# this at __TRIAL_SCRIPT__; the LaunchDaemon __TRIAL_LABEL__ runs it once a minute.
#
# It exists so a FIRST install on a machine you care about cannot strand you:
# at the deadline, enforcement comes off by itself. It is not part of a real
# install, and `doctor` fails for as long as it is armed.
#
# Deliberately depends on nothing but /bin and /sbin — not even tidegatectl.
# A recovery path that needs the thing it is recovering from is not one.

DEADLINE_FILE=__TRIAL_DEADLINE__
LOG=__LOG__

[ -f "$DEADLINE_FILE" ] || exit 0
deadline=$(cat "$DEADLINE_FILE" 2>/dev/null)
case "$deadline" in
    ''|*[!0-9]*)
        echo "$(date -u +%FT%TZ)  TRIAL: $DEADLINE_FILE is not a timestamp" >> "$LOG"
        exit 1 ;;
esac
[ "$(date +%s)" -ge "$deadline" ] || exit 0

echo "$(date -u +%FT%TZ)  TRIAL EXPIRED — removing Layer 1 enforcement" >> "$LOG"

# Order matters, and it is the whole correctness of this script.
#
# 1. the daemon, or it reloads the rules we are about to flush on its tick.
# 2. the watchdog: it enforces whenever the daemon is not running, which is
#    exactly the state we are creating. It stands down while this deadline
#    file exists, but we delete that below.
# 3. BOTH plists. `bootout` only unloads a job until the next boot; launchd
#    loads every plist in /Library/LaunchDaemons at startup. A plist left
#    behind brings its job back after a reboot — with this script gone, so
#    nothing would ever take it down again. An earlier version removed the
#    watchdog's plist and forgot the daemon's, which is exactly that trap.
# 4. only then the rules.
/bin/launchctl bootout system/__LABEL__ 2>/dev/null
/bin/launchctl bootout system/__WATCHDOG_LABEL__ 2>/dev/null
/bin/rm -f __PLIST__ __WATCHDOG_PLIST__
/sbin/pfctl -a tidegate -F rules 2>/dev/null

# The anchor file is emptied rather than deleted: pf.conf still has a
# `load anchor ... from` line, and a MISSING file there breaks pf entirely,
# Apple's own anchors included.
: > __ANCHOR_FILE__

# The status file too: left behind, the menu would read a dead service's
# last report as "not responding" instead of "not set up".
/bin/rm -f "$DEADLINE_FILE" __TRIAL_PLIST__ __SERVICE_STATUS__
echo "$(date -u +%FT%TZ)  TRIAL: enforcement removed, self-destruct disarmed" >> "$LOG"

# Last, because it kills this script.
/bin/launchctl bootout system/__TRIAL_LABEL__ 2>/dev/null
