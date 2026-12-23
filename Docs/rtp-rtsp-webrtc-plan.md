# RTP, RTSP and WebRTC implementation plan

**Status** — Experimental implementations and test results are available
for steps 0 through 7. Start with the [compatibility matrix](gateway-coverage.md)
for passes, failures and remaining release checks. In particular, Win64 Pion
handle growth and libdatachannel relay-only failures remain open. No
production WebRTC backend has been selected.

See the [provider probe](webrtc-provider-probe.md), [Pion bridge](webrtc-pion.md),
[media routing API](media-routing.md), [RTP engine](rtp-engine.md),
[browser loopback](webrtc-browser.md), [WHIP and WHEP clients](webrtc-clients.md)
and [RTSP profiles](rtsp.md). The design below describes the target.
[Current Status](current-status.md) summarizes tested capabilities.

**First demonstration** — Publish H.264 and Opus from one browser to TRTMP via
WHIP and play the same stream in a second browser via WHEP. While that runs,
publish a separate H.264 stream from OBS via RTMP and watch it in a browser.
Disconnect either viewer without interrupting the publishers or the RTMP relay.
This tests both WebRTC directions early, before building a full RTSP server.

## What applications will be able to do

Each row describes media direction from TRTMP's point of view. A single process
can receive and deliver at the same time. WHIP and WHEP use separate sessions.

| Interface | Receive into TRTMP | Deliver from TRTMP |
| --- | --- | --- |
| RTP/RTCP | Bind a UDP receiver with configured tracks or an SDP description | Send paced unicast RTP and export SDP for a receiver |
| RTSP client | Pull a camera or live stream with PLAY | Push to a recording server with ANNOUNCE and RECORD |
| RTSP server | Accept a publisher using ANNOUNCE and RECORD | Serve live players using DESCRIBE and PLAY |
| WebRTC HTTP endpoint | Accept a WHIP publisher | Serve a WHEP viewer |
| WebRTC HTTP client | Subscribe to another service's WHEP endpoint | Publish to another service's WHIP endpoint |
| RTMP/RTMPS bridge | Consume existing server publish events | Feed the existing relay client or a dedicated playback buffer |

Expose the peer connection separately for applications that supply their own
signaling. A single two-way call, conferencing, mixing, simulcast and data
channels are outside the first streaming release. Start with one selected
video track and one selected audio track per route, including single-kind
streams. Multiple independent routes and viewers are in scope.

## Delivery order

| Step | Depends on | Deliverable and completion check |
| --- | --- | --- |
| [0. Provider](#step-0-prove-the-webrtc-backend) | Existing build | Prove a WebRTC provider can exchange media with a browser on Win64 Delphi and Linux FPC. Record gaps before choosing a backend. |
| [1. Bridge](#step-1-connect-the-existing-pipeline) | Existing pipeline | Round-trip encoded access units through RTMP adapters in memory and leave the existing relay byte-exact. |
| [2. RTP](#step-2-implement-the-rtp-and-rtcp-engine) | 1 | Packetize and receive H.264 and Opus with deterministic RTP, RTCP, loss and timing tests. |
| [3. Browser demo](#step-3-receive-whip-and-deliver-whep-in-the-same-gateway) | 0, 2 | Run the two-browser demonstration and bridge video in both directions between RTMP and WebRTC. |
| [4. WebRTC clients](#step-4-complete-webrtc-clients-and-audio-delivery) | 3 | Add both HTTP client roles, audio conversion and recovery. Verify all four WebRTC roles against independent peers. |
| [5. UDP](#step-5-standalone-rtp-over-udp) | 2 | Deliver standalone RTP/RTCP over UDP, SDP files and AAC. Test receive and send with external tools. |
| [6. RTSP](#step-6-rtsp-client-and-server) | 5 | Deliver all four RTSP roles, first over interleaved TCP, then UDP. Verify stream isolation and recovery. |
| [7. Release](#step-7-release-evidence) | 4, 6 | Exercise cross-protocol routes under load and publish a tested compatibility matrix. |

Steps 0 and 1 can proceed independently. Prioritize the browser demonstration.
Standalone UDP and RTSP can proceed after step 2 if provider work takes longer.
Keep each step independently buildable. Ship a role only after its own
interoperability and shutdown checks pass.

## Architecture and ownership

Keep units directly under `Source/` and follow [Unit Namespaces](unit-namespaces.md).
The existing RTMP units remain usable without any new protocol, SDK, HTTP
framework, FFmpeg or renderer. Put format conversion at the edges.

```text
RTMP publisher -> TRtmpServer.PacketSink -> FLV reader --------+
RTP/UDP or RTSP transport -> RTP receiver -> depacketizer -----+--> route
WebRTC peer -> authenticated RTP -> depacketizer --------------+     |
                                                                     |
RTMP relay or playback <- TRtmpCircularBuffer <- FLV writer <--------+
RTP/UDP or RTSP transport <- RTP sender <- packetizer <--------------+
WebRTC peer <- protected by provider <- packetizer <-----------------+
```

A route carries complete encoded access units, such as a video picture or an
Opus packet. Preserve the existing direct RTMP-to-RTMP path for byte-exact
relay of metadata, Enhanced RTMP headers and auxiliary tracks.

| Proposed units | Responsibility |
| --- | --- |
| `TRTMP.Core.Media`, `TRTMP.Core.Routing` | Immutable encoded tracks, time, source ownership and bounded subscriptions used by RTMP and RTP |
| `TRTMP.RTMP.Media.Bridge` | FLV reading and writing, track selection, RTMP pipeline adapters |
| `TRTMP.RTP.Packet`, `TRTMP.RTP.RTCP`, `TRTMP.RTP.Session` | RTP wire format, RTCP reports, stream state, reorder and pacing |
| `TRTMP.RTP.Payload.H264`, `TRTMP.RTP.Payload.Opus`, `TRTMP.RTP.Payload.AAC` | Codec-specific packetization and reassembly |
| `TRTMP.Transport.Datagram`, `TRTMP.Transport.Datagram.Native` | UDP for standalone RTP and RTSP |
| `TRTMP.Core.SDP` | Bounded SDP parsing and serialization for standalone RTP and RTSP |
| `TRTMP.WebRTC.PeerConnection`, `TRTMP.WebRTC.Provider` | Public peer API, provider contract and optional binding in a separate unit |
| `TRTMP.WebRTC.Signaling`, `TRTMP.WebRTC.WHIP`, `TRTMP.WebRTC.WHEP` | HTTP adapter contracts, endpoint and client session lifecycles |
| `TRTMP.RTSP.Protocol.Message`, `TRTMP.RTSP.Client`, `TRTMP.RTSP.Server` | RTSP framing, session state and transport negotiation |

Keep protocol dependencies one-way. RTP depends on the core. RTSP and WebRTC
consume RTP. Only the RTMP bridge knows about FLV. The gateway example wires
the adapters together. Introduce each shared unit with its consumers.

### Proposed application API

Follow the [existing API conventions](api-ergonomics.md) for `CreateDefault`,
fluent config records, config constructors, explicit `Start`, callback-safe
`RequestStop`, owner-thread `Stop` and immutable stats snapshots. Constructors
perform no I/O. Use class events and interfaces supported by Delphi and FPC
3.2.x in Delphi mode. Avoid exceptions across native callbacks.

The following sketch shows how an application could wire its existing RTMP
server and two WebRTC HTTP handlers. The host supplies the authenticated
HTTP service and the provider. Names are provisional.

```pascal
Routes:=TMediaRouter.Create(RouteConfig, Policy);
RtmpIn:=TRtmpToMediaSink.Create(Routes, TRtmpBridgeConfig.CreateDefault);
Server.PublishAdmission:=RtmpIn.PublishAdmission;
Server.PacketSink:=RtmpIn;
Whip:=TWhipEndpoint.Create(WhipConfig, Routes, Provider);
Whep:=TWhepEndpoint.Create(WhepConfig, Routes, Provider);
Http.Mount('/whip/', Whip);
Http.Mount('/whep/', Whep);
```

For the reverse path subscribe a `TMediaToRtmpSink` to an authorized route and
attach its output buffer to `TRtmpClient`. Offer `TRtpReceiver`, `TRtpSender`,
`TRtspClient`, `TRtspServer`, `TWhipClient` and `TWhepClient` the same router
contract. An application can also subscribe directly without an RTMP server.
The host owns objects in the sketch and stops producers and callbacks before
freeing sinks, buffers, routes or the provider.

## Step 0. Prove the WebRTC backend

1. Build a disposable peer probe using the [libdatachannel C API](https://libdatachannel.org/pages/reference.html)
   as the first candidate. Exchange SDP with a browser, send and receive known
   H.264/Opus RTP, observe feedback and destroy the peer during gathering and
   active delivery. Run on both compiler targets. Record the exact library
   version, build options, ABI, runtime dependencies and redistribution terms.
2. Require the provider to handle offer/answer state under [JSEP](https://www.rfc-editor.org/rfc/rfc9429.html),
   full [ICE](https://www.rfc-editor.org/rfc/rfc8445.html), STUN, [TURN](https://www.rfc-editor.org/rfc/rfc8656.html),
   [consent freshness](https://www.rfc-editor.org/rfc/rfc7675.html), DTLS peer
   fingerprint verification and [DTLS-SRTP](https://www.rfc-editor.org/rfc/rfc5764.html)
   with SRTP/SRTCP protection and replay checks. Keep the existing stream TLS
   providers for TCP. Fail closed on security errors.
3. Define `IWebRtcProvider` around peer creation, SDP, candidates, track binding,
   authenticated RTP input, RTP output, feedback, stats and close. Map media by
   negotiated MID, payload type and SSRC. Record exactly one owner per peer for
   jitter buffering, RTCP reports, feedback, retransmission, pacing and
   congestion control. Disable duplicate processing in the Pascal session.
4. Verify those capabilities in the probe. The candidate's default RTP track
   send path supplies no congestion control per its [track send documentation](https://libdatachannel.org/pages/reference.html).
   Require a tested controller and pacer, or evaluate a different media backend
   behind the same interface. Exercise rate reduction and the [RTP circuit
   breaker](https://www.rfc-editor.org/rfc/rfc8083.html) independently before
   network release, following [WebRTC RTP requirements](https://www.rfc-editor.org/rfc/rfc8834.html#section-7).
5. Load the selected native binding only on request. Check required symbols and
   calling conventions, copy borrowed data before callback return, and keep the
   library loaded until all callbacks finish. Test missing and incompatible
   libraries. Record the decision and unresolved issues alongside the probe.

## Step 1. Connect the existing pipeline

### Encoded media contract

- `TMediaTrack` identifies route, source generation, track ID, media kind,
  codec, clock rate, codec parameters and configuration revision. Keep RTP
  payload types, SSRCs, RTMP chunk IDs and peer credentials local to adapters.
- `TMediaAccessUnit` references its track revision and an immutable,
  reference-counted payload with checked byte ranges. Carry signed 64-bit PTS,
  optional DTS, duration in nanoseconds, monotonic arrival time, keyframe and
  discontinuity flags. Represent H.264 as ordered NAL unit ranges without
  start codes or length prefixes. Keep audio packets free of FLV/RTP headers.
- Publish ordered start, track/configuration, media, discontinuity and end
  events. Require a publisher reservation for the canonical app/stream path.
  Give each reservation a generation so stale callbacks cannot close a new
  publisher. Reject collisions across protocols. Authorize publish and read
  separately and strip credentials from route names and logs.
- Bound each subscription by count, bytes and age, including retained headers
  and retransmit state. A late viewer starts at matching configuration and a
  continuous sequence from a recent IDR, or waits for the next IDR. Never pair
  an old keyframe with unrelated live deltas. On overflow drop whole units,
  reset dependent video, realign audio and report the gap. A slow viewer
  cannot block ingest. Coalesce keyframe requests when the source supports
  them and apply an explicit wait deadline otherwise.

### RTMP adapter work

1. Derive `TRtmpToMediaSink` from [TRtmpPacketSink](../Source/TRTMP.RTMP.Pipeline.pas).
   Attach via [TRtmpServer.PacketSink](../Source/TRTMP.RTMP.Server.pas) or an
   existing tee. Its callbacks run synchronously, including under the packet
   node lock. Enqueue only bounded work. Use `CloneShallow` for retained
   packets and free clones on consume, overflow and stop. Implement
   [IRtmpPublishAdmission](../Source/TRTMP.RTMP.Auth.pas) to reserve a route
   by session ID. The sink receives an app/stream string that a later session
   can reuse. Stamp queued events with the active reservation's generation
   before returning from each callback. Use `ExternalPacketRouting` only
   when the application replaces the built-in buffer path.
2. Call [RtmpInspectFlvTag](../Source/TRTMP.RTMP.Protocol.FLV.pas) on the
   worker. Honor per-track offsets, configuration changes and explicit IDs.
   Default to track zero when present. Reject a missing requested track.
   Extend the 32-bit millisecond clock across wraps, include the ModEx
   nanosecond offset in DTS and add signed composition time for PTS.
3. Implement an FLV writer for the return path. Emit AVC configuration with
   SPS/PPS before length-prefixed pictures, AAC AudioSpecificConfig before
   raw AAC, and Enhanced Opus headers only for configured compatible targets.
   Derive RTMP time from a common route origin. Quantize at the wire boundary.
   Accept PTS-only video for RTMP output only when decode order is known to
   equal presentation order. Reject unsupported reordering explicitly.
4. Push freshly owned packets into a dedicated [TRtmpCircularBuffer](../Source/TRTMP.RTMP.Media.Buffer.pas)
   with `AssignSequenceNumbers` enabled across publisher changes. Clear stale
   bootstrap state at source changes. Use `TRtmpClient.AttachBuffer` for
   publishing or `TRtmpServer.AttachPlaybackBuffer` for a single authorized
   playback feed. The server currently attaches one playback buffer. Keep
   `AllowPlay` off on shared ingest listeners until per-play authorization
   and route-specific buffer lookup exist.

**Acceptance** — Test legacy AVC/AAC, Enhanced AVC/Opus, track selection,
negative composition offsets, wrap, configuration changes, competing publishers,
late viewers and a blocked subscriber. Compare encoded payloads and timelines
after remuxing. Run the existing RTMP relay digest tests separately.

## Step 2. Implement the RTP and RTCP engine

Implement the [RTP/RTCP wire format](https://www.rfc-editor.org/rfc/rfc3550.html)
as socket-independent Pascal units. Inject a monotonic clock, a wall-clock
mapping, a random source and packet input/output for repeatable tests.

1. Parse and write version, marker, payload type, sequence, timestamp, SSRC,
   CSRCs, header extensions and padding. Validate all lengths against the
   remaining input before indexing or allocating. Bind payload types per
   negotiated track. Limit sources, extension bytes and packet size.
2. On receive, validate new sources, extend sequence and timestamp wraps per
   SSRC, suppress duplicates and reorder within packet and time limits. Expire
   gaps even when the stream goes silent. Drop incomplete pictures on gaps,
   reset or deadline. Bound fragment count, reassembly bytes and time.
3. On send, allocate independent SSRCs, random initial sequence numbers and
   timestamp offsets per session. Advance timestamps from PTS using integer
   rescaling with remainder. Pace from the source timeline and account for
   extensions, protection and path MTU before fragmenting. Use the same
   timestamp across a picture and mark its final packet.
4. Schedule RTCP sender and receiver reports, SDES CNAME and BYE. Track loss,
   jitter and round-trip time. Map RTP timestamps to a common clock via
   sender reports for A/V sync. Until reports arrive, use a provisional
   arrival-time mapping and flag it in stats. On a clock jump, signal a
   discontinuity and re-establish sync without moving output time backwards.
5. Where negotiated, service NACK from a bounded per-viewer packet cache and
   handle picture loss indication (PLI) with a rate-limited keyframe request.
   Negotiate RTX only if its separate payload and sequence mapping is tested.
   A source without a keyframe request API must wait for a natural IDR.

### Codec and forwarding policy

| Codec | First supported path | Wire rules and fallback |
| --- | --- | --- |
| [H.264](https://www.rfc-editor.org/rfc/rfc6184.html) | All protocols, 90 kHz | Start with non-interleaved mode 1, single NAL, STAP-A and FU-A. Require compatible profile, level and packetization mode. Send SPS/PPS in-band for WebRTC. |
| [Opus](https://www.rfc-editor.org/rfc/rfc7587.html) | WebRTC, RTP, compatible RTSP and Enhanced RTMP | Use a 48 kHz RTP clock and derive duration from each packet. Preserve audio parameters across the bridge. |
| [AAC-LC](https://www.rfc-editor.org/rfc/rfc3640.html) | RTMP, RTP and RTSP | Use MPEG4-GENERIC AAC-hbr with explicit configuration, AU header lengths and sample rate. Convert to Opus for the browser profile. |

Start the WebRTC demo with H.264 Constrained Baseline without B-frames and
Opus. Inspect the bitstream as well as SDP. Report incompatible sources before
admitting viewers where possible and stop affected routes on incompatible
changes. A video-only or audio-only fallback requires explicit route policy.
Track VP8 and G.711 separately against the [video](https://www.rfc-editor.org/rfc/rfc7742.html)
and [audio](https://www.rfc-editor.org/rfc/rfc7874.html) requirements before
claiming full WebRTC codec coverage. Keep the project's current VP8 decode
deferral independent of encoded forwarding.

**Acceptance** — Round-trip fixtures through sender and receiver with different
payload mappings and MTUs. Cover sequence 65535 to 0, timestamp wrap, two SSRCs,
reordering, duplicates, lost middle fragments, truncated headers, a clock reset
and a missing sender report. Verify correct RTCP counts and timing with a fake
clock. Compare reconstructed NAL units and Opus packets byte for byte.

## Step 3. Receive WHIP and deliver WHEP in the same gateway

Build a small HTTP request/response adapter with an example host. Keep HTTP
framework types out of the peer and media units. Use HTTPS for deployed
signaling and a loopback-only test host. The provider owns SDP negotiation,
ICE and secure media. The handler owns resource URLs, authorization, deadlines
and route reservations.

| Resource | Application action | Expected result |
| --- | --- | --- |
| `POST /whip/{app}/{stream}` | Authenticate and reserve publish rights, validate the offer and create a receiving peer | `201` with SDP answer and unique session `Location` |
| `POST /whep/{app}/{stream}` | Authorize viewing, find a compatible live route and create a sending peer | `201` with SDP answer and a separate session `Location` per viewer |
| `PATCH` on a session | Dispatch by media type and current negotiation state | Apply supported ICE updates or the WHEP answer described below |
| `DELETE` on a session | Check ownership, stop the peer and release its reservation or subscription | Return success on teardown and release resources exactly once |
| `OPTIONS` | Handle browser preflight without allocating peers | Allow configured origins, methods and headers. Expose `Location`, `ETag` and `Link` to permitted browser clients. |

- Implement [WHIP, RFC 9725](https://www.rfc-editor.org/rfc/rfc9725.html).
  Accept `application/sdp`, use a receiving answer and reject an incompatible
  ingest offer as a whole. Prevent an apparently successful stream with
  missing audio. Require max-bundle, MID mapping, RTCP multiplexing and
  `rtcp-mux-only` for the specified bundled sections.
- Pin WHEP to [draft-ietf-wish-whep-05](https://datatracker.ietf.org/doc/html/draft-ietf-wish-whep-05).
  Record the revision in tests and review it before each release. Start with
  the viewer offer and send-only server answer. For the draft's counter-offer
  flow, return `406` with a valid SDP offer and session location, accept
  an `application/sdp` answer by PATCH and return `204`. Expire unanswered
  offers. Allow partial acceptance only when route policy permits it and
  at least one track remains. Keep WHIP and WHEP behavior distinct.
- Start with complete ICE gathering and a bounded wait. Advertise only
  implemented PATCH features. Require bearer support, per-resource access
  checks, opaque session IDs, body and candidate limits, admission quotas
  and timeouts for gathering, connectivity, first media and idle peers.
  Release failed POST reservations and orphaned sessions. Never log SDP,
  bearer tokens, ICE credentials, TURN secrets or private keys.
- Include a browser example with publish, watch and stop actions and a
  synthetic audio/video source for automation. Display negotiated codecs,
  connection state and actual decoded frame counts. Distinguish the POST
  response, peer connectivity and first decoded media in logs.

**Acceptance** — Browser A publishes via WHIP. Browsers B and C subscribe via
WHEP. Check advancing decoded frames and a known audio tone in both. Stop B,
rejoin after a keyframe and verify C continues. Exercise OBS to WHEP and WHIP
to an RTMP video receiver with explicitly selected video-only routes. Reject
unauthorized requests, duplicate publishers, bad fingerprints, invalid SDP
and expired resources without losing a route or leaking a peer.

## Step 4. Complete WebRTC clients and audio delivery

1. Implement `TWhipClient` to send a route and `TWhepClient` to receive one.
   Create send-only and receive-only offers respectively. Resolve relative
   session locations, support safe POST redirects, bound attempts and reject
   HTTPS downgrade. Never forward credentials to an unapproved origin.
   Implement the WHEP counter-offer client path and distinguish generic
   HTTP errors from valid SDP responses. DELETE on stop within a deadline.
2. Add trickle ICE and restart to both ends. Buffer local candidates until
   the session URL is known. Carry `application/trickle-ice-sdpfrag`, apply
   ETag and If-Match rules for each protocol, reject stale generations and
   test overlapping PATCH requests. Test direct, STUN-assisted and forced
   TURN media, consent loss and network changes. Recreate an expired resource
   with bounded backoff and fresh peer state.
3. Provide a replaceable audio converter. Put optional AAC decode, resample
   and Opus encode, plus the reverse path, behind a separate FFmpeg adapter.
   Budget input samples, encoder delay and output queues. Derive timestamps
   from sample counts and reinitialize on a format change. Share conversion
   only across identical profiles on the same source generation. Always test
   the no-converter build. Reject required conversions when unavailable.
4. Apply each peer's measured bandwidth to its own pacer. For fixed-rate
   passthrough, switch to an available compatible lower rendition or suspend
   video and wait for a safe resume point. Close a persistently overloaded
   session under a bounded policy. Keep healthy viewers and the source live.

**Acceptance** — Test each client against an independent endpoint and both
endpoints against independent clients. Verify H.264/AAC RTMP to H.264/Opus
WHEP and WHIP back to H.264/AAC RTMP with audible, synchronized audio.
Force TURN, a credential failure, packet loss, constrained bandwidth and a
restart. Track actual frame delivery, bandwidth response and cleanup.

## Step 5. Standalone RTP over UDP

- Add `IDatagramSocket` and `IDatagramFactory` alongside the existing
  [stream interfaces](../Source/TRTMP.Transport.pas). Preserve datagram
  boundaries and source address on receive. Expose bind, local endpoint,
  send-to, receive-from, truncation, timeout, interrupt and close. Supply
  native Windows and Unix implementations and an in-memory test double.
- Accept explicit configuration or bounded [SDP](https://www.rfc-editor.org/rfc/rfc8866.html)
  for address family, destination, media ports, RTP profile, payload map,
  clock, channels, format parameters and RTCP endpoints. Generate equivalent
  SDP from sender settings. Reject ambiguous mappings, unsupported profiles
  and invalid addresses. Support separate RTP/RTCP ports and negotiated mux.
- Reserve ports atomically, roll back partial binds and cancel pending reads
  on shutdown. Limit remote addresses and learned SSRCs. Require an explicit
  destination policy before sending media or reports. Treat plain RTP as
  unencrypted and limit examples to loopback or trusted networks.
- Add the AAC-hbr payload module in both directions. Check AU sizes and
  indices before extracting frames. Signal unsupported framing clearly.
  Defer multicast and additional packetization modes until unicast is tested.

**Acceptance** — Test FFmpeg sender to TRTMP and TRTMP to FFmpeg using SDP
for H.264, Opus and AAC. Include IPv4, IPv6 where available, separate RTCP,
mux with a capable peer, port conflicts, oversized datagrams, source changes
and cancellation during receive. Decode the output and verify timing and RTCP.

## Step 6. RTSP client and server

Target [RTSP 1.0](https://datatracker.ietf.org/doc/html/rfc2326) for the first
live profile. It includes the publish methods ANNOUNCE and RECORD. [RTSP 2.0](https://www.rfc-editor.org/rfc/rfc7826.html)
removed these methods and needs a separate compatibility decision.

### 6a. Control and playback

1. Reuse `IRtmpTransportFactory` for the TCP control stream. Parse fragmented
   and coalesced requests, responses, Content-Length bodies and interleaved
   binary frames prefixed by `$`. Bound request lines, headers, body length,
   channels, pending requests and idle state. Serialize control and media on
   one writer with control priority and a deadline.
2. Implement OPTIONS, DESCRIBE, SETUP per selected track, aggregate PLAY,
   keepalive, PAUSE and TEARDOWN. Correlate CSeq and Session, resolve relative
   control URLs against the presentation base, and map interleaved channel
   pairs by the SETUP response. Reconcile RTP-Info with the first sent packet.
   Resume at the live edge. Reject unsupported seek ranges explicitly.
3. Build the pull client first and feed its output to WHEP. Then serve
   DESCRIBE from live route metadata and give each player an independent
   RTP session. Enforce valid state transitions, session expiry, per-route
   viewing rights and cleanup on control disconnect.

### 6b. Publishing and transport choice

1. Build the server publish path with ANNOUNCE, validated SDP, publisher
   reservation, SETUP in record mode, RECORD and TEARDOWN. Accept media only
   from negotiated channels in the recording state. Mirror this sequence in
   the push client. Release partial setups on any failure.
2. Exercise all roles over interleaved TCP first. Add UDP unicast with
   negotiated client/server ports using step 5. Validate destinations against
   the authorized peer and reject arbitrary third-party delivery. Allow TCP
   retry only under explicit policy and clean up the previous attempt first.
3. Implement bounded authentication challenges for clients, independent
   publish/read authorization on the server and credential redaction.
   Support Digest through an established implementation. Restrict Basic to
   verified TLS. Reuse `IRtmpTlsTransportFactory` for secure control and
   interleaved media. TLS on the control connection leaves separate UDP media
   exposed. Require interleaving over TLS when confidentiality is mandatory.
4. Reconnect pull and push clients with capped backoff. Allocate fresh
   session IDs and source generations and wait for coherent codec headers
   and a keyframe. Restrict redirected controls to approved destinations.

**Acceptance** — Pull from and push to an independent RTSP server. Accept
an FFmpeg publisher and play the result with an independent player. Repeat
each direction over TCP and UDP and test TLS interleaving separately. Cover
bad CSeq, stale sessions, illegal method order, mixed binary/control reads,
authorization failure, keepalive timeout and port release. Keep a physical
camera check separate from reproducible local tests.

## Step 7. Release evidence

### Automated coverage

Add tests with each step. The names below are proposed files under `Tests/`.
Add deterministic Pascal tests to [smoke-test.sh](../smoke-test.sh), including
Delphi Win64 compilation. Keep socket tests under `--skip-socket` control.
Run optional provider, browser, TURN and external-tool tests in dedicated jobs.
List missing dependencies as skips and require passing evidence for every
advertised configuration.

| Test or runner | Required evidence |
| --- | --- |
| `MediaBridgeSmoke.pas`, `MediaRouteLifetimeSmoke.pas` | Ownership, wrap, remux timing, bounded queues, stale callbacks and no cross-route delivery |
| `RtpPacketSmoke.pas`, `RtpSessionSmoke.pas` | Wire fixtures, payload round trips, malformed input, packet loss and RTCP calculations |
| `WebRtcSignalingSmoke.pas`, `WebRtcLifetimeSmoke.pas`, `webrtc-browser-smoke.cjs`, `webrtc-turn-smoke.sh` | Fake provider HTTP tests, real browser decode and publish, peer teardown and forced relay |
| `DatagramSmoke.pas`, `ffmpeg-rtp-loopback.sh` | Port allocation, cancellation and send/receive with independently generated SDP |
| `RtspProtocolSmoke.pas`, `rtsp-interop.cjs`, `rtsp-expiry.cjs` | State transitions and all four roles across the transport matrix |
| `gateway-soak.cjs`, `gateway-impairment.sh` | End-to-end timing, resource ceilings and isolation during repeated joins and publisher restarts |

Keep the existing RTMP tests green, including the [relay matrix](../Tests/ffmpeg-relay-matrix.sh)
and [RTMPS integration](../Tests/ffmpeg-rtmps-integration.sh). Build on a clean
checkout without optional SDKs and repeat with each selected provider enabled.
Use the heap tracing and timeouts in [run-hardening-tests.sh](../Tests/run-hardening-tests.sh)
as the pattern for lifetime tests.

### End-to-end checks

- Exercise RTSP camera to WHEP, WHIP to RTSP player, RTP to RTMPS and RTMP
  to UDP alongside the browser and RTMP tests above. Capture versions, SDP
  with secrets removed, codec parameters and per-role pass, fail or skip.
- Collect per-route and per-peer snapshots for packet and byte counts, queue
  age and high-water marks, loss, reordering, jitter, RTT, feedback, keyframe
  wait, conversion delay, connection state and teardown reason. Keep publisher
  admission, viewer rejection and intentional drops distinguishable.
- Start with a proposed local benchmark of 720p30, a one-second keyframe
  interval, one publisher and three viewers for ten minutes. Use synchronized
  embedded time markers to measure capture-to-render delay and a flash/tone
  pair to measure A/V skew. Target p95 below 500 ms after startup, absolute
  A/V skew below 80 ms and first decoded video within two seconds of peer
  connectivity on an unimpaired LAN. Record hardware and results before
  adopting release thresholds. Report degraded network runs separately.
- Stall one viewer, replace the publisher, cancel during every handshake,
  and run 100 connect/disconnect cycles. Assert configured memory and queue
  limits, uninterrupted delivery to unaffected routes, no surviving callbacks,
  and return of peer, socket, reservation and worker counts to baseline.
- Publish runnable gateway examples, setup instructions for optional
  dependencies, an explicit codec and transport matrix and known limitations.
  Update [Current Status](current-status.md) only for verified combinations.
