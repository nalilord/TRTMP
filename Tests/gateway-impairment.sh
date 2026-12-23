#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${1:?Pass absolute libdatachannel.so path}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
unshare -Urn bash -eu -s -- "$work" "$1" "${2:-Bin/linux/WebRtcGatewayConsole}" <<'NET'
ip link set lo up
ip link add probe0 type dummy
ip addr add 192.0.2.1/24 dev probe0
ip link set probe0 up
ip route add default dev probe0
export TRTMP_TEST_IMPAIRMENT=1 SOAK_SECONDS=45
node Tests/gateway-soak.cjs "$3" "$2" >"$1/log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; tail -35 "$1/log"' EXIT
for i in {1..200}; do
  if grep -q '^Viewer port' "$1/log"; then break; fi
  kill -0 "$pid"
  sleep .1
done
port=$(awk '/^Viewer port/ {print $3}' "$1/log")
[[ $port =~ ^[0-9]+$ ]]
sleep 4
# Apply loss and a bandwidth ceiling to the first viewer alone.
tc qdisc add dev lo root handle 1: prio bands 2 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
if [[ ${TRTMP_TEST_STALL:-0} == 1 ]]; then
  tc qdisc add dev lo parent 1:2 handle 20: netem loss 100%
else
  tc qdisc add dev lo parent 1:2 handle 20: netem limit 40 delay 15ms loss 8% rate 700kbit
fi
tc filter add dev lo protocol ip parent 1: prio 1 u32 match ip protocol 17 0xff match ip dport "$port" 0xffff flowid 1:2
if [[ ${TRTMP_TEST_STALL:-0} == 1 ]]; then
  wait "$pid"
  tc -s qdisc show dev lo
  grep -q '^Stalled viewer isolated' "$1/log"
  exit 0
fi
sleep 8
tc -s qdisc show dev lo
tc qdisc del dev lo root
wait "$pid"
awk '/^Viewer 1 rate=/ {split($3,r,"="); if(r[2]>0 && r[2]<4000000) reduced=1}
     /^Viewer [23] rate=4000000/ {good[$2]++}
     END {exit !(reduced && good[2]>30 && good[3]>30)}' "$1/log"
echo 'Per-viewer rate response PASS'
NET
