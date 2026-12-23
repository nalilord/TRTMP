# WebRTC browser loopback

The [console](../Examples/WebRtcGatewayConsole.pas) serves a
[local web page](../Examples/WebRtcGateway.html), receives a WHIP publisher
and sends the same encoded stream to independent WHEP viewers. This is a
development example with a single loopback HTTP listener, one authorized
default route and a shared test credential. Keep it on loopback. The media path
uses ICE and DTLS-SRTP through the optional native provider.

## Run locally

1. Build with `bash build-delphi.sh Examples/WebRtcGatewayConsole.pas Win64`
   or `bash build-fpc.sh Examples/WebRtcGatewayConsole.pas`. No provider is
   needed for compilation.
2. Install the exact x64 libdatachannel 0.25.0 build described in the
   [provider notes](webrtc-provider-probe.md). Create a private file outside
   the repository containing a random single-line bearer token of at least
   16 characters. The page uses this token only for the current session.
3. From the repository directory supply the absolute library path, token
   file, page and port. For example, on Linux run

   ```sh
   ./Bin/linux/WebRtcGatewayConsole /opt/rtc/libdatachannel.so /path/to/token Examples/WebRtcGateway.html 18881
   ```

   On Windows use `Bin\win64\WebRtcGatewayConsole.exe` and an absolute DLL
   path. Open `http://127.0.0.1:18881/` in Edge, enter the token and choose
   **Publish**. This generates video and a 440 Hz tone without using a camera
   or microphone. Open another tab at the same address, enter the token and
   choose **Watch**. Set a low listening volume first. Use **Stop** to delete
   a session. The console accepts an authenticated POST to `/shutdown`.

Append two ports to enable the RTMP bridge, for example `18882 18883`.
Publish baseline H.264 without B frames to `rtmp://127.0.0.1:18882/live`
with stream key `camera?token=<token>`. Select **Watch RTMP video** in
the browser. Start a listening receiver at
`rtmp://127.0.0.1:18883/live/browser` before publishing from the page.
The default build deliberately selects only the browser video. A third port
enables direct relay of the RTMP input to `/live/direct` on that port.
Use disposable credentials since local processes may see the publisher URL.

## Optional audio conversion

The [audio interface](../Source/TRTMP.Core.Audio.pas) has no native
dependencies. To use [FFmpeg audio](../Source/TRTMP.FFmpeg.Audio.pas)
install the optional TRadioPlayer headers and matching x64 FFmpeg 8
libraries, including swresample, the native AAC encoder and libopus.
Compile the gateway with one of these commands.

```sh
bash build-fpc.sh Examples/WebRtcGatewayConsole.pas --with-ffmpeg -dTRTMP_AUDIO_FFMPEG
bash build-delphi.sh Examples/WebRtcGatewayConsole.pas Win64 --with-ffmpeg -DTRTMP_AUDIO_FFMPEG
```

In this build, include AAC-LC on the RTMP input and choose **Watch RTMP
audio and video**. The ingress worker converts AAC to Opus once per source
generation for all viewers. The direct RTMP relay keeps its source packets.
The output to `/live/browser` converts Opus to AAC. To integrate elsewhere
pass a factory in `TRtmpBridgeConfig.AACToOpus` or to the final parameter
of `TMediaToRtmpSink.Create`. Create a separate converter for each generation
and output profile. A missing required converter raises EMediaAudio via
`RequireAudioConverter`. The unconfigured bridge still supports passthrough.

The converter produces 48 kHz stereo at 96 kbit/s, anchors each new
configuration to its first input PTS and advances timestamps by sample
count. It reopens on a new revision or a discontinuity. Limits include
5,760 decoded samples per frame, 12,288 queued samples and 16 output
packets per call. DelaySamples reports encoder priming. Call Finish to
collect delayed packets for finite streams. Live teardown discards the
tail after disconnect. Linux headers with 32-bit size_t on x64 require
an adjustment for the four crop fields before AVFrame.ch_layout. The
adapter checks the adjusted offset against the FFmpeg 8 x64 layout.

Build `Tests/AudioConverterSmoke.pas` with `--with-ffmpeg` and run
`bash Tests/audio-converter-smoke.sh` from the project root. Supply the
Win64 executable as the first argument when running that build under WSL.
Both builds converted a two-second 44.1 kHz mono AAC fixture to Opus and
back to AAC with a measured 440.3 Hz tone. The encoders reported delays
of 312 and 1,024 samples respectively.

## Library integration

- Load one [provider](../Source/TRTMP.WebRTC.Provider.LibDataChannel.pas)
  with `LoadDataChannel` and retain it across peers. Each peer also holds
  its own reference. The x64 binding checks symbols and keeps fingerprint
  verification enabled. Supply only trusted native library paths.
- Construct [TWebRtcEndpoints](../Source/TRTMP.WebRTC.Endpoints.pas) with
  the [media router](media-routing.md), provider and endpoint config.
  Serialize Handle and Pump on one owner thread. Supply a monotonic clock in
  milliseconds and the corresponding 64-bit NTP wall time to Pump. The
  application owns HTTP framing, TLS, allowed origins and authorization.
  Keep the router alive until after destroying the endpoints.
- POST an `application/sdp` offer to `/whip/live/test` or `/whep/live/test`.
  By default the browser gathers candidates before POST and explicitly signals
  `rtcp-mux-only` for its bundled media. Successful setup returns 201,
  an SDP answer and the opaque session URL. DELETE uses the same bearer.
  With `WhepCounterOffer` enabled (console suffix `--counter`), WHEP
  instead returns 406 with an SDP offer and Location per draft-05. The
  player rolls back its offer and PATCHes its SDP answer within 30 seconds.
  A successful PATCH returns 204. All requested tracks must be available.
  The gateway releases disconnected, failed and inactive sessions.
- Append `?trickle` to the page URL to POST before gathering completes.
  The gateway returns an opaque strong ETag. Send the bundled track's
  candidates as `application/trickle-ice-sdpfrag` with that tag in If-Match.
  The [ICE handler](../Source/TRTMP.WebRTC.Ice.pas) checks the bundle
  tag and credentials, deduplicates candidates and limits each generation
  to 64 candidates. Missing and stale tags return 428 and 412 respectively.
  Successful updates return 204 without a new tag. The default provider
  returns 422 for ICE restarts. The [Pion bridge](webrtc-pion.md) supports
  a restart on the existing resource.
  The server always gathers its own candidates before responding.
- [Peer connections](../Source/TRTMP.WebRTC.PeerConnection.pas) exchange
  authenticated plaintext RTP with the provider. The Pascal engine handles
  H.264 and Opus depacketization, in-band parameter sets, per-viewer RTP
  numbering, reports, retransmission and keyframe feedback. Subscribe only
  once the required track configurations have arrived.

## Verification and limits

The [signaling smoke](../Tests/WebRtcSignalingSmoke.pas) runs without native
dependencies. For the [browser smoke](../Tests/webrtc-browser-smoke.cjs),
use the Node, Playwright and Edge environment described in the
[provider notes](webrtc-provider-probe.md) and run from the project root.

```sh
node Tests/webrtc-browser-smoke.cjs /absolute/path/WebRtcGatewayConsole /absolute/path/libdatachannel.so
```

The Windows Node runner also accepts `wsl.exe -d Gentoo --` before the two
Linux paths when the project directory is shared. The harness binds port
18881 by default, creates a disposable token under Temp and shuts down its
gateway. It tests authorization, malformed offers, a real DTLS fingerprint
mismatch, duplicate publisher rejection, two viewers, a viewer rejoin and
continued decoding on the other viewer. It checks the returned audio peak,
video frame counts and codec names. Both Delphi 37 Win64 and FPC 3.2.2
Linux passed with Edge on 2026-12-23.

Place `--rtmp` before the executable to include FFmpeg input, output and
relay checks on the next three ports. Supply an FFmpeg build with libx264
on PATH or set FFMPEG. Add `--counter` after `--rtmp` to test the WHEP
counter-offer. Both flows passed on both targets with the gateway reporting
zero remaining sessions. In the counter-offer run Edge decoded 100 camera
frames on Linux and 98 on Win64. FFmpeg decoded 60 browser frames on each
target while the direct relay advanced.

For the optional audio build run the same harness with `--rtmp --audio`.
It checks the 660 Hz source in Edge and in the direct relay plus the
440 Hz browser source decoded from the AAC output. With one FFmpeg decoder
thread the latest video and audio presentation timestamps on the browser
return were 13 ms apart on Linux and 9 ms on Win64 in one run. This check
has a 250 ms limit and measures a snapshot of decoder progress. Measuring
end-to-end lip sync and long-term drift still requires a synchronized
audio and video marker.

Set `TRICKLE=1` for the browser smoke to exercise conditional updates
and issue overlapping candidate PATCH requests. On both targets two
valid updates returned 204 and the stale one returned 412 while browser
playback continued. The example uses
a synchronous HTTP adapter and gathering may stall other sessions. Its
H.264 checks target Constrained Baseline level 3.1 with packetization mode
1, dynamic payload IDs 96 through 127 and one stream per kind. Simulcast
and video reordering are outside this demo. See [gateway test results](gateway-coverage.md) for timing,
network impairment and remaining release checks.

Call `Endpoints.Snapshot(Index)` on its owner thread for the canonical
path, direction, connection state, packet and byte totals, feedback,
per-track RTT, pacing ceiling and receive statistics. Publishing sessions
also include route statistics. Indexes change on session removal. The
snapshot excludes session URLs, authorization and ICE credentials.
Endpoints.Stats counts accepted and rejected publisher and viewer POSTs,
including pending counter-offers as admissions. Closed counts deletions,
expired offers, failed negotiation, first-media and idle deadlines, peer
termination and pump errors separately. LastReason and LastPeer describe
the last removed session and its final pump counters. Use the active
snapshot for per-track receive statistics. Sent and received PLI and NACK
counts distinguish feedback from packets actually retransmitted.

## OBS publisher on Linux

With the audio build, a disposable X display, OBS Studio and the browser
dependencies above, run the following from the repository root. Set
RTC_LIB to the absolute path of the tested library. The fixture uses a
fresh HOME and XDG_CONFIG_HOME under Temp, a generated scene, no capture
devices and the [OBS streaming launch option](https://obsproject.com/kb/launch-parameters).
Use a dedicated test session with no other OBS instance running.

```sh
export TRTMP_OBS_PATTERN="$PWD/Temp/pattern.mkv"
ffmpeg -f lavfi -i testsrc2=size=480x270:rate=20 -f lavfi \
  -i sine=frequency=660:sample_rate=44100 -t 10 -c:v libx264 -preset ultrafast \
  -c:a pcm_s16le "$TRTMP_OBS_PATTERN"
TRTMP_OBS="$(command -v obs)" node Tests/webrtc-browser-smoke.cjs \
  --rtmp --audio Bin/linux/WebRtcGatewayConsole "$RTC_LIB"
```

The test used Debian OBS 30.2.3.1-3 under Xvfb in a disposable Linux
filesystem and network namespace, with the [profile](../Tests/webrtc-obs-source.cjs)
and generated file copied inside. OBS published H.264 baseline with
a one-second GOP and 128 kb/s AAC. OBS logged a client signature mismatch
during the simple RTMP handshake, then connected. Chromium decoded 104
camera frames. FFmpeg decoded 144 direct relay frames with a 660 Hz tone
and 88 browser return frames with a 440 Hz tone. The gateway ended with
zero HTTP sessions. This covers synthetic media through OBS custom RTMP.
Omit `--audio` and use the default build to request only video from
the camera route. That run decoded 94 camera frames, 134 direct relay
frames and 72 return frames. Physical cameras and Windows OBS still need
separate testing.
