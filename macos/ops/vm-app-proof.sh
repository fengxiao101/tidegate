#!/bin/bash
#
# vm-app-proof.sh — proves the app's engine inside a throwaway macOS VM after
# Set Up has run there: the quick pause, the on-demand gate, level 3
# (while away, work you started still connects; unknown programs do not),
# and the daily report that records it all.
#
#   sudo "<shared folder>/vm-app-proof.sh"        # in the VM's Terminal
#
# Root because the quick pause and the gate are root's now (docs/09, M1):
# it drives them through `tidegatectl`, as the menu does over XPC. Keep the
# Tidegate menu app running: it tells the daemon Terminal is in front, which
# is what makes this script's own downloads "work you started".
#
# Covers docs/09 E1, G1 (part), G2, G10, A1 (part), A10, W1 (part: the watch
# week, Stopped recently, remote access and DHCP tables; VMs need a VM inside
# the VM). Writes its log, and copies the service logs, beside itself.
#
# WATCH OUT: cuts this VM's internet for a few minutes. Refuses to run on real
# hardware. Recovery: sudo /usr/local/libexec/tidegatectl pause off --commit;
# sudo /usr/local/libexec/tidegatectl gate off --commit.

set -uo pipefail   # not -e: a failed check is reported and the run goes on

HERE="$(cd "$(dirname "$0")" && pwd)"
LOG="$HERE/vm-app-proof.log"
touch "$LOG" 2>/dev/null || LOG=/var/tmp/tidegate-app-proof.log
CTL=/usr/local/libexec/tidegatectl
STATUS=/var/db/tidegate/status.json
LOCAL_PORT=            # chosen by the server below: any free port
TIMED_SECONDS=60       # long enough to probe inside, short enough to wait out
PUBLIC_IP=1.1.1.1      # by address, so a DNS answer cannot mask a block
PUBLIC_HOST=www.apple.com
PROBE_URL=https://example.com
JOB=app.tidegate.prooftest   # launchd jobs: how malware runs, not from you
JOBS_FILE=/var/tmp/tidegate-proof-jobs   # every job's label, for cleanup
STOPPED=/var/db/tidegate/stopped.json
KNOWN=/var/db/tidegate/known-apps.json
# While it exists, the daemon logs who each connection was judged as, on
# the gate's side and the report's (docs/09 A10). Root-only; off at cleanup.
DEBUG_FLAG=/var/db/tidegate/debug-attribution

[[ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" == 1 ]] \
    || { echo "refusing: this is not a virtual machine" >&2; exit 2; }
[[ $EUID -eq 0 ]] || { echo "run it with sudo" >&2; exit 2; }
[[ -x "$CTL" && -r "$STATUS" ]] || { echo "Tidegate is not set up here: run Set Up in the app first" >&2; exit 2; }

: > "$LOG"
touch "$DEBUG_FLAG"
LOG_START=$(( $(wc -l < /var/log/tidegate.log 2>/dev/null || echo 0) + 1 ))   # this run's lines only
since_start() { tail -n +"$LOG_START" /var/log/tidegate.log 2>/dev/null; }
FAILED=0
say()  { printf '%s  %s\n' "$(date -u +%T)" "$*" | tee -a "$LOG"; }
pass() { say "PASS  $*"; }
fail() { say "FAIL  $*"; FAILED=$((FAILED + 1)); }
expect() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
refuse() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$what"; else pass "$what"; fi; }

field() { plutil -extract "$1" raw -o - "$STATUS" 2>/dev/null; }
public_ip()    { curl -s --max-time 5 -o /dev/null "http://$PUBLIC_IP"; }
public_name()  { curl -s --max-time 5 -o /dev/null "https://$PUBLIC_HOST"; }
localhost_up() { curl -s --max-time 3 "http://127.0.0.1:$LOCAL_PORT" | grep -q ok; }
gateway()      { route -n get default 2>/dev/null | awk '/gateway/ {print $2}'; }
lan_up()       { ping -c 1 -t 3 "$(gateway)"; }
has_address()  { [[ -n "$(ipconfig getifaddr en0)" ]]; }
# The internet back after a block lifts: tries for up to 15 s and says how
# long it took. Run 11 (2026-12-19) failed one 5 s try right after a resume
# that 18 earlier tries passed; one try cannot tell slow from never.
back_online() {
    local start=$SECONDS
    while (( SECONDS - start < 15 )); do
        public_ip && { pass "$1 ($((SECONDS - start)) s)"; return; }
    done
    fail "$1 (not within 15 s)"
}
pf_table()     { pfctl -a tidegate -t "$1" -T show 2>/dev/null; }
# Seconds since the last keyboard or mouse input: the daemon's presence
# signal. 300 s without any and the gate counts you away (Presence.swift).
idle_seconds() { ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print int($NF / 1000000000); exit}'; }
say_idle()     { say "   no input in the VM for $(idle_seconds) s (away after 300 s)"; }

# stopped_field NAME KEY: KEY of the entry named NAME in Stopped recently.
stopped_field() {
    local i=0 name
    while name="$(plutil -extract "$i.name" raw -o - "$STOPPED" 2>/dev/null)"; do
        [[ "$name" == "$1" ]] && { plutil -extract "$i.$2" raw -o - "$STOPPED"; return; }
        i=$((i + 1))
    done
    return 1
}

# launchd_fetch TOOL...: run a download as a launchd job (how malware runs,
# not you) and print "ok" if it connected at all within 15 s.
# GOTCHA: `launchctl submit` keeps a job alive, restarting it every 10 s
# after it exits, and its jobs outlived `remove` in the VM: run 6
# (2026-12-17) still saw run 5's downloads. So each job is a plist that
# runs once (KeepAlive false), loaded and unloaded by bootstrap/bootout.
LAST_JOB_OUT=""
launchd_fetch() {
    local label="$JOB.$RANDOM$RANDOM"
    local out="/var/tmp/$label.out" plist="/var/tmp/$label.plist"
    echo "$label" >> "$JOBS_FILE"
    # plutil, not PlistBuddy: PlistBuddy strips the quotes inside a value.
    plutil -create xml1 "$plist" >/dev/null
    plutil -insert Label -string "$label" "$plist" >/dev/null
    plutil -insert ProgramArguments -array "$plist" >/dev/null
    local argument
    for argument in /bin/sh -c "$* >/dev/null 2>&1 && echo ok"; do
        plutil -insert ProgramArguments -string "$argument" -append "$plist" >/dev/null
    done
    plutil -insert RunAtLoad -bool true "$plist" >/dev/null
    plutil -insert KeepAlive -bool false "$plist" >/dev/null
    plutil -insert StandardOutPath -string "$out" "$plist" >/dev/null
    launchctl bootstrap system "$plist" >/dev/null 2>&1
    sleep 15
    stop_job "$label"
    rm -f "$plist"
    grep -q ok "$out" 2>/dev/null && echo ok
    head -c 200 "$out" > /var/tmp/tidegate-last-job.out 2>/dev/null
}
launchd_connects() { [[ "$(launchd_fetch "$@")" == ok ]]; }
# GOTCHA: under sudo from Terminal, `launchctl submit` and `list` work in
# your login session's domain (gui/UID), not system: run 6's sweep of
# `list` and `print system` found none of run 5's jobs. Look in all three.
CONSOLE_UID="$(stat -f %u /dev/console)"
JOB_DOMAINS="system gui/$CONSOLE_UID user/$CONSOLE_UID"
stop_job() {
    local domain
    for domain in $JOB_DOMAINS; do launchctl bootout "$domain/$1" 2>/dev/null; done
    launchctl remove "$1" 2>/dev/null   # a `submit` job from an older proof
    launchctl asuser "$CONSOLE_UID" launchctl remove "$1" 2>/dev/null
}
# Every job of ours launchd still holds, from this run or an earlier one:
# the labels file only knows this run's. The oldest proofs used $JOB bare.
stop_all_jobs() {
    local label domain count=0
    for label in $( { launchctl list; launchctl asuser "$CONSOLE_UID" launchctl list
                      for domain in $JOB_DOMAINS; do launchctl print "$domain"; done
                    } 2>/dev/null | grep -oE "$JOB(\.[0-9]+)?" | sort -u ); do
        stop_job "$label"; count=$((count + 1))
    done
    echo "$count"
}
# Downloads to the proof's own targets that nothing of this run started:
# evidence for the checks they would muddy.
stray_probes() {
    ps -axo pid,ppid,command | grep -E "example\.com|17\.253\.144\.10" | grep -v grep
}

wait_for() {   # wait_for "plutil-path" value seconds: prints seconds taken
    local key="$1" value="$2" limit="${3:-10}" start=$SECONDS
    while (( SECONDS - start <= limit )); do
        [[ "$(field "$key")" == "$value" ]] && { echo $((SECONDS - start)); return 0; }
        sleep 0.2
    done
    return 1
}

# A tiny localhost server, standing in for a developer's dev server; it
# accepts many connections (perl), unlike a one-shot nc. Port 0: the
# kernel picks a free one. A fixed port once met a listener left from an
# earlier run, which answered once and made every later check fail.
PORT_FILE="$(mktemp)"
perl -MIO::Socket::INET -e '
  my $s = IO::Socket::INET->new(LocalAddr=>"127.0.0.1:0", Listen=>5, ReuseAddr=>1) or die $!;
  open(my $f, ">", $ARGV[0]); print $f $s->sockport; close $f;
  while (my $c = $s->accept) { print $c "HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok"; close $c }' "$PORT_FILE" &
SERVER=$!
cleanup() {
    kill $SERVER 2>/dev/null
    while read -r label; do stop_job "$label"; done < "$JOBS_FILE" 2>/dev/null
    stop_all_jobs >/dev/null
    rm -f "$JOBS_FILE" "$DEBUG_FLAG"
    "$CTL" gate watch 0 --commit >/dev/null 2>&1
    "$CTL" gate remote off --commit >/dev/null 2>&1
    "$CTL" gate strict off --commit >/dev/null 2>&1
    "$CTL" pause off --commit >/dev/null 2>&1
    "$CTL" gate away 0 --commit >/dev/null 2>&1
    "$CTL" gate off --commit >/dev/null 2>&1
}
trap cleanup EXIT
leftover="$(stop_all_jobs)"
(( leftover > 0 )) && say "   stopped $leftover test jobs left by an earlier run"
stray_probes | while read -r line; do say "   still running from before: $line"; done
sleep 11   # one launchd restart interval: anything still respawning shows now
[[ -n "$(stray_probes)" ]] \
    && say "   old test downloads still respawn: restart the VM once, or the watch-week check reads them"
sleep 1
LOCAL_PORT="$(cat "$PORT_FILE")"
[[ -n "$LOCAL_PORT" ]] || { echo "the localhost test server did not start" >&2; exit 2; }

say "== 0. before: macOS $(sw_vers -productVersion), phase=$(field phase)"
expect "public internet reachable before the test" public_ip
expect "localhost server reachable before the test" localhost_up

say "== 0b. Terminal learned as an app you use"
# Learning needs input in Terminal after the menu app opens (Control.swift,
# learnAfterSeconds). An uninstall forgets learned apps on purpose, so after
# vm-upgrade-and-prove.sh it has to happen again: without it, every "work
# you started" check below fails for that reason, not a real one.
say "   move the mouse or type in this Terminal window now"
for _ in $(seq 1 90); do grep -q com.apple.Terminal "$KNOWN" 2>/dev/null && break; sleep 1; done
if grep -q com.apple.Terminal "$KNOWN" 2>/dev/null; then
    pass "Terminal is an app you use"
    printf '\a'
    say "   >>> keep using the VM now and then: 5 idle minutes and you count as away <<<"
else
    fail "Terminal is an app you use (no input in Terminal after the menu app opened?)"
    say_idle
fi

say "== 1. quick pause"
"$CTL" pause on --commit >/dev/null
took="$(wait_for phase quick_pause)" && pass "pause confirmed in ${took}s" || fail "pause confirmed within 10 s"
refuse "public internet by address is blocked" public_ip
refuse "public internet by name is blocked" public_name
expect "localhost server still reachable (the no-state fix)" localhost_up
expect "local network gateway still answers" lan_up
expect "the Mac kept its address" has_address
"$CTL" pause off --commit >/dev/null
expect "resume confirmed" wait_for phase available
back_online "public internet reachable again"

say "== 2. timed pause, $TIMED_SECONDS s"
"$CTL" pause on 1 --commit >/dev/null
ends=$(( $(date +%s) + TIMED_SECONDS ))
expect "timed pause confirmed" wait_for phase quick_pause
if wait_for phase available $((TIMED_SECONDS + 15)) >/dev/null; then
    late=$(( $(date +%s) - ends ))
    (( late <= 2 )) && pass "ended ${late}s after its deadline" || fail "ended ${late}s after its deadline"
else
    fail "timed pause did not end"
fi

say "== 3. the gate, while you are here"
"$CTL" gate on --commit >/dev/null
expect "gate rules loaded" wait_for phase gate 15
expect "open while present" wait_for gate.open true 5
expect "public internet reachable while present (no first-click delay)" public_ip
expect "localhost reachable with the gate on" localhost_up

say "== 4. level 3: away"
"$CTL" gate away 5 --commit >/dev/null
expect "closed once away" wait_for gate.open false 10
expect "localhost still reachable while away" localhost_up
start=$SECONDS
if curl -s --max-time 15 -o /dev/null "$PROBE_URL"; then
    pass "a download you started from Terminal still connects while away ($((SECONDS - start)) s)"
else
    fail "a download you started from Terminal still connects while away"
fi
# The same download, started by launchd rather than by you: how a
# LaunchAgent — the usual malware foothold — would run it.
refuse "the same download from a launchd job is refused" \
    launchd_connects /usr/bin/curl -s --max-time 12 -o /dev/null "$PROBE_URL"
# G14: Apple's network is a gate decision now, for macOS's own services
# only. Before 2026-12-15 pf passed 17.0.0.0/8 for every program.
refuse "Apple's network is closed to a launchd job's curl (G14)" \
    launchd_connects /usr/bin/curl -s --max-time 12 -o /dev/null http://17.253.144.10
expect "the daemon logged an opening" grep -q "GATE  away: opened" /var/log/tidegate.log
expect "the daemon logged a refusal" grep -q "GATE  away: refused" /var/log/tidegate.log

say "== 5. back"
"$CTL" gate away 0 --commit >/dev/null
expect "open again when you are back" wait_for gate.open true 10
back_online "public internet reachable again"

say "== 6. the daily report (docs/08 §13)"
# The daemon saves the day every 60 s, and counts a drop as refused only
# after its 10 s wait, so wait for both curl and a refusal to land: stopping
# at the first sight of curl read a save from before the refusals (run 4).
TODAY="$(date +%Y-%m-%d)"
REPORT="$(dirname "$LOG")/report-$TODAY.txt"
REFUSED='Outbound: [0-9]+ allowed, [1-9][0-9]* refused'
for _ in $(seq 1 18); do
    "$CTL" report technical "$TODAY" >"$REPORT" 2>/dev/null \
        && grep -Eq '["“]curl["”]' "$REPORT" && grep -Eq "$REFUSED" "$REPORT" && break
    sleep 5
done
# Quoted either way: the report uses “curly” quotes since 2026-12-15.
expect "the report names curl as a program that connected" grep -Eq '["“]curl["”]' "$REPORT"
expect "the report counts refused connections" grep -Eq "$REFUSED" "$REPORT"
expect "the report says what it cannot see" grep -q "NOT SEEN:" "$REPORT"
# The job runs `sh -c`, so launchd is the shell's parent, not curl's.
expect "the report says a launchd job ran curl (A9)" grep -Eq 'run by: .*launchd' "$REPORT"
say "   technical report saved: $REPORT"
# Every connection's label as recorded: evidence for docs/09 A10.
"$CTL" report json "$TODAY" > "${REPORT%.txt}.json" 2>/dev/null && chmod 644 "${REPORT%.txt}.json"
# A10: curl tries IPv4 and IPv6 at once and uses one. The gate opened both,
# so the unused one must not be recorded as your download refused while away.
# Entry keys: "outbound 0|1 <program> you|background <transport> ... away|here".
refuse "no download you started is recorded as refused while away (A10)" \
    grep -Eq '"outbound 0 [^"]*curl[^"]* you [^"]* away"' "/var/db/tidegate/traffic/$TODAY.json"

say "== 7. Stopped recently and the watch week (docs/08 §6.7)"
expect "Stopped recently lists the launchd job's curl as stopped" \
    test "$(stopped_field curl wouldHave)" == false
expect "curl, a tool built into macOS, is not offered Allow" \
    test "$(stopped_field curl allowable)" == false
# A11: the two launchd curls above make five connections (example.com has
# two IPv4 and two IPv6 addresses, and curl tries each; Apple's address
# once), and the report agrees: "5 servers" (VM run 10). Counting retries
# made it about three times that: the menu said 106 where the report said 37.
tries="$(stopped_field curl count)"
(( ${tries:-99} <= 6 )) && pass "Stopped recently counts connections, not retries ($tries, A11)" \
    || fail "Stopped recently counts connections, not retries (${tries:-none}, A11)"
"$CTL" gate watch 10 --commit >/dev/null
"$CTL" gate away 5 --commit >/dev/null
sleep 3
expect "open while away in the watch week" wait_for gate.open true 10
# perl, not curl: curl is already listed as really stopped (above), and a
# real refusal outranks a watch note. It holds the connection 3 s: the
# owner is looked up once a second, and one that has already closed cannot
# be named (run 4; docs/09 W3). Kept in $s: an unkept socket closes at once
# (run 6).
[[ "$(launchd_fetch /usr/bin/perl -MIO::Socket::INET -e "'my \$s = IO::Socket::INET->new(PeerAddr=>\"example.com:80\",Timeout=>8) or exit 1; sleep 3'")" == ok ]] \
    && pass "a launchd job's connection goes through while watching" \
    || { fail "a launchd job's connection goes through while watching"
         say "   job printed: '$(cat /var/tmp/tidegate-last-job.out 2>/dev/null)'"
         say "   open table: $(pf_table tidegate_open | tr -s ' \n' ' ')"
         /usr/bin/perl -MIO::Socket::INET -e 'exit !IO::Socket::INET->new(PeerAddr=>"example.com:80",Timeout=>8)' \
             && say "   the same connection run directly, not by launchd: connects" \
             || say "   the same connection run directly, not by launchd: fails too"; }
noted=no
for _ in $(seq 1 10); do [[ "$(stopped_field perl wouldHave)" == true ]] && { noted=yes; break; }; sleep 1; done
[[ "$noted" == yes ]] && pass "and it is listed as would-have-stopped" \
    || { fail "and it is listed as would-have-stopped"
         # No trace line at all: the passed connection never reached judging.
         say "   the watch's judging: $(since_start | grep 'ATTRIB watch' | tail -n 6 | cut -c 23- | tr '\n' '|')"
         say "   Stopped recently: $(grep -E '"(name|wouldHave)"' "$STOPPED" 2>/dev/null | tr -s ' \n' ' ')"; }
"$CTL" gate watch 0 --commit >/dev/null
expect "closed again once the watch ends, still away" wait_for gate.open false 10
"$CTL" gate away 0 --commit >/dev/null
wait_for gate.open true 10 >/dev/null || fail "open again when you are back"

say "== 8. remote access and the lease's DHCP server (docs/08 §6.6)"
"$CTL" gate remote on --commit >/dev/null
sleep 4
expect "remote access on fills its table" test -n "$(pf_table tidegate_remote)"
"$CTL" gate remote off --commit >/dev/null
sleep 4
expect "remote access off empties it" test -z "$(pf_table tidegate_remote)"
server="$(ipconfig getoption en0 server_identifier)"
pf_table tidegate_dhcp | grep -qF "$server" \
    && pass "the lease's DHCP server ($server) is in its table" \
    || fail "the lease's DHCP server (${server:-none}) is in its table"
expect "the Mac kept its address" has_address
# G20: whether root sees the Wi-Fi name. Recorded, not judged: a VM has no Wi-Fi.
say "   gate status: $("$CTL" gate status 2>&1 | grep 'this network')"
# G2: the line above is this script's own reading. Whether the service, a
# launchd daemon, reads the router's address too shows in its status once
# this network is trusted: it can only match a network it can identify.
"$CTL" gate trust --commit >/dev/null
expect "the service recognises a trusted network (G2: it reads the router)" \
    wait_for gate.trustedNetwork true 40
"$CTL" gate untrust --commit >/dev/null
expect "and stops trusting it once untrusted" wait_for gate.trustedNetwork false 40

say "== 9. Strict (docs/08 §6.5): closed while you are here too"
"$CTL" gate strict on --commit >/dev/null
expect "closed while present in Strict" wait_for gate.open false 10
start=$SECONDS
if curl -s --max-time 15 -o /dev/null "$PROBE_URL"; then
    pass "a download from Terminal connects in Strict (first connection took $((SECONDS - start)) s, docs/09 S1)"
else
    fail "a download from Terminal connects in Strict"
fi
refuse "the same download from a launchd job is refused in Strict" \
    launchd_connects /usr/bin/curl -s --max-time 12 -o /dev/null "$PROBE_URL"
"$CTL" gate strict off --commit >/dev/null
wait_for gate.open true 10 >/dev/null && pass "open again with Strict off" \
    || { fail "open again with Strict off"; say_idle; }

say "== 10. a replaced anchor is noticed and restored (docs/09 E4)"
# First the false alarm E4 could raise: pf printing our rules differently
# from how we normalise them would read as "replaced" on every tick.
anchor_replaced() { since_start | grep -q "held rules other than"; }
refuse "no false 'replaced' alarm before anything was changed (pf -sr vs -nv)" anchor_replaced
tick_before="$(field updatedAt)"
# What a tamperer would load. Its outcome is printed: in run 4 nothing was
# noticed, and whether the swap even happened was not recorded.
swap_error="$(echo "pass out quick all" | pfctl -a tidegate -f - 2>&1)" \
    && swapped="$(pfctl -a tidegate -sr 2>/dev/null | tr '\n' ' ')" \
    || say "   the swap itself failed: $swap_error"
say "   anchor right after the swap: ${swapped:-?}"
noticed=no
for _ in $(seq 1 45); do anchor_replaced && { noticed=yes; break; }; sleep 1; done
if [[ $noticed == yes ]]; then
    pass "the swapped anchor is recorded within a tick"
else
    fail "the swapped anchor is recorded within a tick"
    say "   status written at $tick_before, then at $(field updatedAt) (unchanged: no tick ran)"
    say "   ledger's last lines: $(tail -n 3 /var/db/tidegate/audit.jsonl 2>/dev/null | tr '\n' ' ')"
fi
our_rules_loaded() { pfctl -a tidegate -sr 2>/dev/null | grep -q "<tidegate_open>"; }
expect "and our rules are back" our_rules_loaded

say "== 11. selftest while the daemon runs (docs/09 E3)"
# Three runs at whatever point of the daemon's 30 s cycle they land: before
# the lease, a tick during the test lifted its block (false NOT ENFORCED).
# In the watch week, so the gate is open whether or not anyone has touched
# the VM lately: closed, every run said "already offline" (run 6).
"$CTL" gate watch 10 --commit >/dev/null
wait_for gate.open true 10 >/dev/null || { say "   the gate did not open for the selftest"; say_idle; }
for run in 1 2 3; do
    if output="$("$CTL" selftest --client this-mac --policy /etc/tidegate/policy.json --commit 2>&1)"; then
        pass "selftest $run proven with the daemon running"
    else
        fail "selftest $run proven with the daemon running"
        printf '%s\n' "$output" | grep -E '^(before|during|after|  +another|  +connection|[A-Z_]+:)' \
            | while read -r line; do say "   $line"; done
    fi
    sleep $(( RANDOM % 20 ))
done
"$CTL" gate watch 0 --commit >/dev/null

# Readable copies: the originals are root's, and these go back to the host.
cp /var/log/tidegate-setup.log /var/log/tidegate.log "$(dirname "$LOG")/" 2>/dev/null \
    && chmod 644 "$(dirname "$LOG")"/tidegate*.log "$LOG" "$REPORT" 2>/dev/null \
    || say "   could not copy the service logs beside $LOG"
say "== $([[ $FAILED -eq 0 ]] && echo "PROVEN" || echo "$FAILED FAILED"). Log: $LOG"
exit $(( FAILED > 0 ))
