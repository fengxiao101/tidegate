#!/bin/sh
# demo-stop.command — removes the demo's hidden helper (see demo.command).
LABEL=app.tidegate.demo.hidden-helper
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Library/Application Support/Tidegate Demo"
echo "The hidden helper is gone."
