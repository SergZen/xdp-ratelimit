#!/usr/bin/env bash
# Demonstrate that the per-IP 60-second window resets: fill the limit, wait a
# little over a minute, then show that a fresh packet is accepted again.
#
# Usage: ./scripts/test_window_reset.sh

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

LIMIT=10
COUNT=25
PORT=9999
KEEP=0
SKIP_BUILD=0

SENDER_NS="xdp-sender"
RECEIVER_NS="xdp-receiver"
SENDER_IF="veth1"
RECEIVER_IF="veth2"
SENDER_IP="10.200.0.2"
RECEIVER_IP="10.200.0.1"

while [ $# -gt 0 ]; do
    case "$1" in
        --rate-limit) LIMIT="${2:-}"; shift 2 ;;
        --count) COUNT="${2:-}"; shift 2 ;;
        --keep) KEEP=1; shift ;;
        --skip-build) SKIP_BUILD=1; shift ;;
        -h|--help) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "test_window_reset: unknown argument: $1" >&2; exit 2 ;;
    esac
done

BIN="$ROOT_DIR/target/release/xdp-ratelimit"

if [ "$SKIP_BUILD" -eq 0 ]; then
    if [ "$(id -u)" -eq 0 ]; then
        [ -x "$BIN" ] || { echo "missing $BIN" >&2; exit 1; }
    else
        (cd "$ROOT_DIR" && cargo build --release)
    fi
fi

require_root "$0" --skip-build --rate-limit "$LIMIT" --count "$COUNT" ${KEEP:+--keep}

LOG_DIR="$ROOT_DIR/run-output"
mkdir -p "$LOG_DIR"
chown -R "$(stat -c '%u:%g' "$ROOT_DIR")" "$LOG_DIR" 2>/dev/null || true
RUN_ID="$(date +%Y%m%d-%H%M%S)"
TEST_LOG="$LOG_DIR/window-reset-$RUN_ID.log"
LOADER_LOG="$LOG_DIR/window-reset-loader-$RUN_ID.log"
SINK_LOG="$LOG_DIR/window-reset-sink-$RUN_ID.log"

exec > >(tee "$TEST_LOG") 2>&1

LOADER_PID=""
SINK_PID=""
cleanup() {
    set +e
    [ -n "$LOADER_PID" ] && { kill -INT "$LOADER_PID" 2>/dev/null; wait "$LOADER_PID" 2>/dev/null; }
    [ -n "$SINK_PID" ] && { kill -TERM "$SINK_PID" 2>/dev/null; wait "$SINK_PID" 2>/dev/null; }
    [ "$KEEP" -eq 0 ] && "$ROOT_DIR/scripts/cleanup.sh" --quiet >/dev/null 2>&1 || true
    chown -R "$(stat -c '%u:%g' "$ROOT_DIR")" "$LOG_DIR" 2>/dev/null || true
}
trap cleanup EXIT

echo "=== RUN $RUN_ID (window reset) ==="
"$ROOT_DIR/scripts/setup.sh" --sender-ip "$SENDER_IP" --receiver-ip "$RECEIVER_IP" > "$LOG_DIR/window-reset-setup-$RUN_ID.log" 2>&1
cat "$LOG_DIR/window-reset-setup-$RUN_ID.log"
echo

: > "$LOADER_LOG"
ip netns exec "$RECEIVER_NS" "$BIN" --iface "$RECEIVER_IF" --rate-limit "$LIMIT" --stats-interval 10 --duration 90 > "$LOADER_LOG" 2>&1 &
LOADER_PID=$!
wait_for_pattern "$LOADER_LOG" "attached xdp_rate_limit" 10 || { cat "$LOADER_LOG"; exit 1; }
cat "$LOADER_LOG"
echo

: > "$SINK_LOG"
ip netns exec "$RECEIVER_NS" python3 "$ROOT_DIR/scripts/udp_sink.py" --bind "$RECEIVER_IP" --port "$PORT" --duration 80 > "$SINK_LOG" 2>&1 &
SINK_PID=$!
wait_for_pattern "$SINK_LOG" "SINK listening" 10 || { cat "$SINK_LOG"; exit 1; }
cat "$SINK_LOG"
echo

echo "=== STAGE 1: fill the limit ==="
ip netns exec "$SENDER_NS" python3 "$ROOT_DIR/scripts/send_udp.py" --src "$SENDER_IP" --dst "$RECEIVER_IP" --port "$PORT" --count "$COUNT" --interval 0.02
sleep 2
echo "After burst:"
grep -E "IP4? .*allowed=" "$LOADER_LOG" | tail -1 || true
echo

echo "=== STAGE 2: wait 61s for the window to expire ==="
sleep 61

echo "=== STAGE 3: send one more packet ==="
ip netns exec "$SENDER_NS" python3 "$ROOT_DIR/scripts/send_udp.py" --src "$SENDER_IP" --dst "$RECEIVER_IP" --port "$PORT" --count 1 --interval 0.1
sleep 2

echo "=== FINAL (loader) ==="
kill -INT "$LOADER_PID"
wait "$LOADER_PID" || true
LOADER_PID=""
cat "$LOADER_LOG"
echo

echo "=== FINAL (sink) ==="
kill -TERM "$SINK_PID"
wait "$SINK_PID" || true
SINK_PID=""
cat "$SINK_LOG"
echo

# Verification: final per-IP state must show a fresh window (allowed=1, dropped=0).
LAST_IP_LINE="$(grep -E "IP4? $SENDER_IP " "$LOADER_LOG" | tail -1 || true)"
echo "LAST_IP_LINE=$LAST_IP_LINE"
echo "$LAST_IP_LINE" | grep -q "allowed=1" || { echo "FAIL: window did not reset (allowed != 1)" >&2; exit 1; }
echo "$LAST_IP_LINE" | grep -q "dropped=0" || { echo "FAIL: window did not reset (dropped != 0)" >&2; exit 1; }
SINK_RECEIVED="$(sed -n 's/.*received=\([0-9]*\).*/\1/p' "$SINK_LOG" | tail -1)"
echo "SINK_RECEIVED=$SINK_RECEIVED"
[ "$SINK_RECEIVED" = "11" ] || { echo "FAIL: expected 11 received (10 + 1), got $SINK_RECEIVED" >&2; exit 1; }

echo "WINDOW RESET RESULT PASS"
