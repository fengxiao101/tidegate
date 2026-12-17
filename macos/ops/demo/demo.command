#!/bin/sh
#
# demo.command — sets the scene for the Tidegate demo video, in the test VM.
# Double-click it in Finder: no typing, no password.
#
# Starts hidden-helper, a harmless stand-in for malware, as a background
# program (a LaunchAgent: how most Mac malware keeps itself running), and
# opens Safari so there is ordinary browsing to show. Everything else in the
# demo is done in Tidegate's menu.
#
# Undo: double-click demo-stop.command, which removes the helper.

HERE="$(cd "$(dirname "$0")" && pwd)"
LABEL=app.tidegate.demo.hidden-helper
HOME_DIR="$HOME/Library/Application Support/Tidegate Demo"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

[ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" = 1 ] \
    || { echo "The demo runs only in the test VM."; exit 2; }

mkdir -p "$HOME_DIR" "$HOME/Library/LaunchAgents"
cp "$HERE/hidden-helper" "$HOME_DIR/hidden-helper" && chmod 755 "$HOME_DIR/hidden-helper"

# StartInterval: launchd runs it every 15 s, whether or not anyone is here.
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
plutil -create xml1 "$PLIST"
plutil -insert Label -string "$LABEL" "$PLIST"
plutil -insert ProgramArguments -array "$PLIST"
plutil -insert ProgramArguments -string "$HOME_DIR/hidden-helper" -append "$PLIST"
plutil -insert StartInterval -integer 15 "$PLIST"
plutil -insert RunAtLoad -bool true "$PLIST"
launchctl bootstrap "gui/$(id -u)" "$PLIST" || { echo "could not start the helper"; exit 1; }

open -a Safari "https://www.apple.com"
echo "The hidden helper is running. Use Tidegate's menu for the rest."
