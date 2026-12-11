#!/bin/sh
# Run this ON A BLOCKED DEVICE, not on the Tidegate box.
#
# This is the only thing that proves enforcement works. The box can confirm it
# loaded the rules it meant to (`tidegate doctor`), but the box is not the
# client — whether the phone or laptop can still reach the internet is a
# question only the phone or laptop can answer.
#
# Usage:  sh verify-from-client.sh <box-ip>
#
# Expected while that device is blocked:
#   direct IP      unreachable   <- proves it is not merely DNS filtering
#   DNS name       unreachable
#   the box itself reachable     <- the status page must stay up
#
# A "reachable" in either of the first two means the block is NOT working,
# whatever the box's own rules claim.

# No default: guessing wrong makes a working box look like it over-blocks.
BOX="${1:?usage: sh verify-from-client.sh <box-ip>, e.g. 192.168.1.1}"
TIMEOUT=5

probe() {
    label="$1"
    target="$2"
    if curl -s -o /dev/null -m "$TIMEOUT" "$target" 2>/dev/null; then
        printf '  %-28s REACHABLE\n' "$label"
        return 0
    fi
    printf '  %-28s unreachable\n' "$label"
    return 1
}

echo "Probing from this device (box assumed at $BOX)"
echo

# A raw IP with no DNS involved. If this succeeds while blocked, the firewall
# is not matching this device at all — most often because its MAC changed.
probe "1.1.1.1 (raw IP)" "https://1.1.1.1"
RAW=$?

probe "example.com (via DNS)" "https://example.com"
NAME=$?

# Not the same question as the two above, so not the same probe. "I cannot
# reach the status page" has two very different causes — the firewall is
# eating input traffic (a real defect), or nothing is serving the page (run
# `tidegate serve`). curl's exit code tells them apart: 7 is a refused
# connection, which means the box answered and only the service is missing;
# 28 is a timeout, which is what a DROP looks like. Conflating them sends you
# looking for a firewall bug that isn't there — it did exactly that once.
printf '  %-28s ' "status page on the box"
curl -s -o /dev/null -m "$TIMEOUT" "http://$BOX:8777/status.json" 2>/dev/null
case $? in
    0)  echo "REACHABLE";          BOXOK=0 ;;
    7)  echo "refused";            BOXOK=7 ;;
    *)  echo "unreachable";        BOXOK=1 ;;
esac

echo
if [ "$RAW" -eq 0 ] || [ "$NAME" -eq 0 ]; then
    echo "NOT BLOCKED. This device still has internet access."
    echo "On the box, run:  tidegate doctor"
    echo "If doctor passes, the rules are loaded but not matching this device."
    echo "Check its MAC: iOS rotates its Wi-Fi MAC per network, so give the"
    echo "device a static DHCP lease and add \"ip\" alongside \"mac\" in the policy."
    exit 1
fi

if [ "$BOXOK" -eq 7 ]; then
    echo "Blocked, and the box answered - but nothing is serving the status"
    echo "page. Not a firewall problem: the rules are filtering forward only,"
    echo "exactly as they should. Start the page on the box:"
    echo "  tidegate serve     (or \`tidegate run\`, which serves it too)"
    exit 3
fi

if [ "$BOXOK" -ne 0 ]; then
    echo "Blocked, but the box did not answer at all - the probe timed out."
    echo "That is over-blocking: you cannot see state or request an unlock."
    echo "The rules should only filter the forward hook, never input. Check"
    echo "for an input-hook chain:  nft list ruleset | grep -A5 'hook input'"
    exit 2
fi

echo "Blocked correctly, and the status page is still reachable."
