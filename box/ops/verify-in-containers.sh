#!/bin/bash
# Prove Layer 0 blocks packets, without a Raspberry Pi.
#
# Two containers on one network: a "box" with IP forwarding, and a "client"
# whose default route points at it. The client's MAC and IP are fixed, so a
# policy can name it the way a real policy names a phone. That makes this the
# Layer 0 equivalent of the Mac's `tidegatectl selftest` — the only thing
# that answers "do packets actually stop?", as opposed to "did we load the
# rules we meant to", which is `tidegate doctor`.
#
#   box/ops/verify-in-containers.sh
#
# Needs a container runtime: `brew install colima docker` then
# `colima start --cpu 2 --memory 2 --vm-type=vz`.
#
# SAFE on the host. Each container has its own network namespace, so the
# ruleset is loaded there and cannot touch your machine or the Linux VM. The
# only host-visible changes are a docker network and two containers, both
# removed on exit even if this script fails.
#
# WHY THE CONTROL PROBE IS NOT OPTIONAL: "the client could not reach the
# internet" proves nothing on its own — a broken route looks identical to a
# working block. So this fails loudly if the client cannot reach the internet
# BEFORE the block is applied.
set -uo pipefail

IMAGE=tidegate-nft:local
NET=gk-verify-net
BOX=gk-verify-box
CLIENT=gk-verify-client
SUBNET=172.30.0.0/24
BOX_IP=172.30.0.2
CLIENT_IP=172.30.0.10
# Locally administered, so it cannot collide with a real NIC.
CLIENT_MAC=02:42:ac:1e:00:0a

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"

cleanup() {
    docker rm -f "$BOX" "$CLIENT" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
}
trap cleanup EXIT

say() { printf '\n== %s\n' "$1"; }
die() { printf '\nFAILED: %s\n' "$1" >&2; exit 1; }
# Polls rather than sleeping a fixed time: a busy CI runner can take several
# times as long as a laptop, and a fixed sleep there fails a working box.
within() {  # within SECONDS command [args...]
    local deadline=$((SECONDS + $1)); shift
    until "$@" >/dev/null 2>&1; do
        [ "$SECONDS" -ge "$deadline" ] && return 1
        sleep 1
    done
}
client_blocked() { ! docker exec "$CLIENT" curl -s -o /dev/null -m 3 http://1.1.1.1/; }

command -v docker >/dev/null || die "no docker. See the header of this script."
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
    say "building $IMAGE (once)"
    docker build -q -f "$HERE/nft-check.Dockerfile" -t "$IMAGE" "$HERE/.." >/dev/null \
        || die "could not build $IMAGE"
}

cleanup
say "standing up a box and a client"
docker network create --subnet "$SUBNET" "$NET" >/dev/null || die "could not create $NET.
       Most likely another docker network already holds $SUBNET — this script
       pins the subnet so a policy can name the client's IP. Find it with
       \`docker network ls\` and \`docker network inspect\`, then remove it."
docker run -d --name "$BOX" --network "$NET" --ip "$BOX_IP" \
    --cap-add=NET_ADMIN --sysctl net.ipv4.ip_forward=1 \
    -v "$REPO/box:/opt/gk:ro" -w /opt/gk \
    "$IMAGE" sleep infinity >/dev/null || die "could not start $BOX"
docker run -d --name "$CLIENT" --network "$NET" --ip "$CLIENT_IP" \
    --mac-address "$CLIENT_MAC" --cap-add=NET_ADMIN \
    -v "$REPO/box/ops:/opt/ops:ro" \
    "$IMAGE" sleep infinity >/dev/null || die "could not start $CLIENT"

# A real router already does NAT; tidegate only ever adds its filter table.
# Doing it here keeps the test faithful instead of making tidegate
# responsible for something it does not own in deployment.
docker exec "$BOX" sh -c '
    nft add table ip nat
    nft add chain ip nat post "{ type nat hook postrouting priority srcnat; policy accept; }"
    nft add rule ip nat post oifname eth0 masquerade' >/dev/null \
    || die "could not set up NAT on the box"

docker exec "$CLIENT" sh -c "
    ip route del default
    ip route add default via $BOX_IP" >/dev/null || die "could not route the client"

say "CONTROL: the client must reach the internet BEFORE any block"
if ! docker exec "$CLIENT" curl -s -o /dev/null -m 10 http://1.1.1.1/; then
    die "the client cannot reach the internet even with nothing blocking it.
       Every result after this would be meaningless. Check that the Linux VM
       has working outbound networking (colima status)."
fi
echo "  reachable — a block now means something"

say "applying a policy that blocks this client all day"
docker exec "$BOX" sh -c "cat > /tmp/p.json <<JSON
{
  \"version\": 1,
  \"timezone\": \"UTC\",
  \"clients\": {
    \"client\": {\"label\": \"TestClient\", \"mac\": \"$CLIENT_MAC\", \"ip\": \"$CLIENT_IP\"}
  },
  \"windows\": [
    {\"name\": \"always\", \"mode\": \"block_all\", \"days\": [\"everyday\"],
     \"start\": \"00:00\", \"end\": \"24:00\"}
  ],
  \"exempt_destinations\": [\"$SUBNET\"],
  \"lock\": {\"unlock_delay_minutes\": 0, \"confirm_window_minutes\": 5,
           \"unlock_duration_minutes\": 30, \"emergency_allowance\": 2}
}
JSON"
TIDEGATE="python3 -m tidegate --policy /tmp/p.json --lock-store /tmp/lock.json --audit-log /tmp/audit.jsonl"
docker exec "$BOX" sh -c "$TIDEGATE apply --commit" || die "apply failed"
# The status page must stay up while blocked — that is how the owner sees
# state and asks for an unlock, so the test checks for it rather than
# assuming it.
docker exec -d "$BOX" sh -c "$TIDEGATE serve >/tmp/serve.log 2>&1"
within 20 docker exec "$BOX" curl -s -o /dev/null -m 2 http://127.0.0.1:8777/status.json \
    || die "the status page did not come up. See /tmp/serve.log in the box."

say "THE TEST: probing from the blocked client"
docker exec "$CLIENT" sh /opt/ops/verify-from-client.sh "$BOX_IP"
verdict=$?
[ "$verdict" -eq 0 ] || die "verify-from-client.sh exited $verdict (see its output above)"

# Proves the unlock *path* reaches the firewall, not that the wait is
# enforced: the policy above sets a 0-minute delay so this runs in seconds.
# The timing — that a wait cannot be shortened by the clock or a reboot — is
# pinned by shared/conformance/lock-cases.json in both layers, and `doctor`
# warns when a real policy sets 0.
say "and the commitment layer must be able to lift it"
docker exec "$BOX" sh -c "$TIDEGATE unlock request --commit" >/dev/null || die "unlock request failed"
docker exec "$BOX" sh -c "$TIDEGATE unlock confirm --commit" >/dev/null || die "unlock confirm failed"
docker exec "$BOX" sh -c "$TIDEGATE apply --commit" || die "apply after unlock failed"
if ! docker exec "$CLIENT" curl -s -o /dev/null -m 10 http://1.1.1.1/; then
    die "the block did not lift after a confirmed unlock. The owner would be
       stuck until the grant expired, which is a trap rather than a tool."
fi
echo "  reachable again — the unlock works end to end"

say "THE OTHER DIRECTION: does a block END by itself?"
# The worst failure in this project is not failing to block — it is failing
# to STOP. A block that outlives its window makes this a trap rather than a
# tool, and no unit test can tell you that the daemon's own loop reaches the
# firewall when the clock moves. So: a window that expires while we watch.
#
# Costs up to ~80 seconds of waiting, and runs by default anyway. An optional
# check for a trap-level property is a check nobody runs.
boundary=$(docker exec "$BOX" sh -c '
    now=$(date -u +%s)
    # The next minute boundary, unless it is too close to observe the block
    # first — policy times are HH:MM, so a minute is the finest window we can
    # express.
    end=$(( (now / 60 + 1) * 60 ))
    [ $(( end - now )) -lt 20 ] && end=$(( end + 60 ))
    printf "%s %s %s" "$(date -u -d "@$(( now - 180 ))" +%H:%M)" \
                      "$(date -u -d "@$end" +%H:%M)" "$end"')
set -- $boundary
window_start=$1 window_end=$2 end_epoch=$3

docker exec "$BOX" sh -c "cat > /tmp/boundary.json <<JSON
{
  \"version\": 1,
  \"timezone\": \"UTC\",
  \"clients\": {\"client\": {\"label\": \"TestClient\", \"mac\": \"$CLIENT_MAC\", \"ip\": \"$CLIENT_IP\"}},
  \"windows\": [{\"name\": \"ending soon\", \"mode\": \"block_all\",
     \"days\": [\"everyday\"], \"start\": \"$window_start\", \"end\": \"$window_end\"}],
  \"exempt_destinations\": [\"$SUBNET\"]
}
JSON"
docker exec "$BOX" sh -c 'pkill -f "tidegate.*run" || true; sleep 1'
docker exec -d "$BOX" sh -c 'python3 -m tidegate --policy /tmp/boundary.json \
    --lock-store /tmp/block.json --audit-log /tmp/baudit.jsonl run --tick 2 \
    >/tmp/boundary.log 2>&1'
within 20 client_blocked \
    || die "the window $window_start-$window_end should be in force, but the
       client has internet. Nothing after this would mean anything."
echo "  blocked inside the window ($window_start-$window_end UTC)"

wait_for=$(( end_epoch - $(date -u +%s) + 8 ))
[ "$wait_for" -gt 0 ] && sleep "$wait_for"
docker exec "$CLIENT" curl -s -o /dev/null -m 10 http://1.1.1.1/ \
    || die "the window ended at $window_end and the client is STILL blocked.
       That is a trap, not a tool: nobody pressed anything and the block
       should have lifted on its own. Check /tmp/boundary.log in the box."
echo "  and it lifted on its own when the window ended — nobody pressed anything"
docker exec "$BOX" sh -c 'pkill -f "tidegate.*run" || true'

say "SOFT MODE: does the DNS sinkhole actually reach the resolver?"
# Its own script, because it needs a real dnsmasq and a stand-in init script.
# This is the check that was missing longest: soft mode wrote its blocklist,
# reported success and changed nothing. See docs/01 §6.
docker exec "$BOX" sh /opt/gk/ops/soft-mode-check.sh \
    || die "soft mode does not reach the resolver (see above)"

printf '\nPROVEN: packets stop, the status page survives, an unlock lifts the\n'
printf 'block, the schedule lifts it on its own when a window ends, and soft\n'
printf 'mode really reaches the resolver.\n'
printf '\nNOT proven here: real Wi-Fi or a device rotating its MAC (nowhere yet),\n'
printf 'and installing on OpenWrt or surviving a reboot (ops/verify-install.sh).\n'
printf 'Soft mode stays defeated by DNS-over-HTTPS by design — it is\n'
printf 'convenience; the packet drop above is the enforcement.\n'
