#!/bin/bash
# Prove the box's installer, service and uninstaller on BOTH its platforms:
# OpenWrt (procd) and Debian / Raspberry Pi OS (systemd), each booted with its
# real init as PID 1 in a container.
#
#   box/ops/verify-install.sh            # both, about 3 minutes
#   box/ops/verify-install.sh openwrt    # or just one
#
# For each platform: the dry run changes nothing; the install starts a
# service that enforces; a damaged policy plus a reboot still leaves the block
# in force (the box falls back to its last good policy); the uninstaller
# refuses while a block is in force, records a forced removal, and leaves
# nothing behind but the policy and the ledger.
#
# Safe on the Mac: --privileged reaches only the Linux VM inside colima, and
# each container is removed on exit. Needs `colima start` (box/README).
# WATCH OUT: on a Linux host --privileged is the real host (systemd's test
# also mounts its cgroups). Run it in a VM or CI there, not on your desktop.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$(cd "$HERE/.." && pwd)"
if [ $# -gt 0 ]; then PLATFORMS=("$@"); else PLATFORMS=(openwrt systemd); fi
NAME=gk-verify-install

# On failure, the service's own log comes too: CI keeps only this output.
die() {
    printf '  FAILED: %s\n' "$1" >&2
    [ -n "${LOGS:-}" ] && docker exec "$NAME" sh -c "$LOGS | tail -n 40" >&2 2>/dev/null
    docker rm -f "$NAME" >/dev/null 2>&1; exit 1
}
say() { printf '\n== %s\n' "$1"; }
ok() { printf '  ok: %s\n' "$1"; }
# The command's own exit status, not the filter's: `grep -v` exits 1 when it
# has nothing to print, which under pipefail made every silent success fail.
in_box() {
    local out status
    out=$(docker exec "$NAME" sh -c "$1" 2>&1); status=$?
    printf '%s\n' "$out" | grep -v '^WARNING: The requested image' || true
    return $status
}
trap 'docker rm -f "$NAME" >/dev/null 2>&1' EXIT

# Polls rather than sleeping a fixed time: an init on a busy CI runner can
# take several times as long as on a laptop. A fixed 14 s after the reboot
# failed there while the service was only slow, not broken.
within() {  # within SECONDS command [args...]
    local deadline=$((SECONDS + $1)); shift
    until "$@" >/dev/null 2>&1; do
        [ "$SECONDS" -ge "$deadline" ] && return 1
        sleep 1
    done
}
BLOCKING='nft list table inet tidegate | grep -q " drop"'

# Both, in either order: docker exec forwards stdout and stderr separately, so
# the refusal (stderr) can arrive after "exit=1" (stdout). An ordered pattern
# failed intermittently while the uninstaller was doing exactly the right thing.
refused() {
    case "$1" in *REFUSING*) ;; *) return 1 ;; esac
    case "$1" in *exit=1*) return 0 ;; *) return 1 ;; esac
}

POLICY='{"version": 1, "timezone": "UTC",
 "clients": {"phone": {"label": "Phone", "mac": "02:42:ac:1f:00:0a"}},
 "windows": [{"name": "all day", "mode": "block_all", "days": ["everyday"],
              "start": "00:00", "end": "24:00"}]}'

for platform in "${PLATFORMS[@]}"; do
    case "$platform" in
        openwrt)
            IMAGE=tidegate-openwrt:local; FILE=openwrt-test.Dockerfile
            RUN=(--privileged "$IMAGE" /sbin/init)
            BOOTED='ubus call service list >/dev/null'
            RUNNING='ubus call service list "{\"name\":\"tidegate\"}" | grep -q "\"running\": true"'
            LOGS='logread' ;;
        systemd)
            IMAGE=tidegate-systemd:local; FILE=systemd-test.Dockerfile
            RUN=(--privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw
                 --tmpfs /run --tmpfs /run/lock "$IMAGE")
            # "starting" until boot finishes; "degraded" only means some
            # unrelated unit failed in the container.
            BOOTED='systemctl is-system-running | grep -qE "running|degraded"'
            RUNNING='systemctl is-active --quiet tidegate'
            LOGS='journalctl -u tidegate --no-pager' ;;
        *) echo "unknown platform: $platform (openwrt or systemd)" >&2; exit 2 ;;
    esac

    say "$platform: booting its real init"
    docker image inspect "$IMAGE" >/dev/null 2>&1 \
        || docker build -q -f "$HERE/$FILE" -t "$IMAGE" "$SRC" >/dev/null \
        || die "could not build $IMAGE"
    docker rm -f "$NAME" >/dev/null 2>&1
    docker run -d --name "$NAME" "${RUN[@]}" >/dev/null 2>&1 || die "could not start $IMAGE"
    within 90 in_box "$BOOTED" || die "$platform's init did not finish booting"
    docker cp "$SRC" "$NAME":/root/tidegate >/dev/null || die "could not copy the package in"
    printf '%s\n' "$POLICY" | docker exec -i "$NAME" sh -c 'cat > /root/policy.json'

    out=$(in_box "sh /root/tidegate/ops/install.sh --policy /root/policy.json")
    case "$out" in *"DRY RUN"*) ;; *) die "dry run did not say so: $out" ;; esac
    case "$out" in *"RECOVERY"*"nft delete table"*) ;; *) die "the dry run gave no way back: $out" ;; esac
    in_box '[ ! -e /opt/tidegate ] && [ ! -e /etc/tidegate ]' >/dev/null \
        || die "the dry run changed something"
    ok "the dry run changed nothing"

    out=$(in_box "sh /root/tidegate/ops/install.sh --policy /root/policy.json --commit")
    case "$out" in *"the service is running"*) ;; *) die "install: $out" ;; esac
    within 30 in_box "$BLOCKING" || die "no block after install"
    in_box '[ -f /etc/tidegate/policy.last-good.json ]' >/dev/null || die "no last-good copy"
    if [ "$platform" = openwrt ]; then
        # sysupgrade keeps only what keep.d lists; the ledger must be in it.
        in_box 'grep -qx /etc/tidegate/ /lib/upgrade/keep.d/tidegate' >/dev/null \
            || die "an OpenWrt upgrade would erase the ledger: /etc/tidegate is not in keep.d"
    fi
    # The documented commands must work as written after an install.
    in_box 'tidegate validate && tidegate unlock status' >/dev/null \
        || die "the tidegate command does not work after installing"
    # Run as root from a directory holding someone else's tidegate/ package:
    # the installed command must not import it.
    out=$(in_box 'mkdir -p /tmp/plant/tidegate && cd /tmp/plant &&
                  echo "print(\"PLANTED\")" > tidegate/__main__.py &&
                  touch tidegate/__init__.py && tidegate validate' 2>&1)
    case "$out" in *PLANTED*) die "the tidegate command ran code from the current directory" ;; esac
    ok "installed; the service runs and the block is in force"

    # An upgrade over a policy this version refuses (an older one accepted
    # unknown keys). The installer must stop before changing anything: if it
    # went on, the daemon would find the policy and its last-good copy both
    # refused, and nothing would be enforced after the next reboot.
    in_box 'cp /etc/tidegate/policy.json /root/kept.json
            sed "s/\"version\": 1/\"version\": 1, \"lock_settings\": {}/" /root/kept.json \
                > /etc/tidegate/policy.json
            cp /etc/tidegate/policy.json /etc/tidegate/policy.last-good.json' >/dev/null
    out=$(in_box "sh /root/tidegate/ops/install.sh --commit" 2>&1) \
        && die "a code-only upgrade over a refused policy went ahead: $out"
    case "$out" in *"does not validate with this version"*) ;; *) die "upgrade refusal unclear: $out" ;; esac
    in_box "$RUNNING" >/dev/null || die "the refused upgrade stopped the service"
    in_box 'cp /root/kept.json /etc/tidegate/policy.json
            cp /root/kept.json /etc/tidegate/policy.last-good.json' >/dev/null
    ok "an upgrade over a policy this version refuses stops before changing anything"

    # During the all-day block: a tightening (a longer unlock delay) goes
    # through without --force; a loosening (no windows) is refused, saying how.
    in_box 'python3 -c "import json
p = json.load(open(\"/etc/tidegate/policy.json\"))
json.dump({**p, \"lock\": {\"unlock_delay_minutes\": 60}}, open(\"/root/tighter.json\", \"w\"))
json.dump({**p, \"windows\": []}, open(\"/root/looser.json\", \"w\"))"' >/dev/null
    out=$(in_box "sh /root/tidegate/ops/install.sh --policy /root/tighter.json --commit; echo exit=\$?")
    case "$out" in *"at least as strict everywhere"*) ;; *) die "a tightening during a block did not go through: $out" ;; esac
    case "$out" in *FORCED*|*REFUSING*) die "a tightening needed --force: $out" ;; esac
    out=$(in_box "sh /root/tidegate/ops/install.sh --policy /root/looser.json --commit; echo exit=\$?")
    refused "$out" || die "a loosening during a block was not refused: $out"
    case "$out" in *"allow at"*) ;; *) die "the refusal did not say how it loosens: $out" ;; esac
    ok "during a block, a tightening goes through and a loosening is refused"

    # One flipped bit in the installed policy, then a reboot: nftables starts
    # empty, so anything enforced afterwards was put there by the service.
    in_box "python3 -c \"p='/etc/tidegate/policy.json'; d=bytearray(open(p,'rb').read()); d[d.index(b'Phone')]^=0x80; open(p,'wb').write(d)\""
    docker restart "$NAME" >/dev/null
    within 90 in_box "$RUNNING" || die "after a reboot with a damaged policy the service is not running"
    within 30 in_box "$BLOCKING" || die "after a reboot with a damaged policy NOTHING is enforced"
    in_box "$LOGS | grep -q 'POLICY UNUSABLE'" >/dev/null || die "the fallback was not logged"
    ok "damaged policy + reboot: still blocked, from the last good copy, and it says so"
    printf '%s\n' "$POLICY" | docker exec -i "$NAME" sh -c 'cat > /etc/tidegate/policy.json'

    out=$(in_box "sh /root/tidegate/ops/uninstall.sh --commit; echo exit=\$?")
    refused "$out" || die "uninstall during a block was not refused: $out"
    # Delete the table first, then uninstall before the daemon's next tick
    # restores it: the gate used to look only at the table, and went ahead.
    out=$(in_box "nft delete table inet tidegate; sh /root/tidegate/ops/uninstall.sh --commit; echo exit=\$?")
    refused "$out" || die "uninstall after deleting the table was not refused: $out"
    ok "uninstall is refused during a block, even with the table deleted first"

    in_box "sh /root/tidegate/ops/uninstall.sh --commit --force" >/dev/null
    in_box "! ($RUNNING)" >/dev/null || die "the service still runs after uninstall"
    in_box '! nft list table inet tidegate' >/dev/null || die "the table is still loaded"
    in_box '[ ! -e /opt/tidegate ]' >/dev/null || die "/opt/tidegate is still there"
    in_box '! command -v tidegate' >/dev/null || die "the tidegate command is still there"
    in_box 'grep -q "\"by\": \"uninstall\"" /etc/tidegate/audit.jsonl' >/dev/null \
        || die "the forced removal is not in the ledger"
    in_box '[ -f /etc/tidegate/policy.json ]' >/dev/null || die "the policy should have been kept"
    ok "forced uninstall: recorded, and nothing left but the policy and ledger"
    docker rm -f "$NAME" >/dev/null 2>&1
done

printf '\nPROVEN on %s: install, enforce, survive a damaged policy and a reboot,\n' "${PLATFORMS[*]}"
printf 'refuse to uninstall during a block, and remove cleanly when forced.\n'
