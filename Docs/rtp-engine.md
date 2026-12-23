# RTP and RTCP engine

This is the socket-independent layer of the [streaming plan](rtp-rtsp-webrtc-plan.md).
The session classes have one owner thread. Supply negotiated track information
and inject times on each call so that a transport can drive them from an event
loop. The application owns the lifetime of the sessions and the source limit.

## Receive

1. Start with `TRtpReceiveConfig.CreateDefault`. Set the encoded `Track`,
   remote `SSRC`, distinct `LocalSSRC` and `PayloadType` for one authorized
   stream. Use one [receive session](../Source/TRTMP.RTP.Session.pas) per
   binding. Reject unexpected sources at the transport boundary. Supply
   H.264 configuration as avcC, AAC as AudioSpecificConfig and Opus as
   OpusHead. In-band H.264 is supported without avcC on receive and on
   send with parameter injection disabled.
2. Call `Push(Wire, NowMS)` with a complete plaintext RTP packet after any
   transport authentication and decryption. Wrong payload type, wrong SSRC,
   stale and duplicate packets are rejected. The default receive window holds
   128 packets of up to 2048 bytes with at most 256 extension bytes per packet.
3. Drain `Read(NowMS, Data)` while it succeeds and also call it from an idle
   timer to expire gaps and partial pictures. The clock must never decrease.
   The reorder deadline defaults to 50 ms and picture assembly to 250 ms.
   Output is a complete [encoded access unit](media-routing.md) with PTS in
   nanoseconds. H.264 output waits for an IDR at start and after loss.
   Opus durations are derived from packet framing. The [AAC-hbr module](../Source/TRTMP.RTP.Payload.AAC.pas)
   accepts 1024-sample AAC-LC with 13/3/3 AU headers. It sends one complete
   unit per packet and reads up to 64 consecutive units per packet. Invalid
   sizes, nonzero indices, fragmentation and interleaving are rejected.
   DTS is unknown.
4. Call `SenderReport(SR, NowMS, LocalNTP)` with a matching RTCP sender report
   and the local 64-bit NTP wall time sampled at NowMS. The same wall clock
   must serve all tracks. Until a usable report arrives, timing is based on
   monotonic arrival and Stats.Synced is false. A large clock jump invalidates
   the mapping and causes a discontinuity. This profile targets video without
   presentation reordering.
5. Where negotiated, poll `MissingRequest` during the reorder window and
   rate-limit outbound NACKs. Use `NeedsKeyframe` for rate-limited PLI.
   Stop the session on authenticated BYE or transport teardown.

## Send

Use [TRtpSender](../Source/TRTMP.RTP.Sender.pas) with
`TRtpSendConfig.CreateDefault`, the track, a negotiated RTP header template
and an application-supplied random UInt32 function. Production callers should
use platform randomness and handle SSRC collisions. Tests inject deterministic
numbers. Set the path MTU and transport and protection overhead in bytes.
The default assumes 48 bytes for IPv6 and UDP and zero protection overhead.
Account for SRTP explicitly when used. The header includes extension and
padding bytes. The one-byte and two-byte extension formats remain opaque to
this layer.

- Queue one access unit at a time with `Queue(Data, NowUS)`. Check the return
  value and handle codec mismatch or oversize Opus explicitly. Treat packet
  dimension exceptions as errors. H.264 mode 1 sends in-band parameter sets
  on IDR by default. It supports single NAL, STAP-A and FU-A.
- While Busy, call `Read(NowUS, Wire)` at DueUS or later and send each
  returned packet. These times are **microseconds**. Preserve relative A/V
  start offsets when scheduling the first unit of each stream. Set MaxBitrate
  to space fragments. Zero enables timeline pacing only. A fixed bitrate
  ceiling provides no bandwidth estimation.
- Enable Nack and Pli only on negotiated routes. `Retransmit` returns the
  original RTP bytes for cached sequence numbers. Protect and pace those
  packets through the transport. RTX is outside this profile.
  `RequestKeyframe` coalesces PLIs. Report counters describe original packets
  released by Read and exclude retransmissions and transport overhead.

## Control and tests

[TRtcpSchedule](../Source/TRTMP.RTP.RTCP.pas) implements randomized periodic
reporting for a fixed two-party unicast session. Supply the session bitrate
in bits per second. Feed received RTCP lengths to NotePacket. When Due,
generate a SenderReport or ReceiverReport and call Emit to append SDES CNAME.
Use a shared synchronization CNAME across related tracks. Pass Bye on final
teardown. Use ParseRtcp for bounded compound parsing. The application enforces
the negotiated feedback profile, authenticates sources and validates report
ownership before applying feedback or calculating round-trip time. Disable
duplicate processing when an external WebRTC provider owns RTCP.

[Packet tests](../Tests/RtpPacketSmoke.pas) and [session tests](../Tests/RtpSessionSmoke.pas)
run under the repository smoke harness. They were also run directly under
Delphi Win64 and FPC 3.2.2 with range, overflow and heap checks enabled on
FPC. They exercise wire fixtures and in-memory sessions.

## Standalone UDP

[IDatagramFactory](../Source/TRTMP.Transport.Datagram.pas) has
[native](../Source/TRTMP.Transport.Datagram.Native.pas) and
[in-memory](../Source/TRTMP.Transport.Datagram.Memory.pas) implementations.
Bind a numeric address, using port zero for an ephemeral port. ReceiveFrom
returns one datagram with its source. A truncated packet is discarded.
Interrupt wakes a single reader, Close is permanent and dsUnreachable
reports a peer port error. The native implementation targets Win64 and
Linux x86-64. It polls in slices of up to 10 ms while waiting.

Use [TRtpDatagram](../Source/TRTMP.RTP.Datagram.pas) to reserve a media
and control pair, or one shared port for multiplexing. If control binding
fails, construction releases the media port. Call SetRemote once with
canonical remote addresses and ports. Incoming datagrams must match
that pair. The session checks the negotiated SSRC and payload type.
Pass an explicit IRtpDestinationPolicy for output. No policy means
receive-only, including suppression of outgoing RTCP. Never use an
untrusted SDP address as authorization. Plain RTP exposes the media.

[ParseRtpSDP and WriteRtpSDP](../Source/TRTMP.RTP.SDP.pas) cover one
selected audio and one selected video track with one dynamic payload type
each, RTP/AVP or RTP/AVPF, numeric IPv4 or IPv6, optional explicit RTCP
addresses and rtcp-mux. RTSP mode accepts port zero and retains control
references for subsequent SETUP. H.264 requires packetization mode 1
and the loopback example expects in-band SPS and PPS. Multicast, BUNDLE,
alternate codec lists and encrypted RTP profiles are outside this parser.

## UDP verification

Build [RtpLoopbackConsole](../Examples/RtpLoopbackConsole.pas) with
`bash build-fpc.sh Examples/RtpLoopbackConsole.pas` or
`bash build-delphi.sh Examples/RtpLoopbackConsole.pas Win64`. From the
repository root run both commands below. Set FFMPEG and RTP_GATEWAY to
the Windows FFmpeg and gateway executables when running Win64 under WSL.
The host shell also needs FFmpeg for the audio measurements.

```sh
bash Tests/ffmpeg-rtp-loopback.sh
RTP_HOST=::1 bash Tests/ffmpeg-rtp-loopback.sh
```

The [fixture](../Tests/ffmpeg-rtp-loopback.sh) uses 24 consecutive ports
starting at RTP_PORT (default 19868). Each codec uses eight ports for
four RTP/RTCP pairs. FFmpeg publishes with SSRC 1234 and payload type 97.
TRTMP reads the SDP, reconstructs units, generates new SDP and sends paced
RTP with a fresh SSRC and payload type 110 to another FFmpeg process.
The gateway exits after 700 ms of inactivity or 15 seconds overall.

On 2026-12-23 both address families passed on FPC Linux and Delphi Win64.
Each run decoded 45 H.264 frames and measured approximately 440 Hz in the
Opus and AAC outputs. All runs parsed sender reports and recorded zero
invalid or lost input packets. The playback process sent no observed
receiver reports. The [datagram tests](../Tests/DatagramSmoke.pas)
exercise separate and multiplexed RTCP, source filtering, cancellation,
truncation, conflicts and rollback. Run `node Tests/rtp-mux-smoke.cjs`
or pass the Win64 gateway executable as the first argument with Windows
Node. This [independent UDP peer](../Tests/rtp-mux-smoke.cjs) sent and
received 200 Opus silence packets over multiplexed ports on each platform.
It checked consecutive sequences, 960-tick timestamp steps, reports and
SDES. Both gateways processed eight matching receiver reports.

## WebRTC feedback policy

[TRtpFeedback](../Source/TRTMP.RTP.Feedback.pas) is an experimental
per-SSRC sender policy. The WebRTC adapter clears the native send-only
discard callback so receiver reports, PLI and NACK reach the Pascal side.
Video starts with a 4 Mb/s ceiling and audio with 192 kb/s. The sender
paces packets with at most 16 ms of catch-up after a late wakeup. Matching
receiver reports update the ceiling at most twice per second. Around
5% reported loss or a similar fraction of repair packets halves it.
A clean interval restores 2% of the initial ceiling. This uses loss and
repair counts as signals. It does not estimate available bandwidth directly.

The stop conditions use a fixed unicast profile inspired by
[RFC 8083](https://www.rfc-editor.org/rfc/rfc8083.html#section-4).
They cover 15 seconds without matching reports while sending, five
non-advancing reports with media sent, and a time-weighted loss comparison
against ten times an estimated TCP rate over at least three intervals
and 15 seconds. The history is capped at 64 intervals. This policy assumes
regular feedback. Dynamic report interval reconsideration, fair sharing
across tracks and production network qualification remain open.

For fixed-rate video, the peer skips pictures if one would consume over
500 ms of its current budget or the previous second exceeded 110% of its
ceiling. Resume requires a keyframe after at least 500 ms. Five seconds
clear of overload resets the episode. After 15 seconds of persistent
overload the peer stops. Audio and other viewers have separate state.
Inspect VideoSkipped, VideoSuspended and srVideoOverload when diagnosing
a stalled viewer.

The WebRTC sender calls TRtpSender.Anchor for both tracks at the first
presentation timestamp. This maps the different RTP clocks to one local
time for sender reports and avoids losing the initial A/V offset. A route
gap forces a new anchor before reports resume. See the
[measurements](gateway-coverage.md).

## RTMPS round trip

On Linux, build RtpLoopbackConsole and run
`RTP_RTMPS=1 bash Tests/ffmpeg-rtp-loopback.sh`. This adds a local
RTMPS listener on port 19867, requires the OpenSSL CLI and uses a
temporary trusted loopback certificate. The fixture requests out-of-band
H.264 parameters from FFmpeg, uses no B-frames and handles one track at
a time. The RTP receiver feeds the RTMP writer and client. The server
reconstructs the encoded track into a new router before RTP transmission.
Opus uses Enhanced RTMP. The other two cases use AVC and AAC.
