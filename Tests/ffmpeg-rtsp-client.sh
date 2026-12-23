#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
: "${MEDIAMTX:?Set MEDIAMTX to a local MediaMTX executable}"
mkdir -p Temp
work=$(mktemp -d Temp/rtsp-client-XXXXXX)
server=
publisher=
relay=
cleanup() {
  for pid in "$relay" "$publisher" "$server"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
  done
  rm -rf "$work"
}
trap cleanup EXIT
cat >"$work/mediamtx.yml" <<'YAML'
rtspAddress: 127.0.0.1:18554
rtspTransports: [udp, tcp]
rtpAddress: 127.0.0.1:18000
rtcpAddress: 127.0.0.1:18001
moq: false
rtmp: false
hls: false
webrtc: false
srt: false
paths:
  all_others:
YAML
"$MEDIAMTX" "$work/mediamtx.yml" >"$work/server" 2>&1 &
server=$!
sleep .5
kill -0 "$server" || { cat "$work/server"; exit 1; }
ffmpeg -v error -re -f lavfi -i testsrc2=size=480x270:rate=20 -f lavfi \
  -i sine=sample_rate=48000:frequency=440 -t 45 -c:v libx264 -preset ultrafast \
  -tune zerolatency -profile:v baseline -level 3.1 -g 20 -c:a libopus -f rtsp \
  -rtsp_transport tcp rtsp://127.0.0.1:18554/live/test &
publisher=$!
sleep 1
for mode in tcp udp; do
  : >"$work/relay"
  Bin/linux/RtspRelayConsole "$mode" 18554 >"$work/relay" 2>&1 &
  relay=$!
  for ((i=0;i<100;i++)); do
    if grep -q Ready "$work/relay"; then break; fi
    sleep .05
  done
  grep -q Ready "$work/relay" || { cat "$work/relay"; tail "$work/server"; exit 1; }
  timeout 10 ffmpeg -v error -rtsp_transport "$mode" -analyzeduration 500000 -threads 1 \
    -i rtsp://127.0.0.1:18554/live/return -map 0:v:0 -frames:v 35 -f framemd5 \
    "$work/$mode.video" -map 0:a:0 -ac 1 -ar 48000 -t 1.5 -f s16le "$work/$mode.audio"
  wait "$relay" || { cat "$work/relay"; exit 1; }
  relay=
  cat "$work/relay"
  [[ $(grep -c '^0,' "$work/$mode.video") -eq 35 ]]
  ffmpeg -v info -f s16le -ar 48000 -ac 1 -i "$work/$mode.audio" -af astats -f null - 2>"$work/levels"
  awk '/Zero crossings rate:/ { hz=$NF * 24000; if (hz > 425 && hz < 455) ok++ }
       END { if (!ok) exit 1; print hz, "Hz" }' "$work/levels"
  echo "RTSP client $mode PASS"
done
