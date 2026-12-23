program MediaBridgeSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  SysUtils, TRTMP.Core.Audio, TRTMP.RTMP.Pipeline.Bridge, TRTMP.RTMP.Auth, TRTMP.Core.Media,
  TRTMP.Core.Routing, TRTMP.RTMP.Media.Packet,
  TRTMP.RTMP.Media.Buffer, TRTMP.RTMP.Media.Bridge, TRTMP.RTMP.Types;

type
  TPolicy = class(TInterfacedObject, IMediaAuthorizer)
    function Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
  end;

function TPolicy.Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
begin
  Result:=Path = 'live/test';
end;

procedure Check(OK: Boolean; const Msg: string);
begin
  if NOT OK then
    raise Exception.Create(Msg);
end;

function Feed(Reader: TRtmpMediaReader; M: TRtmpMessageType; Time: UInt32;
  const Bytes: array of Byte): TBridgeResult;
var
  Packet: TRtmpPacket;
  B: TBytes;
begin
  SetLength(B, Length(Bytes));
  Move(Bytes[0], B[0], Length(B));
  Packet:=TRtmpPacket.Create(M, Time, 0, 1, 4, TRtmpSharedPayload.Create(B), [], 1);
  try
    Result:=Reader.Consume(Packet);
  finally
    Packet.Free;
  end;
end;

procedure TestVideo(Enhanced: Boolean);
var
  Router: TMediaRouter;
  Reader: TRtmpMediaReader;
  Buffer: TRtmpCircularBuffer;
  Writer: TMediaToRtmpSink;
  Sub: IMediaSubscription;
  E: TMediaEvent;
  B: TBytes;
  Packets: TRtmpPacketArray;
  Origin: Int64;
begin
  Router:=TMediaRouter.Create(TMediaRouteConfig.CreateDefault, TPolicy.Create);
  Buffer:=TRtmpCircularBuffer.Create(32, 65536);
  Writer:=TMediaToRtmpSink.Create(Buffer);
  Reader:=TRtmpMediaReader.Create(Router.Reserve('live/test', ''));
  try
    Check(Feed(Reader, mtVideo, 0, [$17, 1, 0, 0, 0, 1, $65]) = brNeedConfig, 'No config');
    Check(Feed(Reader, mtAudio, 0, [$AF, 0, $12, $10]) = brConfigured, 'AAC');
    Check(Feed(Reader, mtVideo, 0, [$17, 0, 0, 0, 0, 1, 66, 0, 31, $FC, $E1, 0, 2, $67, 1, 1, 0, 2, $68, 2]) =
      brConfigured, 'AVC');
    Check(Feed(Reader, mtVideo, 0, [$17, 1, 0, 0, 0, 9, $65]) = brMalformed, 'Truncated NAL');
    Origin:=Int64(4294967294) * 1000000;
    if Enhanced then
    begin
      Inc(Origin, 482);
      Check(Feed(Reader, mtVideo, $FFFFFFFE, [$97, 2, 0, 1, $E2, 1, 97, 118, 99, 49,
        $FF, $FF, $FE, 1, $06, 2, $65, 123]) = brPublished, 'Enhanced AVC');
    end else
      Check(Feed(Reader, mtVideo, $FFFFFFFE, [$17, 1, $FF, $FF, $FE, 1, $06, 2, $65, 123]) =
        brPublished, 'Legacy AVC');
    Check(Feed(Reader, mtAudio, 2, [$AF, 1, 33, 22]) = brPublished, 'Audio');
    Sub:=Router.Subscribe('live/test', '');
    while Sub.Read(E) do
    begin
      if E.Kind = meUnit then
        if E.Data.Track.Kind = mkVideo then
        begin
          Check(E.Data.DTSNS = Origin, 'DTS');
          Check(E.Data.PTSNS = Origin - 2000000, 'Composition');
          Check(E.Data.Keyframe AND (E.Data.Payload.PartCount = 2), 'IDR');
        end else
          Check(E.Data.DTSNS = Int64(4294967298) * 1000000, 'Wrap');
      Check(Writer.Consume(E) IN [brIgnored, brPublished, brConfigured], 'Output');
    end;
    Packets:=Buffer.GetSnapshot;
    Check(Length(Packets) = 4, 'Packet count');
    Check(Packets[0].HasFlag(pfIsCodecConfig) AND Packets[1].HasFlag(pfIsCodecConfig), 'Headers');
    B:=Packets[2].Payload.Bytes;
    Check((Length(B) = 16) AND (B[4] = $FE) AND (B[8] = 1) AND (B[9] = 6) AND
      (B[13] = 2) AND (B[14] = $65) AND (B[15] = 123), 'NAL remux');
    Check(Packets[3].Timestamp = UInt32(4 - Ord(Enhanced)), 'Quantization');
    B:=Packets[3].Payload.Bytes;
    Check((Length(B) = 4) AND (B[2] = 33) AND (B[3] = 22), 'AAC payload');
    Check(Feed(Reader, mtVideo, 5, [$17, 0, 0, 0, 0, 1]) = brMalformed, 'Invalid replacement config');
    Check(Feed(Reader, mtVideo, 6, [$17, 1, 0, 0, 0, 1, $65]) = brNeedConfig, 'Reused invalidated config');
    Check(Feed(Reader, mtVideo, 7, [$17, 0, 0, 0, 0, 1, 66, 0, 31, $FC, $E1, 0, 2, $67, 1, 1, 0, 2, $68, 3]) =
      brConfigured, 'New config');
    Check(Feed(Reader, mtVideo, 8, [$17, 1, 0, 0, 0, 1, $65]) = brPublished, 'New IDR');
    repeat
      Check(Sub.Read(E), 'Missing new bootstrap');
      Check(Writer.Consume(E) IN [brIgnored, brPublished, brConfigured], 'New bootstrap');
    until E.Kind = meUnit;
    Check((Buffer.Count = 3) AND Buffer.PeekLatest.HasFlag(pfIsKeyframe), 'Bootstrap replacement');
    Check(Buffer.PeekLatest.SequenceNo > 4, 'Buffer sequence restarted');
    E.Kind:=meUnit;
    E.Data.HasDTS:=False;
    Check(Writer.Consume(E) = brUnsupported, 'Unknown decode order');
  finally
    Reader.Free;
    Writer.Free;
    Buffer.Free;
    Router.Free;
  end;
end;

procedure TestOpus;
var
  Router: TMediaRouter;
  Reader: TRtmpMediaReader;
  Buffer: TRtmpCircularBuffer;
  Writer: TMediaToRtmpSink;
  Sub: IMediaSubscription;
  E: TMediaEvent;
begin
  Router:=TMediaRouter.Create(TMediaRouteConfig.CreateDefault, TPolicy.Create);
  Buffer:=TRtmpCircularBuffer.Create(32, 65536);
  Writer:=TMediaToRtmpSink.Create(Buffer, True);
  Reader:=TRtmpMediaReader.Create(Router.Reserve('live/test', ''), 1);
  try
    Check(Feed(Reader, mtAudio, 0, [$90, 79, 112, 117, 115, 0]) = brMissingTrack, 'Selection');
    Check(Feed(Reader, mtAudio, 0, [$95, 0, 79, 112, 117, 115, 1,
      79, 112, 117, 115, 72, 101, 97, 100, 1, 2, 0, 0, $80, $BB, 0, 0, 0, 0, 0]) =
      brConfigured, 'OpusHead');
    Check(Feed(Reader, mtAudio, 4, [$95, 1, 79, 112, 117, 115, 1, $F8, $FF, $FE]) =
      brPublished, 'Opus');
    Sub:=Router.Subscribe('live/test', '');
    while Sub.Read(E) do
      Writer.Consume(E);
    Check((Buffer.Count = 2) AND (Buffer.PeekLatest.Payload.Bytes[5] = $F8), 'Opus remux');
  finally
    Reader.Free;
    Writer.Free;
    Buffer.Free;
    Router.Free;
  end;
end;

procedure TestIngress;
var
  Router: TMediaRouter;
  Sink: TRtmpToMediaSink;
  C: TRtmpPublishAuthorizationContext;
  Config: TRtmpBridgeConfig;
  Reader: IMediaSubscription;
  E: TMediaEvent;
  I: Integer;
  Found: Boolean;

  procedure Send(const Bytes: array of Byte);
  var
    Packet: TRtmpPacket;
    B: TBytes;
  begin
    SetLength(B, Length(Bytes));
    Move(Bytes[0], B[0], Length(B));
    Packet:=TRtmpPacket.Create(mtAudio, 1, 0, 1, 4, TRtmpSharedPayload.Create(B), [], 1);
    try
      Sink.HandlePacket('live/test?token=x', Packet);
    finally
      Packet.Free;
    end;
  end;

begin
  Router:=TMediaRouter.Create(TMediaRouteConfig.CreateDefault, TPolicy.Create);
  Config:=TRtmpBridgeConfig.CreateDefault;
  Config.MaxBytes:=16;
  Sink:=TRtmpToMediaSink.Create(Router, Config);
  try
    C:=Default(TRtmpPublishAuthorizationContext);
    C.App:='live';
    C.StreamName:='test?token=x';
    Check(Sink.PublishAdmission.AdmitPublish(1, C).Allowed, 'Admission');
    Check(NOT Sink.PublishAdmission.AdmitPublish(2, C).Allowed, 'Duplicate admission');
    Reader:=Router.Subscribe('live/test', '');
    Send([$AF, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
    Send([$AF, 0, $12, $10]);
    Send([$AF, 1, 123]);
    Found:=False;
    for I:=1 to 200 do
    begin
      while Reader.Read(E) do
        if E.Kind = meUnit then
          Found:=E.Data.Payload.Bytes[0] = 123;
      if Found then
        Break;
      Sleep(5);
    end;
    Check(Found, 'Asynchronous ingest');
    Check(Sink.GetStats('live/test').Dropped = 1, 'Drop count');
    Sink.PublishAdmission.ReleasePublish(1);
    Check(Reader.Read(E) AND (E.Kind = meEnd), 'End generation');
    Check(Sink.PublishAdmission.AdmitPublish(2, C).Allowed, 'Readmission');
    Sink.PublishAdmission.ReleasePublish(1);
    Check(Router.Subscribe('live/test', '') <> nil, 'Stale release');
    Sink.PublishAdmission.ReleasePublish(2);
  finally
    Sink.Free;
    Router.Free;
  end;
end;

begin
  try
    RequireAudioConverter(nil, mcOpus);
    Check(False, 'Missing converter accepted');
  except
    on E: EMediaAudio do
      Check(E.Message <> '', 'Missing converter error');
  end;
  TestIngress;
  TestVideo(False);
  TestVideo(True);
  TestOpus;
  WriteLn('Media bridge PASS');
end.
