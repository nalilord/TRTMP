#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ $# != 3 ]]; then
  echo 'Usage: bash Tests/webrtc-turn-smoke.sh absolute-provider.so juice-include-dir libjuice.a' >&2
  exit 2
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cc Tests/webrtc-turn-fixture.c -I"$2" "$3" -pthread -o "$work/turn"
unshare -Urn bash -eu -s -- "$work" "$1" <<'NET'
ip link set lo up
ip link add probe0 type dummy
ip addr add 192.0.2.1/24 dev probe0
ip addr add 192.0.2.2/24 dev probe0
ip link set probe0 up
ip route add default dev probe0
TRTMP_TEST_TURN_PASSWORD=$(head -c 18 /dev/urandom | od -An -tx1 | tr -d ' \n')
export TRTMP_TEST_TURN_PASSWORD
"$1/turn" &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT
sleep .2
kill -0 "$pid"
export RELAY_ONLY=1
export ICE_SERVER="turn:probe:$TRTMP_TEST_TURN_PASSWORD@192.0.2.2:3478"
node Tests/webrtc-client-probe.cjs --video "${TRTMP_CLIENT_PROBE:-Bin/linux/WebRtcClientProbe}" "$2"
if [[ ${TRTMP_TEST_MIXED:-0} == 1 ]]; then
  # Inside this disposable namespace, only the TURN server may exchange UDP.
  XTABLES_LOCKFILE="$1/lock" iptables -A OUTPUT -p udp ! -s 192.0.2.2 ! -d 192.0.2.2 -j DROP
  TRTMP_TEST_NUMERIC_HOST=1 node Tests/webrtc-client-probe.cjs --video "${TRTMP_CLIENT_PROBE:-Bin/linux/WebRtcClientProbe}" "$2"
fi
export ICE_SERVER='turn:probe:wrong@192.0.2.2:3478'
export TRICKLE=0
if "${TRTMP_CLIENT_PROBE:-Bin/linux/WebRtcClientProbe}" "$2" 18881 >"$1/error" 2>&1; then
  echo 'Unexpected success with wrong TURN password' >&2
  exit 1
fi
grep -q 'No TURN relay candidate' "$1/error"
echo 'TURN credential rejection PASS'
NET
