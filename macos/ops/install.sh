#!/bin/bash
#
# Install Layer 1: the tidegatectl binary, the policy, the pf anchor, and
# the LaunchDaemon.
#
# DRY RUN BY DEFAULT. Nothing changes until you pass --commit.
#
# For a FIRST install on a machine you care about, use --trial MINUTES: it
# arms a job that removes enforcement again at a deadline, so a mistake costs
# you minutes instead of a trip to Recovery. `doctor` fails for as long as it
# is armed, so you cannot forget it is there.
#
# ORDER MATTERS AND IS NOT NEGOTIABLE. pf.conf's `load anchor ... from FILE`
# is fatal if FILE is missing: the whole config fails to load, so Apple's own
# anchors don't load either and pf is broken for every system component
# (verified - see docs/01-research-findings.md). So: create the anchor file
# first, edit pf.conf second, and parse-check the candidate pf.conf before it
# goes anywhere near /etc.
#
# RECOVERY, if this leaves the machine unable to reach anything. Write these
# down before you start - you cannot look them up while blocked:
#   sudo launchctl bootout system/tidegate.watchdog  # FIRST: it is
#                                           # what puts the block back
#   sudo launchctl bootout system/tidegate.daemon
#   sudo pfctl -a tidegate -F rules       # now the flush sticks
# The ORDER matters: flush the rules while either job is still running and it
# reloads them within its next tick. `bootout` does not delete the jobs, so a
# reboot brings both back; for good:
#   sudo /usr/local/libexec/tidegate-uninstall --commit --force
# The full card, including Recovery mode, is docs/03 section 5. Print it.

set -euo pipefail
# Root: trust nothing from the caller's environment (docs/01 §22).
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
unset BASH_ENV ENV CDPATH

BINARY_SOURCE=""
CLIENT=""
POLICY_SOURCE=""
COMMIT=0
FORCE=0
TRIAL_MINUTES=0

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() { echo "error: $*" >&2; exit 2; }

usage() {
    cat <<USAGE
usage: $0 --client KEY [--policy FILE] [--binary FILE] [--trial MINUTES] [--commit]

  --client KEY      which client in the policy this Mac is (required)
  --policy FILE     policy to install (default: keep the installed one)
  --binary FILE     tidegatectl to install
                    (default: $HERE/../.build/release/tidegatectl)
  --trial MINUTES   arm a self-destruct: enforcement is removed again after
                    this many minutes. For a first install. 1-1440.
  --commit          actually make the changes. Without it, prints the plan.
  --force           replace the policy even while a block is in force, which
                    is an unlock without the wait. Recorded in the ledger.

Build the binary first:  cd $HERE/.. && swift build -c release
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --client) CLIENT="${2:-}"; shift 2 ;;
        --policy) POLICY_SOURCE="${2:-}"; shift 2 ;;
        --binary) BINARY_SOURCE="${2:-}"; shift 2 ;;
        --trial)  TRIAL_MINUTES="${2:-}"; shift 2 ;;
        --commit) COMMIT=1; shift ;;
        --force)  FORCE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; usage; exit 2 ;;
    esac
done

[[ -n "$CLIENT" ]] || { usage; die "--client is required"; }
[[ -n "$BINARY_SOURCE" ]] || BINARY_SOURCE="$HERE/../.build/release/tidegatectl"
[[ "$TRIAL_MINUTES" =~ ^[0-9]+$ ]] || die "--trial takes a whole number of minutes"
if [[ "$TRIAL_MINUTES" -gt 1440 ]]; then
    die "--trial is capped at 1440 minutes (24h); past that, install for real"
fi

say() { printf '%s\n' "$*"; }
step() { printf '  %s\n' "$*"; }

run() {
    if [[ $COMMIT -eq 1 ]]; then
        "$@"
    else
        step "would run: $*"
    fi
}

# --- where things go --------------------------------------------------------
#
# Read from the binary rather than written down again here. Two lists drift,
# and drift means this script hardens one path while the daemon reads another.

[[ -x "$BINARY_SOURCE" ]] || {
    echo "error: no binary at $BINARY_SOURCE" >&2
    echo "       build it: cd $HERE/.. && swift build -c release" >&2
    exit 2
}

while IFS='=' read -r key value; do
    case "$key" in
        LABEL|TRIAL_LABEL|WATCHDOG_LABEL)
            [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] || die "bad label from \`paths\`: $value" ;;
        BINARY|POLICY|ANCHOR_FILE|PF_CONF|PLIST|LOG|STAGING|TRIAL_DEADLINE|TRIAL_SCRIPT|TRIAL_PLIST|WATCHDOG_PLIST|LOCK_STATE|LEDGER|SERVICE_STATUS|QUICK_PAUSE|APP_REQUIREMENT|TRAFFIC_DIRECTORY|GATE_SETTINGS|KNOWN_APPS|UNINSTALLER)
            [[ "$value" == /* && "$value" != *..* ]] || die "bad path from \`paths\`: $value" ;;
        *) die "unexpected key from \`tidegatectl paths\`: $key" ;;
    esac
    printf -v "$key" '%s' "$value"
done < <("$BINARY_SOURCE" paths)

# A key this script needs but the binary never printed means the two are
# different vintages - typically a stale .build/release while the sources moved
# on. Say that, rather than dying forty lines later on an unbound variable.
for key in BINARY POLICY ANCHOR_FILE PF_CONF PLIST LABEL LOG WATCHDOG_PLIST \
           WATCHDOG_LABEL LOCK_STATE LEDGER STAGING TRIAL_DEADLINE \
           TRIAL_SCRIPT TRIAL_PLIST TRIAL_LABEL SERVICE_STATUS QUICK_PAUSE \
           APP_REQUIREMENT TRAFFIC_DIRECTORY GATE_SETTINGS KNOWN_APPS UNINSTALLER; do
    # ${!key} is bash's indirect expansion: the value of the variable NAMED by
    # $key. Not zsh's ${(P)key}, which is why this script declares bash.
    [[ -n "${!key:-}" ]] || die \
        "\`$BINARY_SOURCE paths\` did not report $key, so it is older than this
       script. Rebuild it:  cd $HERE/.. && swift build -c release"
done

# --- checks before anything -------------------------------------------------

if [[ $COMMIT -eq 1 && $EUID -ne 0 ]]; then
    die "--commit needs root (sudo $0 ...)"
fi

# A root daemon whose binary, policy or plist lives in a directory someone
# other than root can write is a root shell for that person - and a one-step
# unlock for the person being blocked. Homebrew on Intel Macs leaves
# /usr/local owned by the admin user, which is exactly this.
#
# Asked of the binary rather than re-implemented here: one rule, one place,
# and the answer the daemon itself will use (TidegateCore/FileTrust.swift).
if ! "$BINARY_SOURCE" trust "$BINARY" "$POLICY" "$ANCHOR_FILE" "$PF_CONF" "$LOCK_STATE" \
        "$PLIST" "$WATCHDOG_PLIST" "$TRIAL_SCRIPT" "$LOG" >/dev/null; then
    die "refusing to install into paths that root alone cannot control (above)"
fi

# The policy has to name this client, or the daemon refuses to start and we
# would have installed a service that only logs an error.
POLICY_NOW="${POLICY_SOURCE:-$POLICY}"
[[ -f "$POLICY_NOW" ]] || die "no policy at $POLICY_NOW. Pass --policy."
if ! "$BINARY_SOURCE" status --policy "$POLICY_NOW" --client "$CLIENT" >/dev/null; then
    die "the policy does not work for client '$CLIENT' (above)."
fi

say "Installing Tidegate Layer 1 for client '$CLIENT'"
[[ $COMMIT -eq 1 ]] || say "DRY RUN - nothing will change. Add --commit to apply."
say ""

# What committing does the moment the daemon starts, said before anything
# else. The example policy blocks at night and on weekday mornings, and the
# installer used to describe every step except "this cuts your network now".
if NOW="$("$BINARY_SOURCE" status --client "$CLIENT" --policy "$POLICY_NOW" 2>&1)"; then
    say "Right now, $POLICY_NOW says:"
    printf '%s\n' "$NOW" | sed 's/^/    /'
    if printf '%s' "$NOW" | head -1 | grep -q "block_all"; then
        say ""
        say "!! COMMITTING CUTS THIS MAC'S NETWORK as soon as the daemon starts,"
        say "!! and keeps it cut until the window ends or an unlock is confirmed."
        if [[ "$TRIAL_MINUTES" -eq 0 ]]; then
            say "!! There is no --trial: nothing will take it off by itself."
            say "!! For a first install, add --trial 20, or pick a quieter hour."
        else
            say "!! The trial takes enforcement off by itself in $TRIAL_MINUTES minutes."
        fi
    fi
    say ""
fi

# Changing the policy while a block is in force can end it early — at once,
# or minutes later: the restarted daemon simply obeys the new file. Only
# refusing a policy that unblocked *right now* let through one whose window
# ends in two minutes with no unlock delay. So during a block, a policy
# change goes through only if `compare` shows it at least as strict at every
# minute of the week (Strictness.swift; the box asks the same question), and
# arming a trial expiry (which removes everything when it fires) never does.
# Otherwise --force, which is recorded.
CHANGES_POLICY=0
CHANGES_CLIENT=0
INSTALLED_CLIENT=""
if [[ -f "$PLIST" ]]; then
    # The client the daemon runs as: its plist's --client argument (the CLI
    # reads the same, InstallPaths.installedClient). Changing it switches
    # this Mac to another device's schedule — an unlock if that one is free.
    INSTALLED_CLIENT="$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST" 2>/dev/null \
        | sed -n '/^ *--client$/{n;s/^ *//;p;q;}')" || true
fi
if [[ -n "$INSTALLED_CLIENT" && "$INSTALLED_CLIENT" != "$CLIENT" ]]; then
    CHANGES_CLIENT=1
fi
# A policy change: a different file — or an installed Mac whose policy has
# gone missing, where deleting it first must not open the gate.
if [[ -n "$POLICY_SOURCE" ]] && ! cmp -s "$POLICY_SOURCE" "$POLICY" 2>/dev/null \
   && [[ -f "$POLICY" || -f "$PLIST" ]]; then
    CHANGES_POLICY=1
fi
if [[ $CHANGES_POLICY -eq 1 || $CHANGES_CLIENT -eq 1 || "$TRIAL_MINUTES" != 0 ]]; then
    LIVE="$("$BINARY_SOURCE" blocking 2>/dev/null)" || true
    LOOSER=""
    if [[ "$TRIAL_MINUTES" != 0 ]]; then
        LOOSER="  --trial would remove everything in $TRIAL_MINUTES minute(s)"
    elif [[ $CHANGES_CLIENT -eq 1 ]]; then
        LOOSER="  the client changes from '$INSTALLED_CLIENT' to '$CLIENT': another device's schedule"
    elif [[ ! -f "$POLICY" ]]; then
        LOOSER="  the installed policy is missing, so the new one cannot be shown to be as strict"
    elif ! LOOSER="$("$BINARY_SOURCE" compare "$POLICY_SOURCE" --policy "$POLICY" 2>&1)"; then
        :   # looser: LOOSER says how (or why it could not be compared)
    else
        LOOSER=""
    fi
    # As root, "unknown" means pf could not be read at all — not a reason to
    # let a loosening through. Only a dry run without root gets the benefit.
    if [[ "$LIVE" == unknown* && $COMMIT -eq 1 ]]; then LIVE=yes; fi
    case "$LIVE" in
        yes)
            if [[ -z "$LOOSER" ]]; then
                say "A block is in force; the new policy is at least as strict everywhere, so it goes ahead."
            elif [[ $FORCE -eq 0 ]]; then
                echo "" >&2
                echo "REFUSING: a block is in force right now, and this would loosen it:" >&2
                echo "$LOOSER" | sed 's/^/  /' >&2
                echo "That can end it without the wait. Wait for the window to end," >&2
                echo "use \`tidegatectl unlock\`, or pass --force, which is recorded." >&2
                exit 1
            else
                say "FORCED: loosening during a block - recording it."
                [[ $COMMIT -eq 0 ]] || "$BINARY_SOURCE" record-forced install --commit >/dev/null
            fi
            ;;
        unknown*)
            say "note: without root this dry run cannot see whether a block is in force."
            say "      A real run refuses to loosen a live block without --force."
            ;;
    esac
fi
say "RECOVERY - write this down now, you cannot read it while blocked."
say "The order matters: a flush while either job runs is undone on its tick."
say "  sudo launchctl bootout system/$WATCHDOG_LABEL"
say "  sudo launchctl bootout system/$LABEL"
say "  sudo pfctl -a tidegate -F rules"
say "For good, once you can:  sudo $UNINSTALLER --commit --force"
say "If you cannot log in at all: docs/03 section 5 (Recovery mode). Print it."
say ""

# --- 0. somewhere only root can write ---------------------------------------
#
# Temp files that become /etc/pf.conf must not sit in a directory anyone else
# can write, or they can be swapped between the parse-check and the install.
# A dry run writes nothing to /etc, so mktemp is fine there.
if [[ $COMMIT -eq 1 ]]; then
    install -d -m 700 -o root -g wheel "$STAGING"
    stage() { mktemp "$STAGING/$1.XXXXXX"; }
    # Cleared on the way out, whether we finished or died. No `rm -rf` on a
    # variable: contents then the directory itself, both allowed to fail.
    trap 'rm -f "$STAGING"/* 2>/dev/null; rmdir "$STAGING" 2>/dev/null; true' EXIT
else
    stage() { mktemp -t "$1"; }
fi

# Fill in a template's placeholders. One list for every template, so one
# added to a template cannot be missing here. None is a substring of another
# (__LABEL__ is not inside __TRIAL_LABEL__), so the order does not matter.
render() {
    sed -e "s|__CLIENT__|$CLIENT|g" \
        -e "s|__BINARY__|$BINARY|g" \
        -e "s|__POLICY__|$POLICY|g" \
        -e "s|__ANCHOR_FILE__|$ANCHOR_FILE|g" \
        -e "s|__LABEL__|$LABEL|g" \
        -e "s|__PLIST__|$PLIST|g" \
        -e "s|__LOG__|$LOG|g" \
        -e "s|__WATCHDOG_LABEL__|$WATCHDOG_LABEL|g" \
        -e "s|__WATCHDOG_PLIST__|$WATCHDOG_PLIST|g" \
        -e "s|__TRIAL_DEADLINE__|$TRIAL_DEADLINE|g" \
        -e "s|__TRIAL_SCRIPT__|$TRIAL_SCRIPT|g" \
        -e "s|__TRIAL_PLIST__|$TRIAL_PLIST|g" \
        -e "s|__TRIAL_LABEL__|$TRIAL_LABEL|g" \
        -e "s|__QUICK_PAUSE__|$QUICK_PAUSE|g" \
        -e "s|__SERVICE_STATUS__|$SERVICE_STATUS|g" \
        "$1"
}

# --- 1. the binary ----------------------------------------------------------

say "1. binary -> $BINARY, and the uninstaller beside it"
step "the uninstaller goes in first, so even an install interrupted halfway"
step "leaves the one fixed path the recovery card names: $UNINSTALLER"
run install -d -m 755 -o root -g wheel "$(dirname "$BINARY")"
run install -m 755 -o root -g wheel "$BINARY_SOURCE" "$BINARY"
run install -m 755 -o root -g wheel "$HERE/uninstall.sh" "$UNINSTALLER"

# --- 2. the policy, and room for the commitment layer -----------------------

say "2. policy -> $POLICY"
step "root-owned and not writable by anyone else: editing it would lift a"
step "block with no password, no wait and no record"
run install -d -m 755 -o root -g wheel "$(dirname "$POLICY")"
if [[ -n "$POLICY_SOURCE" ]]; then
    # 644: the daemon runs as root and only reads it. World-readable because
    # there are no secrets in a policy - see CLAUDE.md on where secrets live.
    run install -m 644 -o root -g wheel "$POLICY_SOURCE" "$POLICY"
else
    step "keeping the installed $POLICY"
fi

say "   lock state -> $LOCK_STATE"
step "whoever can write this can end a wait, so the directory is root's; the"
step "daemon writes the file itself at 600, and doctor checks both"
run install -d -m 755 -o root -g wheel "$(dirname "$LOCK_STATE")"
step "the ledger beside it ($(basename "$LEDGER")) is append-only on purpose -"
step "it is how a reset emergency count becomes visible, so nothing truncates it"

say "   menu bar control -> $QUICK_PAUSE (root's; the app asks over XPC)"

# --- 3. the anchor file, BEFORE pf.conf mentions it -------------------------

say "3. anchor file -> $ANCHOR_FILE"
step "empty for now; the daemon writes the real rules on its first tick"
step "(a MISSING file here would break all of pf, Apple's anchors included)"
run install -d -m 755 -o root -g wheel "$(dirname "$ANCHOR_FILE")"
if [[ -f "$ANCHOR_FILE" ]]; then
    step "already there, leaving its contents alone"
else
    run install -m 644 -o root -g wheel /dev/null "$ANCHOR_FILE"
fi

# --- 4. pf.conf, parse-checked first ----------------------------------------

say "4. $PF_CONF"
# The binary computes the new pf.conf (PfConf): only the lines that are
# missing, and active ones only - a commented-out line references nothing.
# The uninstaller asks the same code to take them out again, so "our lines"
# has one definition and the round trip is exact.
CANDIDATE="$(stage pf.conf.tidegate)"
"$BINARY_SOURCE" pfconf add "$PF_CONF" > "$CANDIDATE" \
    || die "could not compute the new $PF_CONF"

if cmp -s "$PF_CONF" "$CANDIDATE"; then
    step "already references the anchor and loads it at boot, nothing to do"
    rm -f "$CANDIDATE"
else
    # Parse-check before this goes anywhere near /etc. pfctl warns about -f
    # on every run, successes included, so the exit code is the only signal.
    #
    # In a dry run step 3 hasn't created the anchor file, and pfctl treats a
    # missing one as fatal for the whole config. So check against a stand-in
    # empty file at a temp path - an empty anchor file parses fine, so this
    # still tests the syntax we are about to add, just not the real path's
    # existence (which step 3 guarantees before we ever commit).
    CHECK_COPY="$CANDIDATE"
    STAND_IN=""
    if [[ $COMMIT -eq 0 ]]; then
        STAND_IN="$(stage tidegate-anchor)"
        CHECK_COPY="$(stage pf.conf.tidegate.check)"
        sed "s|$ANCHOR_FILE|$STAND_IN|" "$CANDIDATE" > "$CHECK_COPY"
    fi

    step "parse-checking the candidate before installing it"
    if ! pfctl -n -f "$CHECK_COPY" >/dev/null 2>&1; then
        echo "error: the candidate pf.conf does not parse. Not installing it." >&2
        pfctl -n -f "$CHECK_COPY" 2>&1 \
            | grep -viE "use of -f|flushing|see /etc/pf.conf|present in the main" >&2 || true
        rm -f "$CANDIDATE" "$CHECK_COPY" ${STAND_IN:+"$STAND_IN"}
        exit 1
    fi
    step "parses OK"
    [[ "$CHECK_COPY" == "$CANDIDATE" ]] || rm -f "$CHECK_COPY" ${STAND_IN:+"$STAND_IN"}

    BACKUP="$PF_CONF.tidegate-backup.$(date +%Y%m%d%H%M%S)"
    step "backup -> $BACKUP"
    run cp "$PF_CONF" "$BACKUP"
    [[ $COMMIT -eq 1 ]] || { step "the change:"; diff "$PF_CONF" "$CANDIDATE" | sed 's/^/      /' || true; }
    # -S: fsync before the rename, so a crash just after cannot leave a
    # half-written pf.conf for the next boot to choke on.
    run install -S -m 644 -o root -g wheel "$CANDIDATE" "$PF_CONF"
    rm -f "$CANDIDATE"

    step "reloading pf.conf so the anchor is referenced now, not just at boot."
    step "GOTCHA: a reload drops pf rules that Internet Sharing or a VPN added"
    step "while running. Turn those off first, or reconnect them afterwards."
    run pfctl -f "$PF_CONF"
fi

# --- 5. pf enabled ----------------------------------------------------------

say "5. enabling pf"
step "macOS boots with pf OFF - /etc/pf.conf is loaded at startup but never"
step "enabled - so rules can be loaded and ignored. -E takes a reference"
step "rather than overriding anyone else."
step "This reference does NOT survive a reboot; the daemon re-takes it on"
step "every tick, which is why a dead daemon means no enforcement at all."
run pfctl -E
if [[ $COMMIT -eq 1 ]]; then
    pfctl -s info 2>/dev/null | grep -q "Status: Enabled" \
        || die "pfctl -E returned success but pf is still disabled"
    step "confirmed: pf reports Status: Enabled"
fi

# --- 6. the trial self-destruct, armed BEFORE anything blocks ---------------

if [[ "$TRIAL_MINUTES" -eq 0 ]]; then
    say "6. no trial self-destruct"
    step "for a first install on a machine you care about, --trial MINUTES"
    step "takes enforcement off again by itself at a deadline"
else
    say "6. trial self-destruct in $TRIAL_MINUTES min -> $TRIAL_DEADLINE"
    step "armed before the daemon starts, so it is already counting if the"
    step "first tick strands this machine"
    DEADLINE=$(( $(date +%s) + TRIAL_MINUTES * 60 ))
    TRIAL_SH="$(stage tidegate-trial)"
    render "$HERE/tidegate-trial.template.sh" > "$TRIAL_SH"
    # A missed placeholder would become a literal path and the self-destruct
    # would quietly fail to disarm anything.
    if grep -q '__[A-Z_]*__' "$TRIAL_SH"; then
        die "the trial script still has placeholders: $(grep -o '__[A-Z_]*__' "$TRIAL_SH" | sort -u | tr '\n' ' ')"
    fi
    run install -m 755 -o root -g wheel "$TRIAL_SH" "$TRIAL_SCRIPT"

    TRIAL_PL="$(stage tidegate.trial.plist)"
    render "$HERE/tidegate.trial.plist" > "$TRIAL_PL"
    plutil -lint "$TRIAL_PL" >/dev/null || die "generated trial plist is malformed"
    run install -m 644 -o root -g wheel "$TRIAL_PL" "$TRIAL_PLIST"
    rm -f "$TRIAL_SH" "$TRIAL_PL"

    # The deadline last: the job is a no-op until this file exists, so
    # nothing can fire half-installed.
    if [[ $COMMIT -eq 1 ]]; then
        printf '%s\n' "$DEADLINE" > "$TRIAL_DEADLINE"
        chmod 644 "$TRIAL_DEADLINE"
        run launchctl bootout "system/$TRIAL_LABEL" 2>/dev/null || true
    else
        step "would write deadline $DEADLINE ($(date -r "$DEADLINE" 2>/dev/null || true))"
    fi
    run launchctl bootstrap system "$TRIAL_PLIST"
    step "disarm early with: sudo rm $TRIAL_DEADLINE && sudo launchctl bootout system/$TRIAL_LABEL"
fi

# --- 7. the daemon and its watchdog -----------------------------------------

# Render a plist template, install it root-owned, and hand it to launchd.
# One definition for two jobs: a second copy is where one of them quietly
# stops being replaced on reinstall.
install_job() {
    local template="$1" destination="$2" label="$3" candidate
    candidate="$(stage "$(basename "$template")")"
    render "$template" > "$candidate"
    plutil -lint "$candidate" >/dev/null \
        || die "the generated $(basename "$destination") is malformed"
    step "plist is valid"
    run install -m 644 -o root -g wheel "$candidate" "$destination"
    rm -f "$candidate"
    if [[ $COMMIT -eq 1 ]] && launchctl print "system/$label" >/dev/null 2>&1; then
        step "already loaded, replacing it"
        run launchctl bootout "system/$label"
    fi
    run launchctl bootstrap system "$destination"
}

say "7. daemon -> $PLIST"
# The log lists servers the gate opened or refused: part of a browsing
# history. launchd creates it world-readable and keeps an existing file's
# mode, so it is made root-only first (security review, 2026-12-15).
if [[ -e "$LOG" ]]; then
    run chmod 600 "$LOG"
else
    run install -m 600 -o root -g wheel /dev/null "$LOG"
fi
# Rotated by macOS's newsyslog at 1 MB, five kept, so no flood of log lines
# can fill the disk. Columns: file, owner:group, mode, count, size (KB),
# time (* = any), flags (J = bzip2 old ones).
ROTATION=/etc/newsyslog.d/tidegate.conf
rotation_candidate="$(stage tidegate.newsyslog.conf)"
printf '%s root:wheel 600 5 1024 * J\n' "$LOG" > "$rotation_candidate"
run install -m 644 -o root -g wheel "$rotation_candidate" "$ROTATION"
rm -f "$rotation_candidate"
install_job "$HERE/tidegate.daemon.plist" "$PLIST" "$LABEL"

# Installed is not running. launchd accepts a job and then declines to start
# it for its own reasons - a Login Items switch turned off, for one - and a
# daemon that never runs means nothing is enforced.
if [[ $COMMIT -eq 1 ]]; then
    sleep 2
    if launchctl print "system/$LABEL" 2>/dev/null | grep -qE 'state = running|pid = [0-9]+'; then
        step "confirmed: launchd is running it"
    else
        say ""
        say "WARNING: the job is loaded but does not appear to be running."
        say "         Check: sudo launchctl print system/$LABEL"
        say "         and:   tail -20 $LOG"
        say "         System Settings > General > Login Items & Extensions can"
        say "         block it ('BTM policy') with no password."
    fi
fi

say "8. watchdog -> $WATCHDOG_PLIST"
step "runs every 5 min and enforces if the daemon is not running, so that"
step "one switch in Login Items plus a reboot is not an unblock"
step "it stands down while a --trial expiry is armed, or it would undo it"
install_job "$HERE/tidegate.watchdog.plist" "$WATCHDOG_PLIST" "$WATCHDOG_LABEL"
# No pid check here: this job exits between runs, so "not running" is its
# normal state. That it is loaded is all launchctl can tell us; whether it
# actually fires is what the log shows over the next five minutes.
if [[ $COMMIT -eq 1 ]]; then
    if launchctl print "system/$WATCHDOG_LABEL" >/dev/null 2>&1; then
        step "confirmed: loaded"
    else
        say ""
        say "WARNING: the watchdog did not load. The daemon still enforces, but"
        say "         switching it off would then stop everything."
    fi
fi

# --- what to do next --------------------------------------------------------

say ""
if [[ $COMMIT -eq 1 ]]; then
    say "Installed. Now verify, in this order:"
else
    say "Dry run complete. Re-run with --commit, then verify:"
fi
say "  sudo $BINARY doctor --client $CLIENT --policy $POLICY"
say "       every check must pass. 'pf is enabled' and the two anchor checks"
say "       are the ones that decide whether anything is filtered at all."
say "  sudo $BINARY selftest --client $CLIENT --policy $POLICY --commit"
say "       cuts the network for a few seconds and proves packets stop, from"
say "       this process AND from one we did not write"
say "  sudo $BINARY unlock status --client $CLIENT --policy $POLICY"
say "       the commitment layer. request, wait, confirm - and if you have to,"
say "       emergency, which is counted for life and recorded"
say "  tail -f $LOG"
say "       the watchdog is silent while the daemon is healthy; a WATCHDOG"
say "       line means the daemon stopped and this took over"
if [[ "$TRIAL_MINUTES" -gt 0 ]]; then
    say ""
    say "A trial expiry is armed, so doctor will FAIL until you disarm it."
    say "That is deliberate: a countdown to remove enforcement is not health."
fi
say ""
say "Until the selftest says PROVEN, assume nothing is enforced."
