#!/bin/bash
#
# vm-proof.sh — runs docs/03's Stage 1 procedure (steps 2-14) inside a
# throwaway macOS VM and ends with PROVEN, or names each step that failed.
# Exists because the procedure has two reboots and fifteen minutes of waits,
# which is where a person misreads an output; and because its log is the
# evidence, to bring back to the host.
#
#   sudo ~/tidegate-vm/ops/vm-proof.sh     # then again after each reboot it asks for
#
# WATCH OUT: this installs Layer 1 for real and cuts this machine's network.
# It refuses to run anywhere but a virtual machine. If it leaves the VM
# offline: sudo /usr/local/libexec/tidegate-uninstall --commit --force,
# or wait for the trial expiry it arms (steps 5-7), or delete the VM.
#
# Step 15 (the Login Items switch, Recovery mode) needs the GUI and stays
# manual. Everything here writes to /var/tmp/tidegate-vm-proof/, not /tmp,
# which may be emptied at restart.

set -uo pipefail   # not -e: a failed check is reported and the run goes on

HERE="$(cd "$(dirname "$0")/.." && pwd)"
DIR=/var/tmp/tidegate-vm-proof
CLIENT=laptop
POLICY_FILE="$HERE/vm-test-policy.json"
BIN_SOURCE="$HERE/tidegatectl"

die() { echo "vm-proof: $*" >&2; exit 2; }

# The one guard that matters: 1 inside Apple's Virtualization framework (and
# other hypervisors), 0 on real hardware, absent on very old macOS.
[[ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" == 1 ]] \
    || die "refusing: this is not a virtual machine. This script cuts the network."
[[ $EUID -eq 0 ]] || die "run it with sudo"
[[ -x "$BIN_SOURCE" ]] || die "no tidegatectl at $BIN_SOURCE (docs/03 step 1)"

# A sleeping VM misses launchd's StartInterval firings, and the watchdog and
# the trial expiry both run on them. Stay awake for as long as this runs.
caffeinate -dims -w $$ &

mkdir -p "$DIR"
LOG="$DIR/log.txt"
RESULTS="$DIR/results.txt"
PHASE_FILE="$DIR/phase"
exec > >(tee -a "$LOG") 2>&1

# Installed locations, asked of the binary rather than copied, as install.sh
# does. Only the keys used here.
while IFS='=' read -r key value; do
    case "$key" in
        BINARY) CTL=$value ;;
        LEDGER) LEDGER=$value ;;
        LOG) DAEMON_LOG=$value ;;
        ANCHOR_FILE) ANCHOR_FILE=$value ;;
        PLIST) PLIST=$value ;;
        LABEL) LABEL=$value ;;
        TRIAL_DEADLINE) TRIAL_DEADLINE=$value ;;
        TRIAL_LABEL) TRIAL_LABEL=$value ;;
        UNINSTALLER) UNINSTALLER=$value ;;
    esac
done < <("$BIN_SOURCE" paths)

# --- reporting ---------------------------------------------------------------

FAILED=0
pass() { echo "  PASS  $*"; echo "PASS  $*" >> "$RESULTS"; }
fail() { echo "  FAIL  $*"; echo "FAIL  $*" >> "$RESULTS"; FAILED=1; }
# A measurement the procedure asks for, with no right answer to check.
note() { echo "  NOTE  $*"; echo "NOTE  $*" >> "$RESULTS"; }
step() { echo; echo "== step $*"; }
# Run, show the output indented, keep its exit status.
show() { echo "  \$ $*"; "$@" 2>&1 | sed 's/^/    /'; return "${PIPESTATUS[0]}"; }
check() {  # check "what" command... : PASS if it succeeds
    local what=$1; shift
    if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi
}
# Steps after a failed one would test nothing, so stop and say how to free it.
stop() {
    fail "$*"
    echo
    echo "Stopped. To free the VM: sudo $UNINSTALLER --commit --force"
    echo "The log is $LOG"
    exit 1
}

online() { curl -sS -m 5 -o /dev/null https://example.com 2>/dev/null; }
offline() { ! online; }
wait_for() {  # wait_for SECONDS command... : poll every 5 s
    local limit=$1; shift
    local waited=0
    until "$@" >/dev/null 2>&1; do
        (( waited >= limit )) && return 1
        sleep 5; waited=$((waited + 5))
    done
}
# 0, not "", for a ledger nothing has written to yet: "(( 1 > ))" is a syntax
# error, which read as "not recorded" in exactly the case that was.
count() { local n; n=$(grep -c -- "$1" "$2" 2>/dev/null); echo "${n:-0}"; }
# For wait_for, which re-runs its command each poll: "$(count ...)" written in
# the call itself would be expanded once, and the poll would never see a change.
grew_past() { (( $(count "$1" "$2") > $3 )); }
blocking_rules() { pfctl -a tidegate -s rules 2>/dev/null | grep -q '^block'; }
# The installed policy is tidegatectl's default, so no --policy below.
doctor() { "$CTL" doctor --client "$CLIENT"; }
# Matched with -E 'pid = N', not "state = running": launchctl print is not
# an API and its state wording has changed between releases (Launchctl.swift).
daemon_running() { launchctl print "system/$LABEL" 2>/dev/null | grep -qE 'pid = [0-9]+'; }
# A phase that says "after the reboot" must not pass without one.
boot_time() { sysctl -n kern.boottime; }
require_reboot() {
    [[ "$(boot_time)" != "$(cat "$DIR/boot" 2>/dev/null)" ]] \
        || die "this machine has not rebooted since the last phase. Run: sudo reboot"
}
# The FAIL lines doctor prints: exactly one, containing $1. Captured first:
# under pipefail, "doctor | grep" takes doctor's exit status, which is 1
# exactly when it shows the FAIL being looked for.
only_failure_is() {
    local failures
    failures=$(doctor 2>&1 | grep '^\[FAIL\]')
    [[ $(printf '%s\n' "$failures" | grep -c .) -eq 1 && "$failures" == *"$1"* ]]
}
install_gk() {
    show "$HERE/ops/install.sh" --binary "$BIN_SOURCE" --client "$CLIENT" \
        --policy "$POLICY_FILE" "$@"
}

# --- phase 1: before the first reboot ----------------------------------------

phase1() {
    : > "$RESULTS"
    echo "vm-proof phase 1 of 3, $(date)"

    step "1: the files are here"
    check "tidegatectl, ops/ and the VM policy present" \
        test -x "$BIN_SOURCE" -a -x "$HERE/ops/install.sh" -a -f "$POLICY_FILE"
    online || stop "the VM has no network to begin with, so nothing can be proven"

    step "2: pf's starting state"
    if pfctl -s info 2>/dev/null | grep -q 'Status: Disabled'; then
        pass "pf is off before installing (macOS boots with it off)"
    else
        note "pf was already enabled before installing — something else uses it"
    fi

    step "3: keep pf.conf for step 12"
    grep -q 'anchor "tidegate"' /etc/pf.conf \
        && die "pf.conf already mentions tidegate: use a fresh VM (or delete $DIR after uninstalling)"
    cp /etc/pf.conf "$DIR/pf.conf.before" && pass "kept $DIR/pf.conf.before"

    step "4: the installer's dry run"
    local out
    out=$(install_gk 2>&1) || fail "the dry run exited non-zero"
    echo "$out"
    [[ "$out" == *"COMMITTING CUTS THIS MAC'S NETWORK"* ]] \
        && pass "the dry run warns, in capitals, that committing cuts the network" \
        || fail "the dry run did not warn that committing cuts the network"
    check "the dry run left pf.conf alone" cmp -s "$DIR/pf.conf.before" /etc/pf.conf
    check "the dry run installed nothing" test ! -e "$CTL"

    step "5: install, with a 30-minute self-destruct"
    install_gk --commit --trial 30 || stop "the installer failed"
    wait_for 60 offline && pass "the network is gone" || stop "still online after a minute"

    step "6: doctor (selftest comes in step 11: it needs the network up first)"
    show doctor
    only_failure_is "no pending self-destruct" \
        && pass "doctor: everything passes but the armed trial" \
        || fail "doctor: expected exactly one FAIL, the armed trial"

    count enforcement_restored "$LEDGER" > "$DIR/restored-before-reboot"
    boot_time > "$DIR/boot"
    echo 2 > "$PHASE_FILE"
    echo
    echo "Phase 1 done. Now: sudo reboot — log in, and run this again"
    echo "before $(date -v+25M '+%H:%M') (the trial frees the VM at 30 minutes):"
    echo "  sudo $HERE/ops/vm-proof.sh"
}

# --- phase 2: after the first reboot -----------------------------------------

phase2() {
    echo "vm-proof phase 2 of 3, $(date)"
    require_reboot
    [[ -f "$TRIAL_DEADLINE" ]] || stop "the trial already expired; start again from a fresh VM"

    step "14, second half: does a plain reboot look like tampering?"
    local before after
    before=$(cat "$DIR/restored-before-reboot")
    after=$(count enforcement_restored "$LEDGER")
    if [[ "$after" == "$before" ]]; then
        note "no enforcement_restored after the reboot: the boot path loads our rules first"
    else
        note "$((after - before)) enforcement_restored line(s) after a PLAIN reboot — the false positive docs/03 step 14 describes. Record it in docs/02"
    fi

    step "7: after the reboot"
    show pfctl -s info | head -3
    pfctl -s info 2>/dev/null | grep -q 'Status: Enabled' \
        && pass "pf is enabled again after the reboot" \
        || fail "pf is NOT enabled after the reboot"
    check "still offline after the reboot" offline
    show doctor
    only_failure_is "no pending self-destruct" \
        && pass "doctor after the reboot: everything passes but the armed trial" \
        || fail "doctor after the reboot: expected exactly one FAIL, the armed trial"

    step "8: disarm the trial"
    rm -f "$TRIAL_DEADLINE"
    launchctl bootout "system/$TRIAL_LABEL" 2>/dev/null
    show doctor && pass "doctor: everything passes, with nothing propping it up" \
        || fail "doctor has a FAIL with the trial disarmed"

    step "measurement: does pf print our rules back as it parses them?"
    # If the two match, doctor could compare the live anchor with the
    # generated rules exactly, and a REPLACED anchor (not just a flushed one)
    # would be caught. Recorded, not judged: docs/05 waits on this.
    pfctl -a tidegate -s rules > "$DIR/live-rules.txt" 2>&1
    pfctl -nv -a tidegate -f "$ANCHOR_FILE" > "$DIR/parsed-rules.txt" 2>&1  # -n loads nothing
    if diff -q "$DIR/live-rules.txt" "$DIR/parsed-rules.txt" >/dev/null; then
        note "pf prints the live rules exactly as it parses our file: an exact doctor check is possible"
    else
        note "live and parsed rules differ (kept in $DIR/live-rules.txt and parsed-rules.txt)"
    fi

    step "14, first half: is a flushed anchor restored and recorded?"
    before=$(count enforcement_restored "$LEDGER")
    show pfctl -a tidegate -F rules
    blocking_rules && fail "the flush left the rules in place, so the next check proves nothing"
    wait_for 70 blocking_rules \
        && pass "the daemon put the rules back within a tick" \
        || fail "the rules did not come back within 70 s"
    grew_past enforcement_restored "$LEDGER" "$before" \
        && pass "the flush is in the ledger (enforcement_restored)" \
        || fail "the flush was not recorded in the ledger"
    show doctor | grep -i "removed behind" || true

    step "9: flush everything; the daemon must re-reference its anchor"
    before=$(count REPAIRED "$DAEMON_LOG")
    show pfctl -F all
    wait_for 70 grew_past REPAIRED "$DAEMON_LOG" "$before" \
        && pass "REPAIRED in $DAEMON_LOG" \
        || fail "no REPAIRED line within 70 s"
    show doctor && pass "doctor passes again" || fail "doctor FAILs after the repair"
    check "still offline" offline

    step "10: stop the daemon; the watchdog alone must restore the block"
    before=$(count "enforcing in its place" "$DAEMON_LOG")
    show launchctl bootout "system/$LABEL" || fail "could not stop the daemon"
    show pfctl -a tidegate -F rules
    blocking_rules && fail "the flush left the rules in place, so the next check proves nothing"
    wait_for 360 blocking_rules \
        && pass "the watchdog restored the rules" \
        || fail "no rules after six minutes with only the watchdog"
    grew_past "enforcing in its place" "$DAEMON_LOG" "$before" \
        && pass "the log says WATCHDOG enforcing, not standing down" \
        || fail "no WATCHDOG enforcing line in $DAEMON_LOG"
    show doctor
    only_failure_is "the daemon is NOT running" \
        && pass "doctor FAILs because the daemon is not running, and for nothing else" \
        || fail "doctor did not report the stopped daemon (alone)"
    show launchctl bootstrap system "$PLIST"
    wait_for 60 daemon_running \
        && pass "the daemon is running again" || stop "the daemon would not start again"

    step "11 and 13: unlock, and whether an open connection survives the block"
    show "$CTL" unlock request --client "$CLIENT" --commit || fail "unlock request failed"
    local early
    if early=$("$CTL" unlock confirm --client "$CLIENT" --commit 2>&1); then
        fail "a confirm before the two-minute wait was ACCEPTED"
    elif [[ "$early" == *"still waiting"* ]]; then
        pass "a confirm before the wait is refused: $early"
    else
        fail "the early confirm failed, but not because of the wait: $early"
    fi
    echo "  waiting out the two-minute delay"
    sleep 125
    show "$CTL" unlock confirm --client "$CLIENT" --commit \
        && pass "the confirm after the wait is accepted" || fail "the confirm after the wait failed"
    show "$CTL" status --client "$CLIENT" \
        | grep -q "unlock is in force" \
        && pass "status says unlocked, despite the schedule" \
        || fail "status does not mention the unlock"
    wait_for 60 online && pass "the network works during the unlock" \
        || fail "still offline during the unlock"
    measure_open_connection

    step "6, moved here: an emergency unlock, and selftest inside it"
    show "$CTL" unlock emergency --client "$CLIENT" --commit \
        && pass "an emergency unlock is granted at once" || fail "the emergency unlock failed"
    wait_for 60 online && pass "the network works during the emergency" \
        || fail "still offline during the emergency unlock"
    selftest_between_ticks
    wait_for 300 offline && pass "the block came back when the emergency ended" \
        || fail "still online five minutes after the emergency should have ended"

    step "12: uninstall"
    local refusal status
    refusal=$("$UNINSTALLER" --commit 2>&1); status=$?
    echo "$refusal" | sed 's/^/    /'
    if (( status == 1 )) && [[ "$refusal" == *REFUSING* ]]; then
        pass "the uninstaller refuses during a block"
    else
        fail "the uninstaller did not refuse as it should (exit $status)"
    fi
    before=$(count enforcement_cleared "$LEDGER")
    show "$UNINSTALLER" --commit --force || fail "the forced uninstall failed"
    grew_past enforcement_cleared "$LEDGER" "$before" \
        && pass "the forced removal is in the ledger" \
        || fail "the forced removal was not recorded"
    show diff "$DIR/pf.conf.before" /etc/pf.conf \
        && pass "pf.conf is exactly as before" || fail "pf.conf differs from before"
    wait_for 30 online && pass "the network is back" || fail "still offline after uninstalling"

    step "12a: a 2-minute trial must leave nothing that blocks after a reboot"
    install_gk --commit --trial 2 || stop "the reinstall failed"
    # Checked before the reboot, or a trial that missed its minute would fire
    # at boot instead and phase 3 would pass while testing a different path.
    echo "  waiting for the two-minute trial to expire (its job runs once a minute)"
    wait_for 240 test ! -e "$TRIAL_DEADLINE" \
        && pass "the trial expired before the reboot" || fail "the trial had not expired after four minutes"
    wait_for 60 online && pass "the expired trial freed the network" \
        || fail "still offline after the trial expired"
    check "the expired trial removed the daemon's plist" test ! -e "$PLIST"
    boot_time > "$DIR/boot"
    echo 3 > "$PHASE_FILE"
    echo
    echo "Phase 2 done. Now: sudo reboot — log in, and run this once more:"
    echo "  sudo $HERE/ops/vm-proof.sh"
}

# Step 13. pf checks its state table before its rules, so a connection opened
# during the unlock may never meet the block. A slow download straddles the
# moment the unlock ends; if its file keeps growing afterwards, it got through.
measure_open_connection() {
    local file="$DIR/straddling-download"
    rm -f "$file"
    curl -s -o "$file" --limit-rate 50k \
        'https://speed.cloudflare.com/__down?bytes=200000000' &
    local downloader=$!
    sleep 10
    if [[ ! -s "$file" ]]; then
        note "step 13 not measured: the long download did not start"
    fi
    echo "  waiting for the unlock to end (three minutes) and the block to return"
    if wait_for 300 offline; then
        pass "the block came back by itself when the unlock ended"
    else
        fail "still online five minutes after the unlock should have ended"
    fi
    if [[ -s "$file" ]]; then
        # Data already in the kernel's receive buffer still lands after the
        # block, so wait for that to drain before measuring.
        local drained grown
        sleep 60
        drained=$(stat -f %z "$file")
        sleep 30
        grown=$(( $(stat -f %z "$file") - drained ))
        if (( grown > 0 )); then
            note "an open connection SURVIVED the block: $grown bytes in 30 s, a minute after it returned. A BYPASS — see docs/03 step 13"
        else
            note "the open connection stalled when the block returned: no bypass"
        fi
    fi
    kill "$downloader" 2>/dev/null
    pfctl -s state > "$DIR/states-after.txt" 2>&1
}

# --- phase 3: after the second reboot ----------------------------------------

phase3() {
    echo "vm-proof phase 3 of 3, $(date)"
    require_reboot
    step "12a, after the reboot"
    wait_for 30 online && pass "the network works after the reboot" \
        || fail "OFFLINE after the reboot: the expired trial left something enforcing"
    if launchctl print "system/$LABEL" >/dev/null 2>&1; then
        fail "launchd still holds $LABEL"
    else
        pass "no daemon after the expired trial"
    fi
    local leftovers
    leftovers=$(ls /Library/LaunchDaemons/tidegate.* 2>/dev/null)
    [[ -z "$leftovers" ]] && pass "no tidegate.* plist left" \
        || fail "left behind: $leftovers"

    step "finish with the uninstaller"
    if [[ -x "$UNINSTALLER" ]]; then
        show "$UNINSTALLER" --commit || fail "the final uninstall failed"
    fi
    show diff "$DIR/pf.conf.before" /etc/pf.conf \
        && pass "pf.conf is exactly as it was at the start" || fail "pf.conf differs from the start"
    echo done > "$PHASE_FILE"
    summary
}

# Step 6 of docs/03, moved here. selftest first checks the internet is
# reachable (or it would prove nothing), so it cannot run under an all-day
# block; it runs during the unlock. GOTCHA: the daemon re-applies the
# schedule's rules every tick, which would lift selftest's block halfway
# through, so start it just after a tick (the daemon rewrites the anchor file
# each tick) to leave the most room.
selftest_between_ticks() {
    local stamp
    stamp=$(stat -f %m "$ANCHOR_FILE" 2>/dev/null)
    wait_for 40 sh -c "[ \"\$(stat -f %m '$ANCHOR_FILE')\" != '$stamp' ]" \
        || note "did not see a daemon tick; selftest may be interrupted by one"
    show "$CTL" selftest --client "$CLIENT" --commit \
        && pass "selftest PROVEN: packets stop, from its own sockets and from curl" \
        || fail "selftest did not prove enforcement"
}

summary() {
    echo
    echo "== results"
    cat "$RESULTS"
    echo
    if grep -q '^FAIL' "$RESULTS"; then
        echo "NOT PROVEN: $(grep -c '^FAIL' "$RESULTS") check(s) failed, above."
    else
        echo "PROVEN: steps 2-14 of docs/03 behaved as written. NOTE lines are"
        echo "measurements to record in docs/02. Step 15 is still to do by hand."
    fi
    echo "Bring $LOG back to the host (the network works again)."
    grep -q '^FAIL' "$RESULTS" && FAILED=1
}

case "$(cat "$PHASE_FILE" 2>/dev/null)" in
    ""|1) phase1 ;;
    2) phase2 ;;
    3) phase3 ;;
    done) summary ;;
    *) die "unknown phase in $PHASE_FILE; delete $DIR to start again" ;;
esac
exit "$FAILED"
