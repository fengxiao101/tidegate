#!/bin/bash
# Every check in the project, in one command. Exit 0 only if all pass.
#
#   ./check-all.sh                 # fast: tests, static checks, parity (~1 min)
#   ./check-all.sh --containers    # + real nftables, and installs on OpenWrt and systemd (~3 min more)
#   ./check-all.sh --mutations     # + the negative controls (~20 min more)
#
# Safe on your machine: nothing here needs sudo, and nothing changes the
# system. --containers needs a container runtime (see box/README.md);
# its containers have their own network namespaces.
#
# WATCH OUT: --mutations edits source files in place and restores them, so
# do not run anything else against the tree while it runs (docs/02, "a trap
# in the tooling").
set -uo pipefail
cd "$(dirname "$0")"

CONTAINERS=0 MUTATIONS=0
for arg in "$@"; do
    case "$arg" in
        --containers) CONTAINERS=1 ;;
        --mutations)  MUTATIONS=1 ;;
        -h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1' "$0"; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

failed=()
check() {
    local name="$1"; shift
    printf '%-40s ' "$name"
    local output
    if output="$("$@" 2>&1)"; then
        echo "ok"
    else
        echo "FAILED"
        printf '%s\n' "$output" | tail -15 | sed 's/^/    /'
        failed+=("$name")
    fi
}

no_swift_warnings() {
    (cd macos && touch Sources/TidegateCore/*.swift Sources/tidegatectl/*.swift \
        && ! swift build 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -E "^/.*warning:")
}

# The standard library's runner, so nothing needs installing first.
check "box: unit and conformance tests"      bash -c "cd box && python3 -m unittest discover -s tests -t . -q"
if python3 -m pyflakes --version >/dev/null 2>&1; then
    check "box: pyflakes"                     python3 -m pyflakes box/tidegate box/tests shared/conformance
fi
check "mac: builds without warnings"         no_swift_warnings
check "mac: unit and conformance tests"      bash -c "cd macos && swift test"
check "both: schedules agree (parity sweep)" python3 shared/conformance/parity_sweep.py
check "both: malformed policies refused alike" python3 shared/conformance/parser_fuzz.py
check "both: every mutation has its anchor"  python3 shared/conformance/mutation_check.py --anchors
check "docs: every relative link resolves"   python3 docs/check-links.py
# vm-proof.sh cuts the network; its only guard is "am I in a VM". Show the
# guard refusing here, every run — and never try it inside a VM, where (as
# root) it would go ahead.
vm_proof_refuses_here() {
    local out
    out=$(/bin/bash macos/ops/vm-proof.sh 2>&1) && return 1
    [[ "$out" == *"not a virtual machine"* ]]
}
if [[ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" != 1 ]]; then
    check "mac: the VM proof refuses on hardware" vm_proof_refuses_here
fi
# Each script with the shell it declares. On macOS /bin/sh is bash, so `sh -n`
# passed bash-only syntax in scripts BusyBox ash runs on the router; dash is a
# strict POSIX parser and ships with macOS.
parse_as_declared() {
    local f
    for f in "$@"; do
        case "$(head -1 "$f")" in
            *bash*) bash -n "$f" || return 1 ;;
            *) if command -v dash >/dev/null; then dash -n "$f"; else sh -n "$f"; fi || return 1 ;;
        esac
    done
}
check "shell scripts parse"                  parse_as_declared macos/ops/*.sh box/ops/*.sh \
    box/ops/tidegate.init box/ops/tidegate-ntp.hotplug check-all.sh

if [ "$CONTAINERS" -eq 1 ]; then
    check "box: real nftables in containers"  box/ops/verify-in-containers.sh
    check "box: install on OpenWrt and systemd" box/ops/verify-install.sh
fi
if [ "$MUTATIONS" -eq 1 ]; then
    check "negative controls (mutations)"     python3 shared/conformance/mutation_check.py
fi

echo
if [ ${#failed[@]} -eq 0 ]; then
    echo "all checks passed"
else
    echo "${#failed[@]} FAILED: ${failed[*]}"
    exit 1
fi
