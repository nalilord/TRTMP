# RTSP live streaming

The experimental RTSP 1.0 API shares the [media router](media-routing.md)
and [RTP engine](rtp-engine.md) with the other protocols. It supports one
selected audio track and one video track per session. The external tests use
H.264 with SDP parameter sets and Opus. A physical camera, AAC over RTSP,
RTSP 2.0, multicast, playback seeking and HTTP tunneling remain unverified
or outside the profile.

## Integration

- Build a `TRtspClientConfig` with `CreateDefault`, an explicit endpoint and
  an absolute path such as `/live/test`. Keep credentials out of the URL.
  Set RequiredTracks to [mkAudio, mkVideo] to wait for both before
  announcing a two-track source. The default allows single-track streams.
  The client accepts track controls on the configured origin. It rejects
  redirects. One request can be outstanding, with a default five-second
  deadline and a maximum of one challenge retry per request.
- For manual control, give `TRtspClient.Pull` a reserved `IMediaPublisher`
  or `Push` a fresh `IMediaSubscription`. Call `Pump` regularly on the same
  owner. Pull supports `Pause` and `Resume`. The client sends OPTIONS every
  15 seconds. Use `Stop` or free the client before releasing a reservation.
  A remote session timeout shorter than this keepalive needs a different
  interval.
- For automatic reconnection use `TRtspRouteLink.Create(Router, Path,
  Credential, Config, Push)`. Pump each link on its own owner. Pull reserves a
  new generation on every attempt. Push resubscribes at the live edge. Retry
  delay doubles from 250 ms to eight seconds and resets after ten seconds
  active. A missing push source is polled every 250 ms. Destroy the link to
  stop retries, including after persistent authorization failures.
- On the server, accept an `IRtmpConnection` and create one
  `TRtspServerSession` with the router, socket and `TRtspServerConfig`.
  Give it the absolute public root without a trailing slash and an
  application-authenticated credential. The router checks publish rights on
  ANNOUNCE and read rights on DESCRIBE and resume. The server has no built-in
  password database or wire challenge. The console allows only two fixture
  routes and provides no caller authentication. Keep it on loopback.
- Pump until false or an exception, then free the session. The default control
  idle timeout is 60 seconds. A failed SETUP closes the connection and releases
  the partial session. Dispose all sessions before the router. Each session
  serializes responses and interleaved packets, with at most 128 incoming
  messages per pump. Writes can block for two seconds. The console shares
  one thread for simplicity, so a stalled peer can delay other sessions.
- TCP uses the negotiated interleaved channel pairs. UDP requires an even
  base port, four private ports per session, a datagram factory, a numeric
  peer address and an explicit destination policy. Only the control peer
  may receive traffic. There is no automatic transport fallback.
- Set `TLS` for RTSPS. Connect through the [platform TLS factory](rtmps-tls.md)
  with verification enabled. Complete the server handshake before handing
  over the accepted connection. Use zero server base port and interleaving.
  Separate UDP is disabled in this mode. Basic requires verified TLS.
  Digest supports SHA-256 with qop auth and printable ASCII credentials
  without quotes or backslashes. It uses Delphi System.Hash or dynamically
  loaded Linux libcrypto.so.3. Legacy MD5 challenges are rejected.

## Reproduce

From the repository root, build both consoles and the parser test. Use
`bash build-delphi.sh <file> Win64` for Windows.

```sh
bash build-fpc.sh Examples/RtspRelayConsole.pas
bash build-fpc.sh Examples/RtspServerConsole.pas
bash build-fpc.sh Tests/RtspProtocolSmoke.pas
Bin/linux/RtspProtocolSmoke
node Tests/rtsp-interop.cjs server
MEDIAMTX=/path/to/mediamtx node Tests/rtsp-interop.cjs client
node Tests/rtsp-expiry.cjs
node Tests/rtsp-auth.cjs
node Tests/rtsp-interop.cjs tls
```

The Node tests use FFmpeg with libx264 and libopus. Set `FFMPEG` for a
nonstandard executable. On Win64 pass the corresponding EXE path after
the mode, or as the first argument for the expiry and authentication tests.
TLS mode uses OpenSSL CLI to issue a temporary certificate and runs both
Pascal consoles on Linux. In TLS mode the Pascal relay checks the temporary CA. For Schannel,
run `bash Tests/rtsp-schannel.sh` from WSL with WINDOWS_NODE pointing
to node.exe and Windows FFmpeg available to Node. This generates a
temporary PFX, verifies the server with Node and checks publish and play
using FFmpeg. The Schannel client uses system trust and rejects a custom
CA file. No fixture modifies the Windows trust store.
The fixture uses TCP ports 18554–18556 and UDP pairs starting at 18000,
18800 and 18900. Run these tests sequentially. The relay accepts
`TRTMP_RTSP_USER` and `TRTMP_RTSP_PASSWORD` for local tests. Leave them
unset for interoperability tests.

| Loopback evidence | FPC Linux x64 | Delphi Win64 |
| --- | --- | --- |
| FFmpeg publish and play via Pascal server, TCP and UDP | Pass | Pass |
| Pascal pull and push via MediaMTX 1.23.0, TCP and UDP | Pass | Pass |
| Duplicate CSeq, stale Session, illegal order, range rejection, pause/resume, RTP-Info | Pass | Pass |
| Denied routes, idle expiry, UDP port and route reuse | Pass | Pass |
| SHA-256 Digest response, retry bound and plaintext Basic refusal | Pass | Pass |
| Verified Basic and untrusted certificate rejection | Pass | Untested |
| RTSPS media | Pass | Server only |

Each media run checks 35 decoded frames and a 440 Hz tone. The server
example accepts `port duration-seconds [certificate private-key]`. The relay
takes `tcp|udp port [trusted-CA-file]`, pulls `/live/test` and pushes
`/live/return` for 6.5 seconds.

## Browser bridge

Append `--rtsp 18555` to the [browser gateway](webrtc-browser.md) command
before any `--counter` flag. Start the server console on that port. Feed
the server at `/live/test` with constrained baseline H.264 and Opus. Watch
`live/camera` via WHEP. A browser publishing to WHIP `live/test` is sent
to the server at `/live/return`. The browser fixture automates the server,
publisher, player and viewers.

```sh
node Tests/webrtc-browser-smoke.cjs --rtsp Bin/linux/WebRtcGatewayConsole /absolute/path/libdatachannel.so
```

The example keeps its RTSP and HTTP owners on one loop. Use separate
owners when a camera connection or reconnect could block other viewers.
