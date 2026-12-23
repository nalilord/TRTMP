#!/usr/bin/env bash
# The browser and STUN fixture live on the public side of a private test NAT.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# != 3 || -z ${BROWSER_PATH:-} ]]; then
  echo 'Set BROWSER_PATH and pass provider.so juice-include-dir libjuice.a' >&2
  exit 2
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cc Tests/webrtc-turn-fixture.c -I"$2" "$3" -pthread -o "$work/stun"
unshare -Urn bash -eu -s -- "$work" "$1" <<'NET'
export XTABLES_LOCKFILE=$1/lock
unshare -n sleep 60 &
export PUBLIC_PID=$!
trap 'kill "$PUBLIC_PID" "${server:-}" 2>/dev/null || true' EXIT
for i in {1..100}; do
  [[ $(readlink /proc/self/ns/net) != "$(readlink /proc/$PUBLIC_PID/ns/net)" ]] && break
  sleep .02
done
public() { nsenter -t "$PUBLIC_PID" -n -- "$@"; }
ip link set lo up
ip link add inside type veth peer name outside
ip link set outside netns "$PUBLIC_PID"
ip addr add 10.77.0.1/24 dev inside
ip link set inside up
ip route add default dev inside
ip route add local 192.0.2.3/32 dev lo
public ip link set lo up
public ip addr add 192.0.2.2/24 dev outside
public ip link set outside up
public ip route add default dev outside
# Static one-to-one translation. The public peer sees only 192.0.2.3.
iptables -t nat -A POSTROUTING -o inside -p udp -j SNAT --to-source 192.0.2.3
iptables -t nat -A PREROUTING -i inside -d 192.0.2.3 -p udp -j DNAT --to-destination 10.77.0.1
iptables -A INPUT -i inside -p udp -m conntrack --ctorigdst 10.77.0.1 -j DROP
iptables -A OUTPUT -o inside -p udp ! --dport 3478 -m conntrack --ctstate NEW -j DROP
export REAL_BROWSER=$BROWSER_PATH
export BROWSER_PATH=$1/chromium
cat >"$BROWSER_PATH" <<'WRAP'
#!/usr/bin/env bash
exec nsenter -t "$PUBLIC_PID" -n -- "$REAL_BROWSER" "$@"
WRAP
chmod +x "$BROWSER_PATH"
export TRTMP_TEST_TURN_PASSWORD=$(head -c 18 /dev/urandom | od -An -tx1 | tr -d ' \n')
nsenter -t "$PUBLIC_PID" -n -- "$1/stun" &
server=$!
unset TRTMP_TEST_TURN_PASSWORD
sleep .2
kill -0 "$server"
export ICE_SERVER=stun:192.0.2.2:3478 TRTMP_TEST_STUN=1 TRTMP_TEST_NUMERIC_HOST=1
if [[ ${RESTART:-0} == 1 ]]; then
  export TRTMP_TEST_SWITCH=$1/ready
  (
    for i in {1..300}; do
      if [[ -f $TRTMP_TEST_SWITCH ]]; then
        ip route add local 192.0.2.4/32 dev lo
        iptables -t nat -R POSTROUTING 1 -o inside -p udp -j SNAT --to-source 192.0.2.4
        iptables -t nat -R PREROUTING 1 -i inside -d 192.0.2.4 -p udp -j DNAT --to-destination 10.77.0.1
        public iptables -A OUTPUT -d 192.0.2.3 -p udp -j DROP
        public iptables -A INPUT -s 192.0.2.3 -p udp -j DROP
        exit 0
      fi
      sleep .05
    done
    exit 1
  ) &
  switch=$!
fi
node Tests/webrtc-client-probe.cjs --video "${TRTMP_CLIENT_PROBE:-Bin/linux/WebRtcClientProbe}" "$2"
if [[ -n ${switch:-} ]]; then wait "$switch"; fi
NET
