#!/usr/bin/env bash
# Create the WSL2/veth demo topology:
#
#   [xdp-sender netns]                                          [xdp-receiver netns]
#   veth1 10.200.0.2/24, 10.200.0.3/24   <--- vcable --->   veth2 10.200.0.1/24
#   veth1 fd00:dead:beef::2/64, ::3/64                             veth2 fd00:dead:beef::1/64
#
# The XDP program is attached to veth2 (receiver ingress) by the test script.
# Re-running this script is safe: it removes previous namespaces/links first.

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

SENDER_NS="xdp-sender"
RECEIVER_NS="xdp-receiver"
SENDER_IF="veth1"
RECEIVER_IF="veth2"
SENDER_IP="10.200.0.2"
SENDER_IP2="10.200.0.3"
RECEIVER_IP="10.200.0.1"
PREFIX="24"
SENDER_IP6="fd00:dead:beef::2"
SENDER_IP6_2="fd00:dead:beef::3"
RECEIVER_IP6="fd00:dead:beef::1"
PREFIX6="64"

while [ $# -gt 0 ]; do
    case "$1" in
        --sender-ns) SENDER_NS="${2:-}"; shift 2 ;;
        --receiver-ns) RECEIVER_NS="${2:-}"; shift 2 ;;
        --sender-if) SENDER_IF="${2:-}"; shift 2 ;;
        --receiver-if) RECEIVER_IF="${2:-}"; shift 2 ;;
        --sender-ip) SENDER_IP="${2:-}"; shift 2 ;;
        --sender-ip2) SENDER_IP2="${2:-}"; shift 2 ;;
        --receiver-ip) RECEIVER_IP="${2:-}"; shift 2 ;;
        --prefix) PREFIX="${2:-}"; shift 2 ;;
        --sender-ip6) SENDER_IP6="${2:-}"; shift 2 ;;
        --sender-ip6-2) SENDER_IP6_2="${2:-}"; shift 2 ;;
        --receiver-ip6) RECEIVER_IP6="${2:-}"; shift 2 ;;
        --prefix6) PREFIX6="${2:-}"; shift 2 ;;
        -h|--help)
            sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "setup: unknown argument: $1" >&2; exit 2 ;;
    esac
done

require_root "$0" \
    --sender-ns "$SENDER_NS" --receiver-ns "$RECEIVER_NS" \
    --sender-if "$SENDER_IF" --receiver-if "$RECEIVER_IF" \
    --sender-ip "$SENDER_IP" --sender-ip2 "$SENDER_IP2" \
    --receiver-ip "$RECEIVER_IP" --prefix "$PREFIX" \
    --sender-ip6 "$SENDER_IP6" --sender-ip6-2 "$SENDER_IP6_2" \
    --receiver-ip6 "$RECEIVER_IP6" --prefix6 "$PREFIX6"

# Idempotent start: tear down anything left by an earlier run.
"$ROOT_DIR/scripts/cleanup.sh" \
    --sender-ns "$SENDER_NS" --receiver-ns "$RECEIVER_NS" \
    --sender-if "$SENDER_IF" --receiver-if "$RECEIVER_IF" \
    --quiet || true

ip netns add "$SENDER_NS"
ip netns add "$RECEIVER_NS"
ip -n "$SENDER_NS" link set lo up
ip -n "$RECEIVER_NS" link set lo up

"$ROOT_DIR/scripts/vcable" create \
    --ns-a "$SENDER_NS" --if-a "$SENDER_IF" \
    --ns-b "$RECEIVER_NS" --if-b "$RECEIVER_IF"

ip -n "$SENDER_NS" addr add "$SENDER_IP/$PREFIX" dev "$SENDER_IF"
ip -n "$SENDER_NS" addr add "$SENDER_IP2/$PREFIX" dev "$SENDER_IF"
ip -n "$RECEIVER_NS" addr add "$RECEIVER_IP/$PREFIX" dev "$RECEIVER_IF"

ip -n "$SENDER_NS" addr add "$SENDER_IP6/$PREFIX6" dev "$SENDER_IF"
ip -n "$SENDER_NS" addr add "$SENDER_IP6_2/$PREFIX6" dev "$SENDER_IF"
ip -n "$RECEIVER_NS" addr add "$RECEIVER_IP6/$PREFIX6" dev "$RECEIVER_IF"

# Static neighbors make the demo deterministic: no ARP/NDP packets are needed
# before the first datagram. NDP/RA traffic would otherwise be counted as IPv6.
SENDER_MAC="$(ip -n "$SENDER_NS" link show dev "$SENDER_IF" | awk '/link\/ether/ {print $2}')"
RECEIVER_MAC="$(ip -n "$RECEIVER_NS" link show dev "$RECEIVER_IF" | awk '/link\/ether/ {print $2}')"

# Suppress Router Solicitations on the sender side so they are not counted as
# IPv6 packets by the XDP program. Static neighbors above make them unnecessary.
ip netns exec "$SENDER_NS" sysctl -q -w net.ipv6.conf.all.router_solicitations=0 || true
ip netns exec "$SENDER_NS" sysctl -q -w net.ipv6.conf."$SENDER_IF".router_solicitations=0 || true

ip -n "$SENDER_NS" neigh replace "$RECEIVER_IP" lladdr "$RECEIVER_MAC" dev "$SENDER_IF" nud permanent
ip -n "$RECEIVER_NS" neigh replace "$SENDER_IP" lladdr "$SENDER_MAC" dev "$RECEIVER_IF" nud permanent
ip -n "$RECEIVER_NS" neigh replace "$SENDER_IP2" lladdr "$SENDER_MAC" dev "$RECEIVER_IF" nud permanent

ip -n "$SENDER_NS" neigh replace "$RECEIVER_IP6" lladdr "$RECEIVER_MAC" dev "$SENDER_IF" nud permanent
ip -n "$RECEIVER_NS" neigh replace "$SENDER_IP6" lladdr "$SENDER_MAC" dev "$RECEIVER_IF" nud permanent
ip -n "$RECEIVER_NS" neigh replace "$SENDER_IP6_2" lladdr "$SENDER_MAC" dev "$RECEIVER_IF" nud permanent

echo "TOPOLOGY sender_ns=$SENDER_NS sender_if=$SENDER_IF sender_ips=$SENDER_IP,$SENDER_IP2 sender_ip6s=$SENDER_IP6,$SENDER_IP6_2 receiver_ns=$RECEIVER_NS receiver_if=$RECEIVER_IF receiver_ip=$RECEIVER_IP receiver_ip6=$RECEIVER_IP6"
echo "TOPOLOGY sender_mac=$SENDER_MAC receiver_mac=$RECEIVER_MAC"

# Connectivity check before XDP is attached.
if ip netns exec "$SENDER_NS" ping -c 1 -W 1 "$RECEIVER_IP" >/dev/null 2>&1; then
    echo "CONNECTIVITY ping4_ok $SENDER_IP -> $RECEIVER_IP"
else
    echo "CONNECTIVITY ping4_failed $SENDER_IP -> $RECEIVER_IP" >&2
    exit 1
fi
# Give the IPv6 stack a moment to settle after address/neighbor setup.
sleep 0.5
if ip netns exec "$SENDER_NS" ping -6 -c 1 -W 2 "$RECEIVER_IP6" >/dev/null 2>&1 || \
   ip netns exec "$SENDER_NS" ping -6 -c 1 -W 2 "$RECEIVER_IP6" >/dev/null 2>&1; then
    echo "CONNECTIVITY ping6_ok $SENDER_IP6 -> $RECEIVER_IP6"
else
    echo "CONNECTIVITY ping6_failed $SENDER_IP6 -> $RECEIVER_IP6" >&2
    ip netns exec "$SENDER_NS" ping -6 -c 1 -W 2 "$RECEIVER_IP6" >&2 || true
    exit 1
fi
