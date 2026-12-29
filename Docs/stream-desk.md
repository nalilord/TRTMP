# TRTMP Stream Desk

[Stream Desk](../Examples/StreamDesk.dpr) is a Delphi VCL test application for
Win64. Each route runs on its own worker, with one input, a browser page for
WebRTC viewers and an optional forwarding destination. Routes and credentials
live in memory for the current run.

## First run

1. Build with `bash build-delphi.sh Examples/StreamDesk.dpr Win64` from the
   repository root. The form is created in Pascal and needs no DFM.
2. Place the [x64 libdatachannel 0.25.0 provider](webrtc-provider-probe.md)
   beside `Bin\win64\StreamDesk.exe` as `datachannel.dll`, or use **Choose DLL**
   before starting any route. All routes need the provider. When moving the
   executable outside this checkout, copy [WebRtcGateway.html](../Examples/WebRtcGateway.html)
   beside it too.
3. Run **StreamDesk.exe** and click **Start route** on `live/test`. Wait for
   **Browser ready**. **Waiting for media** is normal before publishing.
4. Click **Copy token**, then **Open browser**. Paste the token and click
   **Publish**. The tab generates a moving pattern and a 440 Hz tone without
   requesting camera or microphone access.
5. Turn the volume down. Open a second tab at `http://127.0.0.1:18881/`,
   paste the same token and click **Watch**. Expect moving video, one viewer
   and two sessions. Open more viewer tabs to test fan-out.
6. **Stop** in the page ends that session. **Stop** in the desktop app
   releases the route. Stop before editing. **New route** assigns a fresh
   token and browser port. Use distinct names and ports for simultaneous tests.

Keep this on a trusted test machine. The HTTP and OBS listeners bind to
127.0.0.1. Anyone with the token can watch and, on a browser input, publish.
Copying credentials puts them on the Windows clipboard. WebRTC uses DTLS-SRTP.
The separate RTP/UDP option uses plain RTP and RTCP. RTMP and RTSP targets in
this example use unencrypted connections.

## External inputs and forwarding

Use H.264 baseline without B frames and frequent keyframes. Start the source
and wait for **Live** before clicking **Watch**. For video-only sources leave
the Opus option off. The app does no video transcoding.

| Input | Setup |
| --- | --- |
| OBS / RTMP | Select Custom in OBS. Use the displayed server (initially `rtmp://127.0.0.1:18882/live`) and **Copy OBS key**. Start streaming after starting the route. |
| RTSP camera | Enter an existing `rtsp://IPv4:port/path` and optional username and password in the separate fields. Transport uses interleaved TCP. Enable browser audio for Opus sources. |
| RTP / UDP | Select a local SDP with H.264 parameter sets, 127.0.0.1 and separate adjacent RTP/RTCP ports. For each media port P send from P+2 to P and send RTCP from P+3 to P+1. |

Every output retains WHEP playback at `/whep/live/<name>`. **Browser + RTMP**
publishes to the supplied application and stream URL. **Browser + RTSP**
uses ANNOUNCE and RECORD over TCP. Start a receiving server first.
**Browser + RTP** sends to loopback. With base port 5004 the first track
uses 5004/5005 and the second uses 5008/5009. The source ports are two higher
for each pair. Once live, choose **Copy RTP SDP**, save as `watch.sdp` and run

```sh
ffplay -protocol_whitelist file,udp,rtp watch.sdp
```

For AAC and Opus conversion across RTMP, install the
[optional FFmpeg 8 dependencies](webrtc-browser.md#optional-audio-conversion)
and build with

```sh
bash build-delphi.sh Examples/StreamDesk.dpr Win64 --with-ffmpeg -DTRTMP_AUDIO_FFMPEG
```

The standard build defaults to video-only OBS playback. For a conventional
RTMP receiver expecting AAC, use the conversion build or disable audio.

## Reading the monitor

- Media rate measures encoded payload arriving at the route. The chart shows
  roughly one minute. Video frames counts encoded video units since Start.
- Viewers counts connected WHEP peers. Forwarding clients are separate.
- RTT measures network round trips reported through RTCP. It does not measure
  capture-to-display latency. A dash means no report yet.
- WHIP video loss counts missing incoming packets. WHEP video loss is the
  latest receiver report's loss fraction for the interval. Repairs counts
  retransmissions. Route gaps and rejected sessions are separate counters.

## Automated checks

From the repository root build the hidden VCL harness and the RTSP server.
Use Windows Node with `playwright-core` installed. Set `BROWSER_PATH` to
Edge and `FFMPEG` to an FFmpeg executable with libx264, AAC and libopus.
Run the two Node commands from PowerShell.

```sh
bash build-delphi.sh Tests/StreamDeskSmoke.dpr Win64 -DSTREAMDESK_TEST
bash build-delphi.sh Examples/RtspServerConsole.pas Win64
```

```powershell
$dll = (Resolve-Path .\Bin\win64\datachannel.dll).Path
node Tests/webrtc-browser-smoke.cjs .\Bin\win64\StreamDeskSmoke.exe $dll
node Tests/stream-desk-interop.cjs .\Bin\win64\StreamDeskSmoke.exe $dll
```

Stop the default desktop route first so port 18881 is free. The second runner
uses local ports in 19831–19881. Append `obs`, `rtsp` or `rtp` to run a single
case. Add `--with-ffmpeg -DTRTMP_AUDIO_FFMPEG` to the harness build to check
AAC input conversion.

The Win64 tests exercise real Edge WHIP and WHEP sessions, monitor updates,
duplicate port rejection and independent route restart. The external cases
use FFmpeg as the publisher and decode 20 forwarded frames alongside WHEP
playback. RTMP with conversion and RTSP check a 660 Hz tone in Edge.
RTP covers H.264 video only. These tests use synthetic sources. Physical
cameras, the OBS desktop application and WAN traversal remain untested here.
