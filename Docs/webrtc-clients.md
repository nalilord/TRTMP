# WHIP and WHEP clients

[TWhipClient and TWhepClient](../Source/TRTMP.WebRTC.Clients.pas) use the
same route and peer types as the [browser gateway](webrtc-browser.md).
Each session has a single owner. Use separate workers for independent
deadlines since negotiation, gathering and teardown are synchronous.

1. Retain the [native provider](webrtc-provider-probe.md) and a media
   router. Set URL and Bearer on `TWebRtcClientConfig.CreateDefault`.
   Select Audio and Video explicitly when using a single track. The
   defaults require both H.264 and Opus. There is no implicit transcoding.
2. Construct the client with the provider, an `IWebRtcHttpClient` and
   the configuration. The supplied [HTTP adapter](../Source/TRTMP.WebRTC.Http.pas)
   uses the existing platform TLS factory for HTTPS. Plain HTTP is restricted
   to 127.0.0.1. Use a DNS name or IPv4 literal. The adapter sends one HTTP/1.1
   request per connection. SDP responses need Content-Length or chunked
   framing. An injected adapter must disable redirects, verify TLS and
   enforce size and time limits.
3. For WHIP, subscribe to an authorized route with the selected track
   configurations available and pass the subscription to Start. For WHEP,
   reserve the destination and pass the publisher to Start. The application
   owns the reservation and releases its generation even on startup failure.
4. Call Pump frequently with monotonic milliseconds and the corresponding
   64-bit NTP wall time. Monitor Peer.Stats while active. Set application
   deadlines for connectivity, first media and inactivity. Stop on timeout
   or a false result. Stop and destruction close the peer and attempt a
   single DELETE within the configured timeout. A remote server must also
   expire abandoned sessions.

The client follows up to three same-origin POST redirects (307 or 308),
resolves relative resource locations against the final URL and rejects
cross-origin locations. The scheme, host and explicit port must match.
For a WHEP draft-05 counter-offer it replaces the initial receiving peer,
preserves the publisher reservation and PATCHes an answer to the assigned
resource. A rejected track fails negotiation. Offers require rtcp-mux-only.
Answers require rtcp-mux and can omit the offer-only attribute as described
in [RFC 8858 section 4.3](https://www.rfc-editor.org/rfc/rfc8858.html#section-4.3).

Set `Config.Trickle` for endpoints that accept candidate PATCH requests.
With the optional `IWebRtcTricklePeer` interface the client starts gathering,
posts the initial description and sends the remaining candidates as one
conditional PATCH after receiving Location and a strong ETag. The WHEP
counter-offer replaces the initial offer and gathers the full answer.
The libdatachannel binding cannot restart ICE in place. The optional
[Pion bridge](webrtc-pion.md) supports RestartIce after a normal answer.

## Reproduce the client media test

Compile [WebRtcClientProbe](../Tests/WebRtcClientProbe.pas) with
`bash build-fpc.sh Tests/WebRtcClientProbe.pas` or
`bash build-delphi.sh Tests/WebRtcClientProbe.pas Win64`. Install
playwright-core and set BROWSER_PATH to a local Chromium or Edge executable.
Run Node and the probe in the same loopback network namespace.

```sh
node Tests/webrtc-client-probe.cjs Bin/linux/WebRtcClientProbe /absolute/path/libdatachannel.so
node Tests/webrtc-client-probe.cjs --counter Bin/linux/WebRtcClientProbe /absolute/path/libdatachannel.so
node Tests/webrtc-client-probe.cjs --video Bin/linux/WebRtcClientProbe /absolute/path/libdatachannel.so
node Tests/webrtc-client-probe.cjs --counter --video Bin/linux/WebRtcClientProbe /absolute/path/libdatachannel.so
```

The [Node fixture](../Tests/webrtc-client-probe.cjs) uses browser peer
connections independently of the Pascal endpoints. It sends a 440 Hz tone
over WHEP, receives it back over WHIP through a redirect, measures the
decoded tone and checks both DELETE requests. It exercises chunked and
fixed-length SDP. On 2026-12-23 both negotiation flows passed on Delphi 37
Win64 with Edge (445.3 Hz) and FPC 3.2.2 Linux with Chromium (430.7 Hz).
Each run returned 150 Opus units. Linux passed three successive pairs of
runs after gating media on native track readiness. With `--video`, the
fixture also sends a moving canvas over H.264 and checks playback after
the round trip. Each of the four audio/video runs returned 43 video frames
and the expected tone across 150 combined access units.
With `TRICKLE=1` in the environment, the fixture also requires candidate
PATCHes with the expected If-Match header. The audio/video run with this
option returned 44 frames on Win64 and 43 on Linux.

The [signaling smoke](../Tests/WebRtcSignalingSmoke.pas) covers redirect
limits, unsafe destinations, authentication failure, failed PATCH and
cleanup without a native library. Deployed HTTPS services and congestion response across a variety of networks
still need verification. See the [implementation plan](rtp-rtsp-webrtc-plan.md).

## Linux TURN fixture

The [TURN smoke](../Tests/webrtc-turn-smoke.sh) uses a private network
namespace and a [local libjuice server](../Tests/webrtc-turn-fixture.c).
It requires the Linux browser setup above, unprivileged user and network
namespaces, a dummy interface, iproute2, a C compiler and libjuice built
with server support. From the repository root set RTC to the absolute
libdatachannel source directory with the build under `build`, then run

```sh
bash Tests/webrtc-turn-smoke.sh "$RTC/build/libdatachannel.so" \
  "$RTC/deps/libjuice/include" "$RTC/build/deps/libjuice/libjuice.a"
```

The script generates a temporary password and forces relay candidates on
both clients and both browser peers. The provider checks the selected
local candidate before pumping media. The fixture checks the selected
remote candidates using browser statistics. On Linux the two relay paths
returned 43 video frames and a 430.7 Hz peak. An incorrect TURN password
failed gathering before signaling.

Set `TRTMP_TEST_MIXED=1` for a second run with iptables in the disposable
namespace. This blocks UDP between hosts except through the TURN server
and uses numeric host candidates on the browser side. Both client paths
selected relays and returned 43 frames and the tone. With mDNS host
candidates the mixed test timed out. With numeric candidates and direct
UDP available the mixed connection closed. The native relay policy filters
advertised candidates. Do not rely on that filter alone to prevent direct
network traffic. Win64 consent expiry remains unverified.

## STUN and network changes on Linux

Run the [NAT fixture](../Tests/webrtc-stun-smoke.sh) with the same three
arguments as the Linux TURN fixture. It also needs nsenter, veth and
iptables NAT support. All address, route and firewall changes run inside
two short-lived network namespaces. The browser and STUN server run on
one side. The Pascal process runs behind static one-to-one translation.
The test forwards only server-reflexive candidates to the browser and
removes candidates from the answer. Firewall rules block initial outbound
UDP except to STUN. The browser must select the mapped address for both
clients and decode the returning media.

Both providers passed. With [Pion](webrtc-pion.md) set RESTART=1 to
replace the mapping during streaming, drop packets for the previous address
and restart both clients. Chromium selected 192.0.2.4 in place of
192.0.2.3 and decoded 65 returned frames and the test tone. This exercises
one controlled mapping change. Mobile handover and symmetric NAT still
need separate tests. Set TRTMP_CLIENT_PROBE for a non-default binary.

## Loopback TURN on Windows

Build the [test-only TURN server](../Providers/Pion/cmd/loopback/main.go)
from Providers/Pion with `go build -o loopback.exe ./cmd/loopback`.
Run `node Tests/webrtc-loopback-turn.cjs loopback.exe WebRtcClientProbe.exe provider.dll`
with absolute paths to all three binaries, Edge in BROWSER_PATH and
playwright-core available. Use a probe compiled for that provider.
Listener and relay sockets bind to 127.0.0.1. The test generates a
temporary password. With Pion both paths selected relay pairs and the
browser received 44 video frames and a 445 Hz tone. With libdatachannel
0.25.0 the WHEP client disconnected. That combination remains unsupported.

## Resource replacement

For automatic recovery, construct an inactive TWhipClient or TWhepClient
and pass it to `TWebRtcRouteLink.Create(Router, Path, Credential, Client)`.
The router and client belong to the caller. Pump the link on its own
serialized owner with the monotonic millisecond clock and NTP wall clock.
Free it before freeing the client and router.

A WHEP link reserves a new publisher generation. A WHIP link takes a new
live subscription. On peer failure, 15 seconds without first media or 30
seconds idle, the link tears down its HTTP resource and peer, then delays
the next POST by 250 ms, doubling to eight seconds. Ten seconds of active
operation resets the delay. POST authorization failures propagate and
disable retries. Call Reconnect with the current tick after a network
change to replace the entire resource. This requires a new negotiation
and does not implement an in-place ICE restart.
