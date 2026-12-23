# Gateway test results

These are development checks run on 2026-12-23. Keep the optional native
WebRTC backend on test networks while the release checks below remain open.
The [plan](rtp-rtsp-webrtc-plan.md) describes the intended scope. Each entry
below identifies a tested combination. A single passing row does not imply
all combinations of its codecs and transports work.

## Compatibility

The targets were FPC 3.2.2 x86-64 on Gentoo WSL and Delphi 37 Win64.
The browser peers were Edge on Windows and headless Chromium on Linux.
WebRTC used [libdatachannel 0.25.0](webrtc-provider-probe.md) unless
a row specifies the optional Pion backend.
The Linux media tool was FFmpeg 8.1.3. The Windows interoperability
fixture used the FFmpeg binary from @ffmpeg-installer/win32-x64.
The optional audio converter uses FFmpeg 8 libraries on both platforms.

| Test | Linux | Win64 | Evidence |
| --- | --- | --- | --- |
| [RTMP media bridge](media-routing.md) | Pass | Pass | Header revisions, timestamps, generation ownership, slow viewer eviction |
| [RTP over UDP](rtp-engine.md) | Pass | Pass | FFmpeg send and receive, IPv4 and IPv6, H.264, Opus and AAC-LC, separate RTCP and independent mux test |
| [RTSP client and server](rtsp.md) | Pass | Pass | Pull, push, publish and play with interleaved TCP and separate UDP, FFmpeg and MediaMTX |
| Verified RTSPS interleaving | Pass | Server only | Test CA, H.264 and Opus, untrusted rejection on Linux |
| [WHIP ingest and WHEP playback](webrtc-browser.md) | Pass | Pass | Two independent viewers, rejoin, wrong fingerprint and credentials, overlap and stale ETag |
| [WHEP pull and WHIP push](webrtc-clients.md) | Pass | Pass | Independent browser endpoint, redirect and counter-offer, H.264 and Opus |
| [Pion ICE restart](webrtc-pion.md) | Pass | Pass | Both WHIP and WHEP clients and servers, stale tags, trickle and continued media |
| RTMP to WHEP and WHIP to RTMP | Pass | Pass | Video-only and optional AAC/Opus conversion, different test tones and ongoing direct relay |
| [OBS to WHEP](webrtc-browser.md#obs-publisher-on-linux) | Pass | Untested | Generated media, video-only and AAC to Opus. A direct RTMP relay and WHIP return ran concurrently |
| RTSP to WHEP and WHIP to RTSP | Pass | Pass | FFmpeg camera and player, browser tone and decoded frames in each direction |
| RTP to RTMPS to RTP | Pass | Untested | Linux FFmpeg decoded 45 frames, 440.26 Hz Opus and 441.36 Hz AAC in separate runs |
| [Forced TURN](webrtc-clients.md#linux-turn-fixture) | Pass | Pion only | Linux tested both providers, host-to-relay with direct UDP blocked and rejected credentials. Win64 libdatachannel WHEP disconnected on loopback |
| [STUN and static NAT](webrtc-clients.md#stun-and-network-changes-on-linux) | Pass | Untested | Both clients on both providers. Live remapping with Pion |
| Duplicate packets and consent expiry | Pass | Untested | Isolated Linux network, see below |
| Repeated viewer joins | Pass | Pass | 100 replacements with another viewer decoding, then a new publisher and viewer |
| Three-viewer timing | Measured | Untested | Synthetic markers, proposed release targets still open |

Run `bash smoke-test.sh --skip-sfml` from the repository root for the offline
checks, local sockets, FFmpeg and RTMPS regression tests and Delphi builds.
The existing relay matrix was also exercised separately. A fresh
source-only copy with no ThirdParty, Bin or Units tree built both RTSP
consoles, RtpLoopbackConsole, WebRtcGatewayConsole and WebRtcClientProbe
on both targets. The optional
browser and network fixtures require the dependencies in the linked pages.
Use `node` with playwright-core, set BROWSER_PATH to the browser executable,
and supply absolute provider paths. Run from the repository root with a
writable Temp directory. Use a separate machine or disposable network for
tests involving ICE. No credentials or raw session descriptions are needed
in the result logs.

## Browser lifetime and timing

```sh
GATEWAY_CYCLES=100 node Tests/webrtc-browser-smoke.cjs Bin/linux/WebRtcGatewayConsole /absolute/path/libdatachannel.so
node Tests/gateway-soak.cjs Bin/linux/WebRtcGatewayConsole /absolute/path/libdatachannel.so
```

The reconnect fixture used the original 640×360 source. Each new viewer
had to decode video and detect the 440 Hz tone while the second viewer's
frame counter increased. The initial Linux sample was 17,292 KiB RSS,
16 threads and 9 file descriptors. At cycle 100 it was 19,076 KiB,
16 threads and 9 descriptors. The checks allow growth of 64 MiB, five
threads and eight descriptors relative to the warm sample. Windows covered
functional continuity only. Both reported zero sessions at shutdown.
The samples do not establish a leak-free long-term memory bound.

The timing fixture uses port 18885, one publisher and three viewers in
Chromium 158.0.8127.0 on an Intel Core i9-10900X. It caps the publisher at
2 Mb/s and 1280×720 at 30 fps. The console requests a keyframe each second
when TRTMP_GATEWAY_BENCHMARK is set by the test. The browser controls
actual encoder output. Set SOAK_SECONDS for shorter diagnostic runs.

The canvas embeds the low 24 bits of local wall-clock milliseconds. A video
frame callback samples the rendered marker, excluding two startup seconds.
First frame is measured from observed peer connectivity. A flash and tone
start together every two seconds. Each observed flash after the first is
paired with the nearest Web Audio onset. This is a browser-level estimate
with a 10 ms audio poll and frame scheduling error. It cannot measure
physical speaker/display timing or distinguish a missing pair from a very
large skew. The script checks measurement integrity and liveness. Compare
the reported values to the proposed targets separately.

The first ten-minute run preceded adaptive pacing. All four sessions
remained connected, the publisher encoded 607 keyframes and the gateway
returned to zero sessions. Some development tests ran concurrently.

| Viewer | Decoded frames | First frame ms | Delay p95 ms | Absolute skew p95 ms | Worst skew ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 18,015 | 11 | 297 | 35 | 269 |
| 2 | 18,012 | 44 | 76 | 55 | 111 |
| 3 | 17,998 | 230 | 64 | 83 | 105 |

An early 45-second adaptive run stayed connected but had 664–779 ms
p95 delay and 497–606 ms p95 absolute skew. The proposed 500 ms p95
delay and 80 ms absolute skew limits are not release guarantees.

The second ten-minute run enabled feedback pacing, cleared the provider's
send-only discard callback and set a separate 150 ms startup keyframe age.
It preceded the change that also counts repaired loss. The publisher encoded
607 keyframes. All three viewers stayed connected, and teardown again
reported zero sessions. The first viewer's cumulative average browser
jitter-buffer delays ended at 36 ms for audio and 33 ms for video.

| Viewer | Decoded frames | First frame ms | Delay p95 ms | Absolute skew p95 ms | Worst skew ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 17,996 | 289 | 81 | 117 | 761 |
| 2 | 17,999 | 11 | 91 | 152 | 468 |
| 3 | 17,985 | 108 | 88 | 134 | 632 |

First-frame and p95 video delay met the proposed targets in this run.
**A/V skew missed the target for every viewer in that run.**

The third ten-minute run used a shared sender clock anchor, video overload
handling and two skew measurements. The original poll-based p95 skew was
67, 79 and 66 ms. The presentation estimate below maps audio onset samples
through AudioContext.getOutputTimestamp and compares them with
expectedDisplayTime from the video frame callback. It excludes partial
first and last periods and pairs each tone once within a one-second window.
Each viewer had 299 complete pairs and zero missing matches. The publisher
encoded 607 keyframes and all sessions closed. Other builds ran concurrently.

| Viewer | Timed frames | First frame ms | Delay p95 ms | Presentation skew p95 ms | Worst ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 17,938 | 276 | 110 | 47.6 | 76.6 |
| 2 | 17,938 | 15 | 86 | 66.2 | 117.1 |
| 3 | 17,924 | 128 | 100 | 35.3 | 60.8 |

All three p95 estimates fell below 80 ms. The second viewer exceeded
80 ms on individual pairs. The measurements still exclude physical
display and speaker latency.

## Isolated Linux tests

```sh
bash Tests/webrtc-consent-smoke.sh /absolute/path/libdatachannel.so
bash Tests/gateway-impairment.sh /absolute/path/libdatachannel.so
```

These fixtures require user and network namespaces, iproute2 with netem
and iptables for the consent test. All network changes run inside unshare.
The duplicate test configured 100% duplication on private loopback. The
raw consumer received 300 audio and 121 video packets with no repeated RTP
sequences. This covers identical duplicate suppression only. The consent
test dropped browser STUN success responses after media started, leaving
other traffic intact. The provider closed at 34.6 seconds from startup
after 1,731 audio packets. The separate TURN test also needs a C compiler
and libjuice.

The impairment fixture targets the first viewer alone for eight seconds
with 8% random loss, 15 ms delay and a 700 kbit/s ceiling. One run dropped
45 packets. The pacing limit for that viewer fell from 4 Mb/s to 125 kb/s
and recovered above 1 Mb/s. The other two remained at 4 Mb/s. At 45 seconds
the affected viewer had decoded 1,134 frames and the others 1,344 and 1,329.
This check exercises feedback and isolation. It does not certify performance
on the public Internet.

Set TRTMP_TEST_STALL=1 for the outage variant. After four seconds it
dropped all UDP packets to one viewer port for the rest of the 45-second
test. The fixture counted 2,060 drops. The gateway expired that session
while the two healthy viewers recorded 1,298 and 1,283 timed frames.
Deleting the expired resource returned 404 and the run ended at zero
sessions. A separate 8% loss run with the overload policy passed the
per-viewer rate checks with 52 drops.

## Cancellation

[ControlCancellationSmoke](../Tests/ControlCancellationSmoke.pas) connects to
a silent loopback listener on the first available port from 19876 to 19895.
It cancels a plain RTSP request, an HTTP POST and both stalled TLS handshakes
after 200 ms. FPC and Delphi returned within the two-second limit. Set
TRtspClientConfig.Cancellation or pass an IRtmpConnectCancellation to
TWebRtcHttpClient.Create. Use a thread-safe token. A custom factory must
provide the matching cancelable interface. The standard clients check
between writes and poll reads at up to 50 ms intervals. A write in progress
still has its own deadline. Stop scheduling retries when cancelling a link.

Run [WebRtcLifetimeSmoke](../Tests/WebRtcLifetimeSmoke.pas) separately with
three arguments. Use the provider name (datachannel or pion), its absolute
library path and the absolute path of a trusted unrelated shared library.
Tests used libm on Linux and version.dll on Windows. The probe checks missing
and incompatible libraries and closes paired peers after allocation, track
binding, starting and finishing gathering, setting remote offers, creating
answers, applying answers and connecting. Pion also covers a pending restart.
It calls Close twice and checks the closed state. A warmup pass exercises
all phases before three batches of 100 cancellations.

- Linux FPC with heap tracing held four file descriptors for libdatachannel
  and six for Pion in all batches. Pion returned to one Go goroutine.
- Win64 libdatachannel used 232 process handles after each batch, falling
  to 158 after provider release. The [UDP owner table](https://learn.microsoft.com/en-us/windows/win32/api/iphlpapi/nf-iphlpapi-getextendedudptable)
  showed one endpoint while loaded and zero after provider release.
- Win64 Pion **failed the strict handle stability check** with 281, 291 and
  303 handles. Each batch ended with one Go goroutine. Runtime thread counts
  were 19, 20 and 21. GOMAXPROCS=2 reduced counts to 195, 195 and 199
  handles and eight threads. These measurements do not explain all handle
  growth. A separate run with explicit UDP inspection found zero remaining
  UDP endpoints after each batch, with 193, 197 and 197 handles. The Go
  shared runtime stays loaded until exit.

## Remaining checks

- Verify Windows OBS and a physical camera separately. The automated publishers
  use generated media. Test external HTTPS services, additional browser
  engines, Win64 libdatachannel TURN and a real network change.
- Repeat Pion restart on a physical network and check recovery after
  provider errors. The default libdatachannel binding rejects restart.
- Check every handshake cancellation point, more replay and consent cases,
  sustained overload, cross-route isolation and return of all native resources
  to baseline. Repeat on a clean checkout and idle target hardware.
- Verify timing with synchronized physical output and longer impaired runs.
  Complete the release review before advertising a production backend.
