#!/usr/bin/env bash
# Load comparison: one turnutils_uclient workload against jello-turn, coturn and xturn on this
# machine, one server at a time. Each run is CLIENTS allocations sending MSGS datagrams of LEN
# bytes every INTERVAL ms to a turnutils_peer (one TURN hop), then the same between
# CLIENTS paired clients through the server (two hops, uclient -y). Reports loss, round trip
# time, jitter, and the server's CPU seconds and peak resident memory.
#
# Usage: ./scripts/bench.sh [jello-turn] [coturn] [xturn]   (default: all three)
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT=$(cd .. && pwd)
export PATH="${JELLO_TURN_BIN:-$ROOT/jello-lang/build/vm}:$PATH"
export JELLO_STD_PATH="${JELLO_TURN_STD_PATH:-$ROOT/jello-lang/stdlib}"

IP="${BENCH_IP:-127.0.0.1}"
PORT=3478
PEER_PORT="${BENCH_PEER_PORT:-3480}"
CLIENTS="${BENCH_CLIENTS:-100}"
MSGS="${BENCH_MSGS:-500}"
LEN="${BENCH_LEN:-100}"
INTERVAL="${BENCH_INTERVAL:-10}"
USER_NAME=rfc
PASS=rfcpass
RUN_TIMEOUT="${BENCH_TIMEOUT:-180}"
# Extra uclient flags, such as -s to send without channels to a client that picks numbers above 0x4fff.
EXTRA=(${BENCH_EXTRA:-})
XTURN_API_PORT="${BENCH_XTURN_API_PORT:-8880}"

SERVER_PID=""
PEER_PID=""
mkdir -p tmp
SERVERS=("$@")
[[ ${#SERVERS[@]} -gt 0 ]] || SERVERS=(jello-turn coturn xturn)

stop_server() {
  if [[ -n "$SERVER_PID" ]]; then
    pkill -P "$SERVER_PID" 2>/dev/null || true
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
  fi
}

cleanup() {
  stop_server
  [[ -n "$PEER_PID" ]] && kill "$PEER_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# The process that owns the TURN UDP port, which is the server whatever started it.
listener_pid() { lsof -nP -iUDP@"$IP:$PORT" -t 2>/dev/null | head -1; }

# Waits for the server to open its TCP and UDP ports.
wait_ready() {
  local i
  for ((i = 0; i < 60; i++)); do
    if nc -z -w 1 "$IP" "$PORT" 2>/dev/null && [[ -n "$(listener_pid)" ]]; then return 0; fi
    sleep 0.5
  done
  return 1
}

require_free() {
  if lsof -nP -iUDP@"$IP:$PORT" >/dev/null 2>&1 || lsof -nP -iTCP@"$IP:$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "Error: $IP:$PORT is in use; stop what holds it and run again." >&2
    exit 1
  fi
}

start_jello_turn() {
  jelloc --out tmp/jello-turn.jlo >tmp/bench-build.log 2>&1 || { cat tmp/bench-build.log >&2; exit 1; }
  cat >tmp/bench-config.yaml <<YAML
realm: jello
server_ip: $IP
${BENCH_READERS:+workers: $BENCH_READERS}
users:
  - {name: $USER_NAME, password: $PASS}
listeners:
  - {transport: udp, host: "$IP", port: $PORT}
  - {transport: tcp, host: "$IP", port: $PORT}
YAML
  jello tmp/jello-turn.jlo tmp/bench-config.yaml >tmp/bench-server.log 2>&1 &
  SERVER_PID=$!
}

start_coturn() {
  turnserver -n --no-cli --no-tls --no-dtls --listening-ip "$IP" --relay-ip "$IP" --listening-port "$PORT" \
    --lt-cred-mech --realm jello -u "$USER_NAME:$PASS" --allow-loopback-peers --no-multicast-peers \
    --min-port 49152 --max-port 65535 --log-file /dev/null --simple-log >tmp/bench-server.log 2>&1 &
  SERVER_PID=$!
}

start_xturn() {
  (cd ../xturn && MIX_ENV=dev XTURN_SERVER_IP="$IP" XTURN_API_PORT="$XTURN_API_PORT" mix run --no-halt) >tmp/bench-server.log 2>&1 &
  SERVER_PID=$!
  local i
  for ((i = 0; i < 60; i++)); do nc -z -w 1 127.0.0.1 "$XTURN_API_PORT" 2>/dev/null && break; sleep 0.5; done
  curl -sf -X POST "http://127.0.0.1:${XTURN_API_PORT}/auth" -H 'Content-Type: application/json' \
    -d "{\"username\":\"$USER_NAME\",\"password\":\"$PASS\",\"namespace\":\"/\",\"peer_id\":\"bench\"}" >/dev/null
}

# CPU seconds of process PID so far, from ps's [[dd-]hh:]mm:ss.
# The CPU seconds process $1 has used: from /proc on Linux, whose ps gives whole seconds only.
cpu_seconds() {
  if [[ -r "/proc/$1/stat" ]]; then
    sed 's/.*) //' "/proc/$1/stat" | awk -v hz="$(getconf CLK_TCK)" '{ printf "%.2f", ($12 + $13) / hz }'
    return
  fi
  ps -o cputime= -p "$1" | awk -F'[:.]' '{ n = NF; s = $(n-1) + 0; m = $(n-2) + 0; h = (n > 3 ? $(n-3) + 0 : 0); printf "%.2f", h * 3600 + m * 60 + s + $n / 100 }'
}

rss_mb() { ps -o rss= -p "$1" | awk '{ printf "%.0f", $1 / 1024 }'; }

# Runs uclient with ARGS and prints "sent recv loss% rtt jitter" from its totals.
measure() {
  local out=tmp/bench-uclient.log
  perl -e 'alarm shift; exec @ARGV or exit 127' "$RUN_TIMEOUT" turnutils_uclient ${EXTRA[@]+"${EXTRA[@]}"} "$@" "$IP" >"$out" 2>&1 || true
  python3 - "$out" <<'PY'
import re, sys
t = open(sys.argv[1], errors="replace").read()
def last(p):
    m = re.findall(p, t)
    return m[-1] if m else "-"
print(last(r"tot_send_msgs=(\d+)"), last(r"tot_recv_msgs=(\d+)"), last(r"Total lost packets \d+ \(([0-9.]+)%?\)"),
      last(r"Average round trip delay ([0-9.]+) ms"), last(r"Average jitter ([0-9.]+) ms"))
PY
}

echo "Starting turnutils_peer on $IP:$PEER_PORT..."
turnutils_peer -L "$IP" -p "$PEER_PORT" >tmp/bench-peer.log 2>&1 &
PEER_PID=$!
sleep 1

printf '\n%-11s %-6s %9s %9s %7s %9s %9s %8s %7s\n' server path sent recv "loss%" "rtt ms" "jit ms" "cpu s" "rss MB"
for name in "${SERVERS[@]}"; do
  require_free
  "start_${name//-/_}"
  if ! wait_ready; then echo "$name did not open $IP:$PORT" >&2; tail -20 tmp/bench-server.log >&2; stop_server; continue; fi
  sleep 1
  pid=$(listener_pid)

  # One hop: every client to the peer through its allocation.
  before=$(cpu_seconds "$pid")
  read -r sent recv loss rtt jitter <<<"$(measure -m "$CLIENTS" -n "$MSGS" -l "$LEN" -z "$INTERVAL" -c -u "$USER_NAME" -w "$PASS" -e "$IP" -r "$PEER_PORT" -L "$IP")"
  after=$(cpu_seconds "$pid")
  printf '%-11s %-6s %9s %9s %7s %9s %9s %8s %7s\n' "$name" one-hop "$sent" "$recv" "$loss" "$rtt" "$jitter" "$(python3 -c "print(round($after-$before,2))")" "$(rss_mb "$pid")"

  # Two hops: paired clients through the server, each to the other's allocation.
  before=$(cpu_seconds "$pid")
  read -r sent recv loss rtt jitter <<<"$(measure -y -m "$CLIENTS" -n "$MSGS" -l "$LEN" -z "$INTERVAL" -c -u "$USER_NAME" -w "$PASS" -L "$IP")"
  after=$(cpu_seconds "$pid")
  printf '%-11s %-6s %9s %9s %7s %9s %9s %8s %7s\n' "$name" two-hop "$sent" "$recv" "$loss" "$rtt" "$jitter" "$(python3 -c "print(round($after-$before,2))")" "$(rss_mb "$pid")"
  stop_server
  sleep 2
done
echo
echo "clients=$CLIENTS messages=$MSGS length=${LEN}B interval=${INTERVAL}ms, $(sysctl -n hw.ncpu 2>/dev/null || nproc) cores"
