# The Linux environment Layer 0 is developed against from a Mac.
#
# Layer 0 targets Linux but is written on macOS, where `nft` does not exist —
# so without this, its rulesets were only ever checked against our own
# expectations, and nft.py's real apply/list path had never run at all.
#
# Carries python3 as well as nftables so the whole package can run in here,
# not just be syntax-checked. No ENTRYPOINT: callers say what to run, so there
# is one definition of "the Linux we test in" rather than one per use.
#
# Alpine because it is ~8 MB. Pinned to a major version so a surprise upgrade
# cannot change what "valid" means underneath us.
#
# A container gets its own network namespace, so a ruleset loaded in here
# cannot affect the host or the VM. It still needs NET_ADMIN: nft opens a
# netlink socket even for `-c`.
FROM alpine:3
# tzdata because a policy names a real timezone and a minimal Linux has no
# zoneinfo at all. Worth knowing rather than papering over: OpenWrt ships
# without it too, which is why policy.py's error names `apk add
# zoneinfo-core`. Leaving it out of this image was how that path got tested.
# curl and iproute2 so this image can also play the CLIENT in the
# two-container enforcement test (ops/verify-in-containers.sh), which is the
# only thing that proves packets actually stop.
RUN apk add --no-cache nftables python3 tzdata curl iproute2
