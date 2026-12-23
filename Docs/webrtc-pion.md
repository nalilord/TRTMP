# Optional Pion provider

Use this experimental backend to restart ICE on the existing WHIP or WHEP
resource. The default gateway still loads libdatachannel. The RTMP library
and offline tests need neither provider. The Pion build requires Go 1.24+
with cgo and a C compiler targeting the same architecture as the Pascal
application. Use a separate output directory or rebuild after switching
providers.

## Build and test

Run from the repository root. Supply a trusted absolute path to the
shared library. See [browser setup](webrtc-browser.md) for playwright-core
and BROWSER_PATH. On Linux x86-64 use

```sh
mkdir -p Bin/linux
(cd Providers/Pion && go mod verify && CGO_ENABLED=1 go build -buildmode=c-shared -o ../../Bin/linux/libtrtmppion.so .)
bash build-fpc.sh Examples/WebRtcGatewayConsole.pas -dTRTMP_WEBRTC_PION
bash build-fpc.sh Tests/WebRtcClientProbe.pas -dTRTMP_WEBRTC_PION
export RESTART=1 TRICKLE=1
node Tests/webrtc-browser-smoke.cjs Bin/linux/WebRtcGatewayConsole "$PWD/Bin/linux/libtrtmppion.so"
node Tests/webrtc-client-probe.cjs --video Bin/linux/WebRtcClientProbe "$PWD/Bin/linux/libtrtmppion.so"
```

For Delphi Win64 the tested cross build used Go 1.27.3 and Zig 0.15.2
in WSL. Run the same JavaScript fixtures with Windows Node, Edge, the
two .exe files and an absolute Windows path to the DLL.

```sh
mkdir -p Bin/win64
(cd Providers/Pion && GOOS=windows GOARCH=amd64 CGO_ENABLED=1 CC='zig cc -target x86_64-windows-gnu' go build -buildmode=c-shared -o ../../Bin/win64/trtmppion.dll .)
bash build-delphi.sh Examples/WebRtcGatewayConsole.pas Win64 -DTRTMP_WEBRTC_PION
bash build-delphi.sh Tests/WebRtcClientProbe.pas Win64 -DTRTMP_WEBRTC_PION
```

The [Go module](../Providers/Pion/go.mod) pins Pion WebRTC v4.2.30.
The Go runtime is included. The DLL imports Kernel32 and the Universal
CRT. Review the [Pion MIT license](https://github.com/pion/webrtc/blob/v4.2.30/LICENSE)
and retain required notices for all included dependencies when distributing.
No compiled provider ships here.

## Ownership and negotiation

[LoadPion](../Source/TRTMP.WebRTC.Provider.Pion.pas) loads one library
per process and checks the trtmp_pion_v1 entry point. Keep the Go runtime
loaded until process exit. One Pascal owner serializes calls per peer.
The [bridge](../Providers/Pion/main.go) copies byte buffers across the ABI,
keeps no Pascal pointers and closes the PeerConnection on release. Each
track accepts up to 256 waiting packets of at most 4096 bytes. Excess
packets are dropped. Pion owns ICE, DTLS and SRTP. An empty interceptor
registry leaves RTCP, NACK, jitter handling and pacing to Pascal. The
binding handles one H.264 and one Opus track in a single bundle.

After a normal 201 answer call TWebRtcClient.RestartIce on the owner
thread. The server also accepts a browser restart. Follow
[WHIP section 4.3.3](https://www.rfc-editor.org/rfc/rfc9725.html#section-4.3.3)
and [WHEP draft 05 section 4.5.3](https://www.ietf.org/archive/id/draft-ietf-wish-whep-05.html#section-4.5.3).
PATCH the existing Location with If-Match set to *, a new ufrag and
password, unchanged ICE options and candidates for the bundle tag.
The 200 response carries a complete ICE fragment and a new strong ETag.
Old candidate updates get 412. A malformed fragment fails before native
negotiation. A provider failure after applying an offer tears down the
resource. A failed outgoing restart also closes the client. Reconnect
with a new resource after errors or a WHEP counter-offer.

Both directions passed with trickle, H.264 and Opus in Chromium on Linux
and Edge on Win64. The Linux [TURN fixture](webrtc-clients.md#linux-turn-fixture)
also passed with the Pion client, relay-only and a wrong-password check.
These checks cover controlled test networks. They do not establish
production readiness, full consent/replay coverage or seamless handover.
