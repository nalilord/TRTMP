#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Temp
work=$(mktemp -d Temp/rtp-XXXXXX)
gateway=
receiver=
cleanup() {
  if [[ -n "$gateway" ]]; then kill "$gateway" 2>/dev/null || true; fi
  if [[ -n "$receiver" ]]; then kill "$receiver" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
port=${RTP_PORT:-19868}
host=${RTP_HOST:-127.0.0.1}
case $host in
  127.0.0.1) address=$host ;;
  ::1) address='[::1]' ;;
  *) exit 2 ;;
esac
bridge=()
flags=()
if [[ ${RTP_RTMPS:-0} == 1 ]]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost -addext subjectAltName=IP:127.0.0.1 \
    -out "$work/cert.pem" -keyout "$work/key.pem" 2>"$work/openssl"
  bridge=("$work/cert.pem" "$work/key.pem" 19867)
  flags=(-flags +global_header)
fi
for codec in h264 opus aac; do
  case $codec in
    h264)
      source=(testsrc2=size=480x270:rate=20 -c:v libx264 -preset ultrafast -tune zerolatency -g 20 "${flags[@]}")
      sink=(-map 0:v:0 -frames:v 45 -f framemd5)
      ;;
    opus|aac)
      encoder=aac
      if [[ $codec == opus ]]; then encoder=libopus; fi
      source=(sine=frequency=440:sample_rate=48000 -c:a "$encoder")
      sink=(-map 0:a:0 -ac 1 -ar 48000 -t 2 -f s16le)
      ;;
  esac
  url="rtp://$address:$port?localrtpport=$((port+2))&localrtcpport=$((port+3))&pkt_size=1100"
  opts=(-f lavfi -i "${source[@]}" -payload_type 97 -ssrc 1234 -f rtp)
  "${FFMPEG:-ffmpeg}" -v error "${opts[@]}" -sdp_file "$work/in.sdp" -t 0 "$url"
  # Older FFmpeg releases prepend a display label to -sdp_file.
  sed -i '1{ /^SDP:$/d; }' "$work/in.sdp"
  rm -f "$work/out.sdp"
  : >"$work/log"
  "${RTP_GATEWAY:-Bin/linux/RtpLoopbackConsole}" "$work/in.sdp" "$work/out.sdp" "${bridge[@]}" >"$work/log" 2>&1 &
  gateway=$!
  for ((i=0;i<100;i++)); do
    if grep -q Ready "$work/log"; then break; fi
    sleep .03
  done
  grep -q Ready "$work/log" || { cat "$work/log"; exit 1; }
  timeout 12 "${FFMPEG:-ffmpeg}" -v error -protocol_whitelist file,udp,rtp -analyzeduration 300000 \
    -probesize 32768 -i "$work/out.sdp" "${sink[@]}" "$work/$codec" &
  receiver=$!
  sleep .3
  "${FFMPEG:-ffmpeg}" -v error -re "${opts[@]}" -sdp_file "$work/sent.sdp" -t 4 "$url"
  wait "$gateway" || { cat "$work/log"; exit 1; }
  gateway=
  cat "$work/log"
  wait "$receiver"
  receiver=
  if [[ $codec == h264 ]]; then
    [[ $(grep -c '^0,' "$work/$codec") -eq 45 ]]
  else
    ffmpeg -v info -f s16le -ar 48000 -ac 1 -i "$work/$codec" -af astats -f null - 2>"$work/levels"
    awk '/Zero crossings rate:/ { hz=$NF * 24000; if (hz > 425 && hz < 455) ok++ }
         END { if (!ok) exit 1; print hz, "Hz" }' "$work/levels"
  fi
  echo "RTP $codec $host PASS"
  port=$((port+8))
done
