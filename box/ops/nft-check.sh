#!/bin/bash
# Syntax-check an nftables ruleset with a real `nft`, from a Mac.
#
# Layer 0 targets Linux but is developed on macOS, where `nft` does not exist.
# This runs the real binary in a throwaway container. `nft -c` parses and
# validates without committing, so nothing is ever loaded — but it does need
# NET_ADMIN, because nft opens a netlink socket even to check.
#
#   box/ops/nft-check.sh < some.nft
#   python3 -m tidegate --policy p.json rules --mode block_all | box/ops/nft-check.sh
#
# Exit 0 = valid. Requires a container runtime; `brew install colima docker`
# then `colima start --cpu 2 --memory 2 --vm-type=vz`.
set -euo pipefail

IMAGE=tidegate-nft:local
HERE="$(cd "$(dirname "$0")" && pwd)"

command -v docker >/dev/null || {
    echo "error: no docker. See the header of this script." >&2
    exit 2
}
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
    echo "building $IMAGE (once)..." >&2
    docker build -q -f "$HERE/nft-check.Dockerfile" -t "$IMAGE" "$HERE/.." >/dev/null
}
exec docker run --rm -i --cap-add=NET_ADMIN "$IMAGE" nft -c -f -
