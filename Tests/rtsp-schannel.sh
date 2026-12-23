#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Temp
work=$(mktemp -d Temp/rtsp-schannel-XXXXXX)
trap 'rm -rf "$work"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
  -addext subjectAltName=IP:127.0.0.1 -addext extendedKeyUsage=serverAuth \
  -out "$work/server.pem" -keyout "$work/key.pem" 2>"$work/openssl"
openssl pkcs12 -export -in "$work/server.pem" -inkey "$work/key.pem" -passout pass: -out "$work/server.pfx"
"${WINDOWS_NODE:-node.exe}" Tests/rtsp-interop.cjs schannel Bin/win64/RtspServerConsole.exe \
  "$work/server.pfx" "$work/server.pem"
