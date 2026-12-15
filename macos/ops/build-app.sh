#!/bin/bash
# Build a real .app bundle from the dependency-free Swift package target.
#
# This is a development build path: signed ad hoc, not for distribution.
# The result can be opened from Finder and has no Dock icon (LSUIElement);
# Tidegate lives only in the menu bar.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS="$(cd "$HERE/.." && pwd)"
APP="$MACOS/.build/Tidegate.app"

cd "$MACOS"
swift build -c release --product TidegateMenuBar
swift build -c release --product tidegatectl

install -d "$APP/Contents/MacOS"
install -d "$APP/Contents/Resources/ops"
install -m 755 ".build/release/TidegateMenuBar" "$APP/Contents/MacOS/TidegateMenuBar"
install -m 644 "App/Info.plist" "$APP/Contents/Info.plist"
install -m 755 ".build/release/tidegatectl" "$APP/Contents/Resources/tidegatectl"
install -m 644 "App/default-policy.json" "$APP/Contents/Resources/default-policy.json"
for file in app-setup.sh install.sh uninstall.sh tidegate-trial.template.sh; do
    install -m 755 "ops/$file" "$APP/Contents/Resources/ops/$file"
done
for file in tidegate.daemon.plist tidegate.watchdog.plist tidegate.trial.plist; do
    install -m 644 "ops/$file" "$APP/Contents/Resources/ops/$file"
done
plutil -lint "$APP/Contents/Info.plist" >/dev/null
# Ad-hoc ("-"): seals the bundle so macOS treats it as one app and notices if
# a file inside changes, but proves nothing about who built it. Sharing it
# with other Macs needs a Developer ID signature and notarization instead.
# --options runtime: the hardened runtime, which refuses injected code. The
# daemon accepts commands only from this exact app (Control.swift), so code
# smuggled into it must not be able to send them.
codesign --force --sign - --options runtime "$APP"
codesign --verify --strict "$APP"

echo "$APP"
