# Making soft mode worth anything

`dns.py` writes a dnsmasq blocklist, but on its own it blocks almost nothing:
any client using DNS-over-HTTPS goes straight past it, and modern browsers do
that by default.

These rules force clients to use *our* resolver. They belong in the router's
own firewall config, not in tidegate's table — tidegate owns only
`table inet tidegate` and rewrites it on every apply, so anything added there
would be lost.

## Redirect all plaintext DNS to the box

```nft
# In the router's nat table. Clients that hardcode 8.8.8.8 get answered by us.
chain prerouting {
    type nat hook prerouting priority dstnat;
    udp dport 53 redirect to :53
    tcp dport 53 redirect to :53
}
```

## Refuse DNS-over-TLS

Port 853 has no other use, so dropping it is clean and complete.

```nft
chain forward {
    tcp dport 853 drop
    udp dport 853 drop
}
```

## DNS-over-HTTPS — the hole that stays open

DoH rides port 443 and looks like ordinary HTTPS, so there is no clean rule.
Options, all partial:

- **Blackhole known resolver IPs** (`1.1.1.1`, `8.8.8.8`, `9.9.9.9`,
  `dns.google`, `mozilla.cloudflare-dns.com`, …). Maintainable but never
  complete — new endpoints appear constantly.
- **Block the canary domain** `use-application-dns.net`. Firefox disables DoH
  when that domain fails to resolve. Only works for Firefox, and only while
  that behaviour lasts.
- **Accept it.** This is the honest option, and it's why `block_all` exists.

**Conclusion:** treat soft mode as a speed bump for idle habit, not as
enforcement. When it has to actually hold, use `block_all` — an nftables DROP
doesn't care what protocol the client hoped to use.
