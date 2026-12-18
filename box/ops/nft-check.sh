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
. "$(cd "$(dirname "$0")" && pwd)/host-lib.sh"

ensure_image "$IMAGE" nft-check.Dockerfile
exec docker run --rm -i --cap-add=NET_ADMIN "$IMAGE" nft -c -f -
