#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p Temp
work=$(mktemp -d Temp/convert-XXXXXX)
trap 'rm -rf "$work"' EXIT
ffmpeg -v error -f lavfi -i sine=frequency=440:sample_rate=44100:duration=2 \
  -c:a aac -f adts "$work/input.aac"
"${1:-Bin/linux/AudioConverterSmoke}" "$work/input.aac" "$work/output.aac"
ffmpeg -v info -i "$work/output.aac" -af atrim=start=0.25:end=1.75,astats \
  -f null - 2>"$work/levels"
awk '
  /Zero crossings rate:/ { hz=$NF * 24000; if (hz > 425 && hz < 455) good++ }
  /RMS level dB:/ { if ($NF > -40 && $NF < -3) audible++ }
  END { if (good < 2 || audible < 2) exit 1; print "AAC round trip PASS", hz, "Hz" }
' "$work/levels"
