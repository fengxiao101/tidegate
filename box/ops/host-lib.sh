#!/bin/bash
# What the box's container proofs share, on the host that runs docker (a Mac
# with colima, or CI). Sourced, never run. Not for the box itself: that is
# lib.sh, which must stay POSIX sh for busybox.

# Builds IMAGE from ops/DOCKERFILE once; later runs reuse it. The build
# context is box/, so a Dockerfile can COPY the package.
ensure_image() {  # ensure_image IMAGE DOCKERFILE
    command -v docker >/dev/null || {
        echo "error: no docker. \`brew install colima docker\`, then" >&2
        echo "\`colima start --cpu 2 --memory 2 --vm-type=vz\` (box/README.md)." >&2
        return 2
    }
    docker image inspect "$1" >/dev/null 2>&1 && return 0
    echo "building $1 (once)..." >&2
    docker build -q -f "$(dirname "${BASH_SOURCE[0]}")/$2" -t "$1" \
        "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null
}

# Polls rather than sleeping a fixed time: a busy CI runner can take several
# times as long as a laptop. A fixed 14 s after a reboot failed there while
# the service was only slow, not broken (2026-12-18).
within() {  # within SECONDS command [args...]
    local deadline=$((SECONDS + $1)); shift
    until "$@" >/dev/null 2>&1; do
        [ "$SECONDS" -ge "$deadline" ] && return 1
        sleep 1
    done
}
