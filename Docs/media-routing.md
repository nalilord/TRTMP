# Encoded media routing

The routing units are optional. The existing RTMP relay still handles exact
packet forwarding. The bridge reads selected encoded media into a shared
ring and can remux it into a dedicated RTMP buffer. It requires no FFmpeg
or WebRTC installation.

## Wiring a server

The application supplies an `IMediaAuthorizer` and owns the router and sink.
Install one sink per server. Keep the existing server authorizer for connect
and publish policy. The sink's admission hook also reserves the canonical
route. Installing it replaces any other admission hook, so compose additional
restrictions before wiring the server.

```pascal
Routes:=TMediaRouter.Create(TMediaRouteConfig.CreateDefault, Policy);
Input:=TRtmpToMediaSink.Create(Routes, TRtmpBridgeConfig.CreateDefault);
Server.PublishAdmission:=Input.PublishAdmission;
Server.PacketSink:=Input;
Server.Start;
```

Use [TRTMP.Core.Routing](../Source/TRTMP.Core.Routing.pas) and
[TRTMP.RTMP.Pipeline.Bridge](../Source/TRTMP.RTMP.Pipeline.Bridge.pas).
For multiple packet sinks use the existing tee. Disable playback on shared
ingest listeners and leave the original buffer enabled when other RTMP
consumers need it. Stop and free the server before freeing the sink and
finally the router. A server session owns its reservation through release.
One worker and bounded packet queue belong to each admitted generation.
`Input.GetStats('live/test')` reports queue drops and conversion errors for
an active publisher.

Route keys are case-sensitive slash-separated ASCII paths such as
`live/test`. Query parameters are excluded. The RTMP adapter passes the
original stream name including its query to the publish policy as the
credential. Readers supply credentials separately. Reject missing or
untrusted credentials in the application policy. A missing policy or
exception denies access.

## Sending a route to RTMP

Subscribe after publisher admission. A nil subscription means access was
denied or the stream was unavailable. Poll one subscription per consumer on
its own worker. Here `Output` is a dedicated bounded `TRtmpCircularBuffer`
attached to the relay via `Client.AttachBuffer(Output)`.

```pascal
Reader:=Routes.Subscribe('live/test', Credential);
Writer:=TMediaToRtmpSink.Create(Output);
```

In each worker iteration read a bounded batch of events. Wait between
iterations when the reader has no new events. The following illustrates one
read using [TRTMP.RTMP.Media.Bridge](../Source/TRTMP.RTMP.Media.Bridge.pas).

```pascal
if Reader.Read(Event) then
begin
  Status:=Writer.Consume(Event);
  if (Status IN [brMalformed, brRejected, brUnsupported, brNeedConfig]) OR
    (Event.Kind IN [meEnd, meTimeout]) then
    RequestStop;
end;
```

A subscription follows one generation. Reauthorize and subscribe again
after publisher replacement. The output writer clears bootstrap state on
gaps and end. Keep the buffer alive until both its writer and relay stop.
On overload readers receive a gap, updated configuration and a contiguous
sequence starting at a retained or future IDR. Call `Read` regularly to
drive wait deadlines. A publisher that can request a keyframe can poll
`TakeKeyframeRequest`. Direct publisher integrations call `Reserve`, then
`Configure` before `Publish`, and finally `Release(Path, Publisher.Generation)`.

## Current format limits

- One selected audio and video track per generation. Set AudioID and VideoID
  explicitly or use -1 for track zero when present and otherwise the first
  track in the tag. A missing explicit track yields `brMissingTrack`.
- AVC configuration uses avcC. Video access units carry checked NAL ranges.
  Output uses four-byte NAL lengths. A PTS-only source requires explicit
  assurance of no video reordering before remuxing.
- Audio uses mono or stereo indexed-rate AAC-LC or OpusHead mapping family
  zero. Enable Enhanced Opus output only for a compatible receiver.
- The route preserves nanosecond presentation and decode timestamps. The
  legacy output quantizes to milliseconds from its first media DTS. Codec
  headers and media are remuxed. Use direct RTMP forwarding to preserve
  metadata, auxiliary tracks and the source wire format.

Run the two Media smoke tests in [smoke-test.sh](../smoke-test.sh) for
synthetic packet and lifecycle coverage. Browser integration is tracked
separately in the [implementation plan](rtp-rtsp-webrtc-plan.md).

## Startup and monitoring

Set MaxStartupMS independently of MaxAgeMS to limit the age of a cached
video keyframe used for a new subscription. Zero preserves the normal ring
age policy. The browser console uses 150 ms for startup and keeps two
seconds for an existing reader. When no suitable keyframe is available,
the subscription requests one and waits up to KeyframeWaitMS. A source
with infrequent IDRs that cannot service feedback may need a larger limit.

Read the publisher's Stats for current and peak retained bytes and units,
oldest unit age, longest observed keyframe wait, drops, rejections and
keyframe requests. Byte counts include retained configuration and payload
bytes. They exclude object overhead, host queues and native provider memory.
