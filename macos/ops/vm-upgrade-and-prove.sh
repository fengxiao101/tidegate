#!/bin/bash
#
# vm-upgrade-and-prove.sh — one sudo for the whole VM test: put this build of
# Tidegate in the guest (replacing any older install), set it up as the menu
# app's Set Up would, open the menu app, and run vm-app-proof.sh.
#
#   sh ~/Desktop/V*/t*/go          # in the VM's Terminal, as you (vm-go.sh)
#
# That launcher copies the shared folder out, runs this with sudo, and copies
# the logs back. By hand: copy to /var/tmp/tg, then sudo this script there.
#
# The shared folder holds Tidegate.app and both scripts (docs/03 Stage 1).
# GOTCHA: copy it out first. In VirtualBuddy (2026-12-15) root cannot read
# the shared folder: sudo said "command not found" for a file `ls` showed.
# Run it from Terminal, and move the mouse there once the menu app opens:
# that input teaches the daemon Terminal is an app you use, which makes the
# proof's own downloads "work you started" (Control.swift). Typing the
# password does not count; it comes before the app is running.
#
# WATCH OUT: removes any Tidegate already installed in this VM, then cuts
# the VM's internet for a few minutes. Refuses to run on real hardware.
# Recovery: sudo /usr/local/libexec/tidegate-uninstall --commit

set -uo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

HERE="$(cd "$(dirname "$0")" && pwd)"
LOG="$HERE/vm-upgrade.log"
APP=/Applications/Tidegate.app
CTL=/usr/local/libexec/tidegatectl
UNINSTALLER=/usr/local/libexec/tidegate-uninstall

[[ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" == 1 ]] \
    || { echo "refusing: this is not a virtual machine" >&2; exit 2; }
[[ $EUID -eq 0 ]] || { echo "run it with sudo" >&2; exit 2; }
[[ -d "$HERE/Tidegate.app" && -x "$HERE/vm-app-proof.sh" ]] \
    || { echo "Tidegate.app and vm-app-proof.sh must be beside this script" >&2; exit 2; }

exec > >(tee "$LOG") 2>&1
say() { printf '%s  %s\n' "$(date -u +%T)" "$*"; }
# Keep the display awake until this script exits. A display that sleeps
# locks the VM, and a locked VM takes no input: run 4 was lost that way.
caffeinate -di -w $$ &
console_uid="$(stat -f %u /dev/console)"
# And for good, so it is still unlocked for the next run: macOS locks when
# the display sleeps or the screen saver starts. Test VM only (checked above).
pmset -a displaysleep 0 sleep 0
sudo -u "#$console_uid" defaults -currentHost write com.apple.screensaver idleTime -int 0

say "== replacing the app"
pkill -x TidegateMenuBar 2>/dev/null && sleep 1
rm -rf "$APP"
ditto "$HERE/Tidegate.app" "$APP"
codesign --verify --strict "$APP" || { say "the copied app fails its signature check"; exit 1; }

if [[ -x "$UNINSTALLER" ]]; then
    say "== removing the older install"
    # The gate and a pause are not commitments, but turn them off so the
    # uninstaller sees nothing loaded.
    "$CTL" gate off --commit >/dev/null 2>&1
    "$CTL" pause off --commit >/dev/null 2>&1
    sleep 3
    "$UNINSTALLER" --commit || { say "the old install would not uninstall; stopping"; exit 1; }
fi
# Stopped recently outlives an uninstall. A program really stopped in an
# earlier run outranks this run's watch note for it (StoppedPrograms.add),
# which failed the watch-week check in runs 4 to 8. Start each run empty.
rm -f /var/db/tidegate/stopped.json

say "== setting up this build"
# What the menu's Set Up runs (AdminCommand.setUp): pin this app's own
# requirement, from a root-only copy checked against it.
# Ad-hoc signed apps print it as a comment: "# designated => cdhash H…".
requirement="$(codesign -d -r- "$APP" 2>&1 | sed -n 's/^#* *designated => //p')"
[[ -n "$requirement" ]] || { say "could not read the app's requirement"; exit 1; }
stage="$(mktemp -d /private/tmp/tidegate-setup.XXXXXX)"
ditto "$APP" "$stage/Tidegate.app"
"$stage/Tidegate.app/Contents/Resources/ops/app-setup.sh" --requirement "$requirement" \
    || { say "setup did not prove itself and rolled back; see /var/log/tidegate-setup.log"; rm -rf "$stage"; exit 1; }
rm -rf "$stage"

say "== opening the menu app in the user's session"
launchctl asuser "$console_uid" /usr/bin/open "$APP"
# The proof waits for Terminal to be learned: an uninstall forgot it, and
# learning needs input in Terminal from now on (vm-app-proof.sh, 0b).
sleep 3

say "== the proof"
"$HERE/vm-app-proof.sh"
result=$?
say "== done (proof exit $result). Logs beside this script; to take them back, as you:"
say "   cp $HERE/*.log $HERE/*.txt $HERE/*.json <shared folder>/"
exit $result
