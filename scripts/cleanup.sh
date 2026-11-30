#!/usr/bin/env bash
# Remove the demo namespaces, veth ends, and any XDP attachment on veth2.
# Safe to run repeatedly and safe when the topology was never created.

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

SENDER_NS="xdp-sender"
RECEIVER_NS="xdp-receiver"
SENDER_IF="veth1"
RECEIVER_IF="veth2"
QUIET=0

while [ $# -gt 0 ]; do
    case "$1" in
        --sender-ns) SENDER_NS="${2:-}"; shift 2 ;;
        --receiver-ns) RECEIVER_NS="${2:-}"; shift 2 ;;
        --sender-if) SENDER_IF="${2:-}"; shift 2 ;;
        --receiver-if) RECEIVER_IF="${2:-}"; shift 2 ;;
        --quiet) QUIET=1; shift ;;
        -h|--help)
            sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "cleanup: unknown argument: $1" >&2; exit 2 ;;
    esac
done

extra=()
if [ "$QUIET" -eq 1 ]; then
    extra+=(--quiet)
fi
require_root "$0" \
    --sender-ns "$SENDER_NS" --receiver-ns "$RECEIVER_NS" \
    --sender-if "$SENDER_IF" --receiver-if "$RECEIVER_IF" \
    "${extra[@]}"

log() {
    if [ "$QUIET" -eq 0 ]; then
        echo "$@"
    fi
}

# Detach explicitly when the interface still exists. Deleting the namespace
# would also remove the link (and therefore the XDP program), but doing this
# first makes the teardown obvious in logs and handles the case where an old
# root-namespace veth2 exists.
ip -n "$RECEIVER_NS" link set dev "$RECEIVER_IF" xdp off >/dev/null 2>&1 || true

# Remove namespaces. This removes both ends of the vcable and any XDP link.
ip netns del "$SENDER_NS" >/dev/null 2>&1 || true
ip netns del "$RECEIVER_NS" >/dev/null 2>&1 || true

# Remove stale root-namespace ends from older/aborted runs.
ip link del "$SENDER_IF" >/dev/null 2>&1 || true
ip link del "$RECEIVER_IF" >/dev/null 2>&1 || true

log "CLEANUP removed namespaces=$SENDER_NS,$RECEIVER_NS interfaces=$SENDER_IF,$RECEIVER_IF"
