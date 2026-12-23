#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${1:?Pass the absolute path to libdatachannel.so}"
mkdir -p Temp
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# No network configuration changes outside this disposable namespace.
unshare -Urn bash -eu -s -- "$work" "$1" <<'NET'
ip link set lo up
ip link add probe0 type dummy
ip addr add 192.0.2.1/24 dev probe0
ip link set probe0 up
ip route add default dev probe0
# Duplicate complete transport packets on this namespace's private loopback.
tc qdisc add dev lo root netem duplicate 100%
TRTMP_TEST_DUPLICATES=1 node Tests/webrtc-provider-probe.cjs "$PWD/Bin/linux/WebRtcProviderProbe" "$2"
tc -s qdisc show dev lo
tc qdisc del dev lo root
echo 'Duplicate suppression PASS'
export TRTMP_TEST_CONSENT=1
export XTABLES_LOCKFILE="$1/lock"
node Tests/webrtc-provider-probe.cjs "$PWD/Bin/linux/WebRtcProviderProbe" "$2" >"$1/log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; cat "$1/log"' EXIT
for i in {1..200}; do
  if grep -q 'Returned audio peak' "$1/log"; then break; fi
  kill -0 "$pid"
  sleep .1
done
grep -q 'Returned audio peak' "$1/log"
# With IPv4 and no IP options the STUN magic cookie is at byte 32.
port=$(awk '/Browser UDP port/ {print $4}' "$1/log")
[[ $port =~ ^[0-9]+$ ]]
iptables -A OUTPUT -p udp --sport "$port" -m string --from 28 --to 30 --algo bm --hex-string '|0101|' -m string --algo bm --hex-string '|2112a442|' --from 32 --to 36 -j DROP
wait "$pid"
iptables -nvx -L OUTPUT | tee "$1/counters"
awk '$3=="DROP" && $1>0 {ok=1} END {exit !ok}' "$1/counters"
NET
