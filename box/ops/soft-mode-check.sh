#!/bin/sh
# Does soft mode actually reach the resolver? Run INSIDE the box container.
#
# Called by ops/verify-in-containers.sh. A separate file because it needs a
# real dnsmasq and a stand-in init script, and writing that through two
# layers of shell quoting was how it first went wrong.
#
# This is the check that was missing longest. Soft mode wrote its blocklist,
# reported success, and changed nothing: the reload ladder ended in
# `killall -HUP dnsmasq`, and dnsmasq's man page says plainly that SIGHUP does
# not re-read the configuration file (docs/01 §6). Only a real
# resolver catches that — every unit test substitutes a fake.
set -eu

say() { printf '  %s\n' "$1"; }
die() { printf '  FAILED: %s\n' "$1" >&2; exit 1; }

command -v dnsmasq >/dev/null || apk add --no-cache dnsmasq >/dev/null 2>&1 \
    || die "could not install dnsmasq"

# Port 5353 so this never contends with anything the host resolves on 53.
cat > /etc/dnsmasq.conf <<'CONF'
port=5353
no-resolv
server=1.1.1.1
conf-dir=/etc/dnsmasq.d/,*.conf
CONF

mkdir -p /etc/dnsmasq.d /etc/init.d

# Stands in for OpenWrt's or Debian's init script, which Alpine has not got.
# This is the rung the ladder tries first on a real box. The -f pattern is
# anchored so it cannot match THIS script, which is itself named dnsmasq —
# an unanchored `pkill dnsmasq` kills the init script mid-restart.
cat > /etc/init.d/dnsmasq <<'INIT'
#!/bin/sh
case "$1" in
  restart) pkill -f '^/usr/sbin/dnsmasq' || true
           sleep 1
           /usr/sbin/dnsmasq
           exit $? ;;
  *) exit 1 ;;
esac
INIT
chmod +x /etc/init.d/dnsmasq

resolves() { nslookup -port=5353 "$1" 127.0.0.1 2>&1 | grep -q '^Address'; }
refused()  { nslookup -port=5353 "$1" 127.0.0.1 2>&1 | grep -q 'NXDOMAIN'; }

rm -f /etc/dnsmasq.d/tidegate-blocklist.conf
/etc/init.d/dnsmasq restart >/dev/null 2>&1 || die "could not start dnsmasq"
sleep 1

# The control. "NXDOMAIN afterwards" proves nothing unless the name resolved
# first — a resolver with no upstream looks exactly like a working sinkhole.
resolves reddit.com || die "reddit.com does not resolve with no blocklist at
    all, so the checks below would be meaningless. Does this VM have DNS?"
say "resolves before the block — a sinkhole now means something"

cat > /tmp/soft-policy.json <<'POLICY'
{
  "version": 1,
  "timezone": "UTC",
  "clients": {"client": {"label": "TestClient", "mac": "02:42:ac:1e:00:0a"}},
  "windows": [{"name": "always", "mode": "soft", "days": ["everyday"],
               "start": "00:00", "end": "24:00"}],
  "blocked_domains": ["reddit.com"]
}
POLICY

output=$(python3 -m tidegate --policy /tmp/soft-policy.json \
    --lock-store /tmp/soft-lock.json --audit-log /tmp/soft-audit.jsonl \
    apply --commit 2>&1) || die "apply failed: $output"

# A warning here is the honest version of the old silent failure — and still
# means soft mode is not in effect.
case "$output" in
    *"not in effect"*) die "the apply reported the blocklist is not in effect:
    $output" ;;
esac

refused reddit.com || die "the blocklist was written but reddit.com still
    resolves. The reload mechanism is not re-reading config — docs/01 §6."
# One address= line is meant to cover subdomains; that is the entire reason
# the hosts-file mechanisms were rejected, so it gets asserted rather than
# assumed.
refused www.reddit.com || die "reddit.com is sinkholed but www.reddit.com is
    not, so address=/domain/ is not covering subdomains as assumed."
resolves example.org || die "example.org stopped resolving too — this is
    breaking DNS generally rather than filtering the named domains."
say "reddit.com and www.reddit.com NXDOMAIN, example.org unaffected"
