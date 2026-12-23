# TODO

## Production Priority Order

This is the current implementation order for getting the library into
productive use as a low-latency RTMP stack:

1. Server
2. Client
3. Stats / Logging
4. Packet / Processor
5. Packet / Decoder via FFmpeg 8.1 headers

Reason:

- the immediate use case is a low-latency RTMP server for live display,
- ingest stability and latency behavior matter more than decode features,
- decoder integration should come after the runtime path is production-safe.

## Completed

### Foundation
- [x] Define shared RTMP types, enums, config records, and stats records.
- [x] Establish protocol-aware unit namespaces that leave room for RTP, RTSP,
  and WebRTC additions.
- [x] Normalize the Pascal sources to the repository code-style guide and add
  an automated formatting check.
- [x] Implement packet model with shared payload ownership.
- [x] Implement native transport abstraction with pluggable backend boundary.
- [x] Provide default native socket transport for Windows/Unix style targets.

### Protocol Core
- [x] Implement endian-safe byte readers/writers.
- [x] Implement RTMP simple handshake helpers.
- [x] Implement chunk header parsing and serialization.
- [x] Implement inbound chunk reassembly across chunk stream state.
- [x] Implement AMF0 encode/decode for command flow.
- [x] Implement command parsing helpers for `connect`, `createStream`, `publish`, `releaseStream`, and `FCPublish`.

### Ingest Server
- [x] Implement inbound RTMP publish flow in `TRtmpServerSession`.
- [x] Handle `connect`, `createStream`, and `publish` for OBS-style ingest.
- [x] Reject invalid command ordering for `connect`, `createStream`, and `publish`.
- [x] Handle explicit teardown commands such as `FCUnpublish` and `deleteStream`.
- [x] Handle inbound `SetChunkSize`, ACKs, and ping/pong peer control.
- [x] Normalize inbound RTMP/FLV messages into `TRtmpPacket` objects.
- [x] Wire server packet dispatch into buffer and stats.
- [x] Enforce server-side session admission via `MaxSessions`.
- [x] Enforce inbound chunk-size caps via `MaxChunkSize`.
- [x] Enforce inbound message-size caps via `MaxMessageSize`.
- [x] Enforce inbound chunk-stream state caps via `MaxChunkStreams`.
- [x] Wire analyzer snapshots into server stats when enabled.
- [x] Provide runnable ingest console harness.

### Buffering And Stats
- [x] Implement bounded circular packet buffer.
- [x] Support both packet-count and byte-count limits.
- [x] Retain metadata, audio config, video config, and latest keyframe for bootstrap.
- [x] Expose buffer occupancy and eviction statistics.
- [x] Make relay/bootstrap reads use cloned snapshots instead of live packet references.
- [x] Ensure retained keyframe can still be replayed after ring eviction.

### Outbound Client / Restream
- [x] Implement outbound RTMP handshake and publish flow.
- [x] Implement relay from shared buffer into outbound target.
- [x] Replay bootstrap headers and buffered media on connect/reconnect.
- [x] Implement reconnect with backoff.
- [x] Implement Enhanced RTMP reconnect-request emission, redirects, and
  keyframe-boundary relay cutover.
- [x] Add explicit target-response classification for connect/create/publish failures.
- [x] Tolerate optional `releaseStream` and `FCPublish` rejection.
- [x] Prevent media send before publish acceptance.
- [x] Implement timestamp modes: pass-through, rebased, smoothed.
- [x] Provide runnable restream console harness.

### Verification / Smokes
- [x] Add client publish smoke test.
- [x] Add reconnect smoke test.
- [x] Add reconnect live-edge smoke test.
- [x] Add timestamp-mode smoke test.
- [x] Add publish-reject smoke test.
- [x] Add buffer eviction/bootstrap smoke test.
- [x] Add chunk reassembler smoke for invalid header sequences, truncated chunks, and extended timestamps.
- [x] Add server hardening smoke for max-session admission, oversized chunk-size
  rejection, oversized message rejection, and chunk-stream state caps.
- [x] Add server command-flow smoke for invalid publish ordering and teardown commands.
- [x] Add small-buffer-budget smoke for live eviction warnings and stability.
- [x] Add deterministic server latency-stat smoke coverage.
- [x] Add API ergonomics smoke for config helpers and config constructors.
- [x] Verify ingest from local `ffmpeg 8.1` publish.
- [x] Live-test OBS ingest locally.
- [x] Live-test restream to nginx RTMP and confirm playback via VLC.

## Current Priority
- [ ] Client / Interop: re-check reconnect and publish behavior against real-world targets after server hardening.
- [ ] Windows / OBS: re-test runtime ingest and preview on Windows after the latest hardening changes.
- [ ] Interop: test relay into additional RTMP targets beyond nginx-rtmp.
- [x] Release prep: document the repository layout and keep optional third-party
  SDKs local and ignored.
- [ ] Twitch / VOD-track: run a credentialed Twitch ingest/VOD acceptance test.

The real-target, Windows/OBS GUI, and credentialed Twitch checks above are
explicitly postponed until their required external service, GUI session, or
credentials are available. Local equivalents must remain automated; they are
not considered substitutes for those eventual acceptance checks. See
[Postponed Live Validation](postponed-live-validation.md).

## Next Tasks

### 1. Server
- [x] Define a production-readiness checklist for ingest stability and low-latency behavior.
- [x] Add malformed-input tests for chunk reassembly edge cases.
- [x] Add tests for invalid chunk header sequences and truncated messages.
- [x] Add tests for extended timestamp edge cases.
- [x] Decide and document how strictly to handle unsupported message types.
- [x] Audit the ingest hot path for avoidable copies and blocking operations.
- [x] Review buffering strategy specifically for live-preview latency, not just relay safety.
- [x] Define explicit server-side behavior when buffer pressure grows.
- [x] Separate "buffer eviction" from "intentional live drop policy" in stats and logging.
- [x] Emit live buffer-pressure warnings when ingest buffering evicts packets.
- [x] Add tests for sustained ingest under small buffer budgets.

### 2. Client
- [ ] Re-check reconnect and publish behavior against real-world targets after server hardening.
- [x] Decide whether relay should skip ahead to latest keyframe under long target outages.
- [ ] Re-test with OBS on Windows after the latest hardening changes.
- [ ] Test relay into additional RTMP targets beyond nginx-rtmp.
- [x] Capture known interop quirks in docs.

### 3. Stats / Logging
- [x] Improve error categorization in ingest logs and stats.
- [x] Make session/server stats more actionable for live operations.
- [x] Add clearer latency-oriented counters where possible.
- [x] Add deterministic coverage for timeline lag semantics.
- [x] Review log noise vs signal for production runtime use.

### 4. Packet / Processor
- [x] Parse AVC/AAC config payloads more deeply.
- [x] Extract resolution, sample rate, and channel info from real headers.
- [x] Improve jitter/drift reporting.
- [x] Add analyzer-specific tests instead of relying only on packet flags.

### 5. Packet / Decoder
- [x] Define decoder boundary and ownership model before integrating decode code.
- [x] Add packet-decoder scaffolding against FFmpeg 8.1 headers.
- [x] Keep decoder work optional and separated from the low-latency server path.
- [x] Add tests or fixtures for decode input/output contracts.
- [x] Add an optional frame-conversion layer for decoded video frames.
- [x] Add a simple PasSFML render demo for the Windows-side decode-to-display path.
- [x] Add a live ingest preview example using RTMP server + FFmpeg decode + PasSFML render.
- [x] Extract the preview/decode/render loop into reusable preview units.
- [x] Add configurable stream selection, scaling policy, and bounded drop policy for preview consumers.
- [x] Expose decoded-frame callbacks so non-SFML consumers can use the preview path.
- [x] Add explicit preview follow/select modes plus deeper preview-local stats.
- [x] Add a callback-only preview example for non-SFML consumers.

### Windows / Delphi Productization
- [x] Build a cleaner config-driven runner for Delphi/Windows use.
- [x] Add a Delphi build helper and validate Win64 compile on the main runners.
- [x] Review unit/API surface for Delphi ergonomics.
- [x] Test compile and runtime behavior under actual Delphi, not only FPC.
- [x] Decide how custom transports such as Indy should be documented and plugged in.

### Documentation
- [x] Add a short README with build/run/test commands.
- [x] Add a "current status" overview for new contributors.
- [x] Document example workflows: ingest-only and ingest+restream.
- [x] Document timestamp-mode behavior with practical guidance.
- [x] Document Delphi-friendly config and transport extension style.
- [x] Add top-level BSD 2-Clause license.
- [x] Refresh project status docs after protocol hardening and API ergonomics work.

## RTP, RTSP and WebRTC

Track the [receive and delivery plan](rtp-rtsp-webrtc-plan.md) separately
from the RTMP release checks. The first demo connects a WHIP publisher to
WHEP viewers while an existing RTMP relay continues running.

- [x] 0. Evaluate WebRTC provider candidates on Win64 Delphi and Linux FPC.
  - [x] Verify [browser media exchange](webrtc-provider-probe.md) on both targets.
  - [x] Reject missing and incompatible libraries. Check [cancellation](gateway-coverage.md#cancellation) and resource counts.
- [x] 1. Add [encoded media routing and both RTMP adapters](media-routing.md).
- [x] 2. Implement the [RTP/RTCP engine](rtp-engine.md) with H.264 and Opus.
- [x] 3. Accept WHIP publishers and serve WHEP viewers.
  - [x] Run the [two-viewer browser loopback](webrtc-browser.md) on both targets.
  - [x] Verify FFmpeg RTMP in both directions and WHEP counter-offers.
  - [x] Exercise [OBS on Linux](webrtc-browser.md#obs-publisher-on-linux) with video-only and converted audio routes.
- [x] 4. Add WHIP and WHEP clients, optional AAC/Opus conversion and recovery.
  - [x] Verify [WHIP and WHEP client audio and video](webrtc-clients.md) on both targets.
  - [x] Verify trickle ICE and overlapping candidate updates on both targets.
  - [x] Verify forced TURN in a Linux namespace and reject incorrect credentials.
  - [x] Exercise loss, pacing, duplicate suppression and consent expiry on Linux.
  - [x] Replace expired sessions with bounded backoff in the route link.
  - [x] Verify [Pion ICE restart](webrtc-pion.md) in both directions on both targets.
  - [x] Verify STUN through static NAT and change the mapping during Pion delivery on Linux.
  - [x] Verify the optional AAC and Opus bridge with browser and FFmpeg tone checks.
- [x] 5. Receive and send standalone RTP over UDP with SDP and AAC support.
  - [x] Run [FFmpeg UDP loopbacks](rtp-engine.md) for all three codecs over IPv4 and IPv6 on both targets.
  - [x] Verify multiplexing and receiver feedback with an independent peer.
- [x] 6. [Pull, serve, accept and push live RTSP](rtsp.md) over TCP and UDP.
  - [x] Verify Linux TLS interleaving and client challenge handling.
  - [x] Verify timeout cleanup, route authorization and UDP port reuse.
  - [x] Verify the Win64 RTSPS server with Schannel.
  - [ ] Check the Win64 RTSPS client and physical cameras separately.
- [x] 7. Verify [cross-protocol interoperability, latency and resource limits](gateway-coverage.md).
  - [x] Check RTSP to WHEP and WHIP to RTSP on both targets.
  - [x] Pass RTP through a verified RTMPS loopback on Linux.
  - [x] Exercise 100 browser viewer reconnects and publisher replacement on both targets.
  - [x] Exercise signaling cancellation and forced TURN with Pion on Windows.
  - [x] Run the ten-minute marker test and isolate a stalled viewer.

### Gateway release checks

- [ ] Resolve Win64 Pion handle growth and libdatachannel relay-only disconnects.
- [ ] Test physical network handover, additional consent and cancellation cases.
- [ ] Meet the proposed A/V skew target on every marker and qualify impaired networks.

## Later

### Platform-Specific / Twitch Compatibility
- [ ] Create a reliable real-world test case for Twitch VOD-track behavior.
- [ ] Capture two comparable OBS publish sessions:
  one with Twitch VOD track disabled and one with it enabled.
- [ ] Keep OBS in actual Twitch service mode for capture instead of generic custom RTMP mode.
- [ ] Record raw packet/message differences at the RTMP session level.
- [ ] Diff command messages, data messages, audio packets, and control packets between the two captures.
- [x] Determine the current OBS 30.2+ difference: the VOD/archive encoder is
  Enhanced RTMP audio TrackID 1 while live audio remains track 0.
- [ ] Add fixture files or reproducible capture notes to the repo.
- [ ] Add logging in the library to expose unknown/non-media RTMP messages without dropping them.
- [ ] Add a strict passthrough mode for non-media/data/control messages.
- [x] Extend parsing, buffering, analysis, and decode metadata with track identity.
- [ ] Model semantic roles beyond the current Twitch TrackID 1 convention.
- [x] Preserve and relay modern Twitch/VOD-track signaling byte-faithfully by default.
- [x] Add deterministic and loopback regressions for VOD-track bootstrap/relay.
- [x] Document modern OBS/Twitch VOD-track relay behavior and enforcement.

### Advanced Routing
- [x] One-to-many forwarding from a single ingest source.
- [x] Stream selection by app/key.
- [x] Config-driven pipeline assembly.
- [x] Per-target relay policy and buffering options.

### Nice To Have
- [ ] Structured test fixtures instead of only example-smoke executables.
- [x] Optional authentication / authorization hooks.
- [x] RTMPS/TLS provider strategy, secure scheme handling, policy configuration,
  and fail-closed dispatch.
- [x] Add native Windows Schannel and Unix system-OpenSSL transports plus
  certificate-backed client/server loopback coverage.
- [x] Add verified FFmpeg RTMPS ingest and packet-exact TRTMP RTMPS relay
  integration coverage.
- [x] Add a configurable real-time FFmpeg ingest/RSS soak harness.
- [ ] Add Schannel custom-root and server-side client-certificate validation.
- [x] Add password-protected PEM private-key loading and rejection coverage to
  the OpenSSL provider.
- [ ] More detailed metrics export.

## Notes
- Keep Delphi/Windows as the primary design target even when validating through secondary toolchains.
- Prefer adding targeted smoke or fixture coverage alongside each protocol hardening change.
- Do not run long-lived servers in the background except during explicit live test rounds.
- Treat Twitch VOD-track behavior as a capture-first feature, not a guess-first feature.
- Do not assume classic single-audio-track RTMP is sufficient until the Twitch-side packet flow is understood.
