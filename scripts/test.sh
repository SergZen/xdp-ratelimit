#!/usr/bin/env bash
# One-command demo:
#   ./scripts/test.sh
#
# It builds the userspace loader (as the invoking user), re-executes itself as
# root (sudo -n or `wsl.exe -u root` under WSL2), creates the veth1/veth2
# topology with the local `vcable` helper, attaches the XDP rate limiter to
# veth2, sends IPv4 and IPv6 bursts that exceed the limit plus smaller flows
# that stay under it, and verifies both the eBPF counters and the receiver's
# socket counts.

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

LIMIT=10
LIMITED_COUNT=25
OK_COUNT=5
KEEP=0
SKIP_BUILD=0
PORT=9999

SENDER_NS="xdp-sender"
RECEIVER_NS="xdp-receiver"
SENDER_IF="veth1"
RECEIVER_IF="veth2"
SENDER_IP="10.200.0.2"
SENDER_IP2="10.200.0.3"
RECEIVER_IP="10.200.0.1"
SENDER_IP6="fd00:dead:beef::2"
SENDER_IP6_2="fd00:dead:beef::3"
RECEIVER_IP6="fd00:dead:beef::1"

while [ $# -gt 0 ]; do
    case "$1" in
        --rate-limit) LIMIT="${2:-}"; shift 2 ;;
        --limited-count) LIMITED_COUNT="${2:-}"; shift 2 ;;
        --ok-count) OK_COUNT="${2:-}"; shift 2 ;;
        --port) PORT="${2:-}"; shift 2 ;;
        --keep) KEEP=1; shift ;;
        --skip-build) SKIP_BUILD=1; shift ;;
        -h|--help)
            sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "test: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ "$LIMIT" -lt 1 ]; then
    echo "test: --rate-limit must be >= 1" >&2
    exit 2
fi
if [ "$LIMITED_COUNT" -le "$LIMIT" ]; then
    echo "test: --limited-count must be greater than --rate-limit" >&2
    exit 2
fi

BIN="$ROOT_DIR/target/release/xdp-ratelimit"

if [ "$SKIP_BUILD" -eq 0 ]; then
    if [ "$(id -u)" -eq 0 ]; then
        if [ ! -x "$BIN" ]; then
            echo "test: running as root but $BIN is missing." >&2
            echo "      Run ./scripts/test.sh as a normal user, or build first." >&2
            exit 1
        fi
    else
        echo "BUILD cargo build --release"
        (cd "$ROOT_DIR" && cargo build --release)
    fi
fi

args=(
    --skip-build
    --rate-limit "$LIMIT"
    --limited-count "$LIMITED_COUNT"
    --ok-count "$OK_COUNT"
    --port "$PORT"
)
if [ "$KEEP" -eq 1 ]; then
    args+=(--keep)
fi
require_root "$0" "${args[@]}"

# ---------- root-only section ----------

if [ ! -x "$BIN" ]; then
    echo "test: $BIN is missing; build with 'cargo build --release'" >&2
    exit 1
fi

LOG_DIR="$ROOT_DIR/run-output"
mkdir -p "$LOG_DIR"
chown -R "$(stat -c '%u:%g' "$ROOT_DIR")" "$LOG_DIR" 2>/dev/null || true
RUN_ID="$(date +%Y%m%d-%H%M%S)"
TEST_LOG="$LOG_DIR/test-$RUN_ID.log"
SETUP_LOG="$LOG_DIR/setup-$RUN_ID.log"
LOADER_LOG="$LOG_DIR/loader-$RUN_ID.log"
SINK4_LOG="$LOG_DIR/sink4-$RUN_ID.log"
SINK6_LOG="$LOG_DIR/sink6-$RUN_ID.log"

exec > >(tee "$TEST_LOG") 2>&1

LOADER_PID=""
SINK4_PID=""
SINK6_PID=""

cleanup() {
    set +e
    if [ -n "$LOADER_PID" ]; then
        kill -INT "$LOADER_PID" 2>/dev/null
        wait "$LOADER_PID" 2>/dev/null
    fi
    if [ -n "$SINK4_PID" ]; then
        kill -TERM "$SINK4_PID" 2>/dev/null
        wait "$SINK4_PID" 2>/dev/null
    fi
    if [ -n "$SINK6_PID" ]; then
        kill -TERM "$SINK6_PID" 2>/dev/null
        wait "$SINK6_PID" 2>/dev/null
    fi
    if [ "$KEEP" -eq 0 ]; then
        "$ROOT_DIR/scripts/cleanup.sh" --quiet >/dev/null 2>&1 || true
    fi
    chown -R "$(stat -c '%u:%g' "$ROOT_DIR")" "$LOG_DIR" 2>/dev/null || true
}
trap cleanup EXIT

echo "=== RUN $RUN_ID ==="
echo "PARAMS rate_limit=$LIMIT limited_ip=$SENDER_IP limited_count=$LIMITED_COUNT ok_ip=$SENDER_IP2 ok_count=$OK_COUNT port=$PORT keep=$KEEP"
echo "PARAMS6 limited_ip=$SENDER_IP6 limited_count=$LIMITED_COUNT ok_ip=$SENDER_IP6_2 ok_count=$OK_COUNT"
echo

echo "=== SETUP (vcable + veth1/veth2 + namespaces, IPv4+IPv6) ==="
"$ROOT_DIR/scripts/setup.sh" \
    --sender-ns "$SENDER_NS" --receiver-ns "$RECEIVER_NS" \
    --sender-if "$SENDER_IF" --receiver-if "$RECEIVER_IF" \
    --sender-ip "$SENDER_IP" --sender-ip2 "$SENDER_IP2" \
    --receiver-ip "$RECEIVER_IP" \
    --sender-ip6 "$SENDER_IP6" --sender-ip6-2 "$SENDER_IP6_2" \
    --receiver-ip6 "$RECEIVER_IP6" > "$SETUP_LOG" 2>&1
cat "$SETUP_LOG"
echo

echo "=== LOADER ==="
: > "$LOADER_LOG"
ip netns exec "$RECEIVER_NS" "$BIN" \
    --iface "$RECEIVER_IF" \
    --rate-limit "$LIMIT" \
    --stats-interval 1 \
    --duration 40 \
    > "$LOADER_LOG" 2>&1 &
LOADER_PID=$!

if ! wait_for_pattern "$LOADER_LOG" "attached xdp_rate_limit" 10; then
    echo "ERROR: loader did not attach; log follows" >&2
    cat "$LOADER_LOG" >&2
    exit 1
fi
cat "$LOADER_LOG"
echo

echo "=== RECEIVER SINK (IPv4) ==="
: > "$SINK4_LOG"
ip netns exec "$RECEIVER_NS" python3 "$ROOT_DIR/scripts/udp_sink.py" \
    --bind "$RECEIVER_IP" --port "$PORT" --duration 35 \
    > "$SINK4_LOG" 2>&1 &
SINK4_PID=$!
if ! wait_for_pattern "$SINK4_LOG" "SINK listening" 10; then
    echo "ERROR: IPv4 UDP sink did not start; log follows" >&2
    cat "$SINK4_LOG" >&2
    exit 1
fi
cat "$SINK4_LOG"
echo

echo "=== RECEIVER SINK (IPv6) ==="
: > "$SINK6_LOG"
ip netns exec "$RECEIVER_NS" python3 "$ROOT_DIR/scripts/udp_sink.py" \
    --bind "$RECEIVER_IP6" --port "$PORT" --duration 35 --family 6 \
    > "$SINK6_LOG" 2>&1 &
SINK6_PID=$!
if ! wait_for_pattern "$SINK6_LOG" "SINK listening" 10; then
    echo "ERROR: IPv6 UDP sink did not start; log follows" >&2
    cat "$SINK6_LOG" >&2
    exit 1
fi
cat "$SINK6_LOG"
echo

echo "=== STAGE 1: exceed the limit (IPv4) ==="
echo "Sending $LIMITED_COUNT UDP datagrams from $SENDER_IP (limit $LIMIT/min);"
echo "the first $LIMIT should pass and the remaining $((LIMITED_COUNT - LIMIT)) should be XDP_DROP."
ip netns exec "$SENDER_NS" python3 "$ROOT_DIR/scripts/send_udp.py" \
    --src "$SENDER_IP" --dst "$RECEIVER_IP" --port "$PORT" \
    --count "$LIMITED_COUNT" --interval 0.02
echo

echo "=== STAGE 2: stay under the limit from a different IPv4 source ==="
echo "Sending $OK_COUNT UDP datagrams from $SENDER_IP2; all should pass."
ip netns exec "$SENDER_NS" python3 "$ROOT_DIR/scripts/send_udp.py" \
    --src "$SENDER_IP2" --dst "$RECEIVER_IP" --port "$PORT" \
    --count "$OK_COUNT" --interval 0.02
echo

echo "=== STAGE 3: exceed the limit (IPv6) ==="
echo "Sending $LIMITED_COUNT UDP datagrams from $SENDER_IP6 (limit $LIMIT/min);"
echo "the first $LIMIT should pass and the remaining $((LIMITED_COUNT - LIMIT)) should be XDP_DROP."
ip netns exec "$SENDER_NS" python3 "$ROOT_DIR/scripts/send_udp6.py" \
    --src "$SENDER_IP6" --dst "$RECEIVER_IP6" --port "$PORT" \
    --count "$LIMITED_COUNT" --interval 0.02
echo

echo "=== STAGE 4: stay under the limit from a different IPv6 source ==="
echo "Sending $OK_COUNT UDP datagrams from $SENDER_IP6_2; all should pass."
ip netns exec "$SENDER_NS" python3 "$ROOT_DIR/scripts/send_udp6.py" \
    --src "$SENDER_IP6_2" --dst "$RECEIVER_IP6" --port "$PORT" \
    --count "$OK_COUNT" --interval 0.02
echo

sleep 2

echo "=== STOP LOADER (prints final map state) ==="
kill -INT "$LOADER_PID"
wait "$LOADER_PID" || true
LOADER_PID=""
cat "$LOADER_LOG"
echo

echo "=== STOP SINKS ==="
kill -TERM "$SINK4_PID"
wait "$SINK4_PID" || true
SINK4_PID=""
cat "$SINK4_LOG"
echo
kill -TERM "$SINK6_PID"
wait "$SINK6_PID" || true
SINK6_PID=""
cat "$SINK6_LOG"
echo

echo "=== VERIFY (IPv4 per-IP) ==="
python3 "$ROOT_DIR/scripts/verify.py" \
    --loader-log "$LOADER_LOG" \
    --sink-log "$SINK4_LOG" \
    --ip-prefix IP4 \
    --limit "$LIMIT" \
    --limited-ip "$SENDER_IP" \
    --ok-ip "$SENDER_IP2" \
    --limited-count "$LIMITED_COUNT" \
    --ok-count "$OK_COUNT" \
    --skip-global

echo "=== VERIFY (IPv6 per-IP) ==="
python3 "$ROOT_DIR/scripts/verify.py" \
    --loader-log "$LOADER_LOG" \
    --sink-log "$SINK6_LOG" \
    --ip-prefix IP6 \
    --limit "$LIMIT" \
    --limited-ip "$SENDER_IP6" \
    --ok-ip "$SENDER_IP6_2" \
    --limited-count "$LIMITED_COUNT" \
    --ok-count "$OK_COUNT" \
    --skip-global

echo "=== VERIFY (global counters) ==="
python3 "$ROOT_DIR/scripts/verify.py" \
    --loader-log "$LOADER_LOG" \
    --ip-prefix IP4 \
    --limit "$LIMIT" \
    --limited-ip "$SENDER_IP" \
    --ok-ip "$SENDER_IP2" \
    --limited-count "$LIMITED_COUNT" \
    --ok-count "$OK_COUNT" \
    --global-only \
    --expected-ipv4 30 \
    --expected-ipv6 30 \
    --expected-total 60 \
    --expected-passed 30 \
    --expected-dropped 30

echo
echo "LOGS test=$TEST_LOG setup=$SETUP_LOG loader=$LOADER_LOG sink4=$SINK4_LOG sink6=$SINK6_LOG"
if [ "$KEEP" -eq 1 ]; then
    echo "TOPOLOGY kept. Inspect with:"
    echo "  ip netns exec $RECEIVER_NS ip -s link show $RECEIVER_IF"
    echo "  $ROOT_DIR/scripts/cleanup.sh"
else
    echo "Topology cleaned up (use --keep to leave it running)."
fi
echo
echo "=== WINDOW RESET TEST ==="
"$ROOT_DIR/scripts/test_window_reset.sh" --skip-build --rate-limit "$LIMIT" ${KEEP:+--keep}

chown -R "$(stat -c '%u:%g' "$ROOT_DIR")" "$LOG_DIR" 2>/dev/null || true
echo "DEMO RESULT PASS"
