#!/bin/sh
# What install.sh and uninstall.sh share: their output helpers, the platform
# and its service commands, and the names both remove. Sourced, never run:
#
#   . "$(dirname "$0")/lib.sh"
#
# POSIX sh, because OpenWrt runs both under busybox ash. Both scripts are
# always run from the checkout (`sh ops/install.sh`), so this file is beside
# them; nothing copies ops/ onto the box on its own.
#
# WATCH OUT: everything here runs under the caller's `set -eu`. A function
# that may fail on purpose (service_running) must be called in a condition.

# Python 3.11+: never import from the current directory. Without this, a root
# run from someone else's directory imports any tidegate/ or argparse.py
# planted there — the keyholder's sudo, running the owner's code.
export PYTHONSAFEPATH=1

PREFIX=/opt/tidegate
# The same names as ruleset.py's FAMILY and TABLE. Written out, not asked of
# the package: the uninstaller must work when the package is already gone.
TABLE="inet tidegate"
# Soft mode's blocklist. Its name is fixed (dns.py); where it lands is not:
# /etc/dnsmasq.d on Debian, the dnsmasq instance's conf-dir in /tmp on
# OpenWrt (docs/01 §8). Unquoted where used, so the glob expands.
BLOCKLISTS="/etc/dnsmasq.d/tidegate-blocklist.conf /tmp/dnsmasq*.d/tidegate-blocklist.conf"

COMMIT=0
FORCE=0

die() { echo "error: $*" >&2; exit 2; }
say() { echo "$*"; }
step() { echo "  $*"; }
run() {
    if [ "$COMMIT" -eq 1 ]; then "$@"; else echo "  would run: $*"; fi
}
require_root_for_commit() {
    [ "$COMMIT" -eq 0 ] || [ "$(id -u)" -eq 0 ] || die "--commit needs root"
}

# Sets PLATFORM (openwrt, systemd or none) and COMMAND, where the `tidegate`
# command goes: on PATH for that platform. OpenWrt's PATH has no
# /usr/local/bin; on Debian /usr/bin belongs to the package manager.
detect_platform() {
    if [ -f /etc/openwrt_release ]; then
        PLATFORM=openwrt; COMMAND=/usr/bin/tidegate
    elif [ -d /run/systemd/system ]; then
        PLATFORM=systemd; COMMAND=/usr/local/bin/tidegate
    else
        PLATFORM=none; COMMAND=""
    fi
}

# The command that does ACTION (stop, start, enable, disable, restart) to
# the service, printed so callers can both run it and show it as advice.
service_command() {
    case "$PLATFORM" in
        openwrt) echo "/etc/init.d/tidegate $1" ;;
        *)       echo "systemctl $1 tidegate" ;;
    esac
}
restart_dnsmasq_command() {
    case "$PLATFORM" in
        openwrt) echo "/etc/init.d/dnsmasq restart" ;;
        *)       echo "systemctl restart dnsmasq" ;;
    esac
}
# Where the service's own messages go, for a human to read.
service_log_command() {
    case "$PLATFORM" in
        openwrt) echo "logread | grep tidegate | tail -20" ;;
        *)       echo "journalctl -u tidegate -n 20" ;;
    esac
}
service_running() {
    case "$PLATFORM" in
        openwrt) ubus call service list '{"name":"tidegate"}' 2>/dev/null | grep -q '"running": true' ;;
        *)       systemctl is-active --quiet tidegate ;;
    esac
}

# Half of each script's "is a block in force" gate: does the live table
# drop anything. The other half asks the code (says_blocking): `nft delete
# table` empties this one, not that one.
table_drops() { nft list table $TABLE 2>/dev/null | grep -q ' drop'; }

# Runs RUNNER... blocking. True if it says a block is in force, or could not
# tell: only its "no" (exit 1) counts as no.
says_blocking() {
    said=0
    "$@" blocking >/dev/null 2>&1 || said=$?
    [ "$said" -ne 1 ]
}
