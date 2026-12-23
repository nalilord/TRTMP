program RtpSessionSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  SysUtils, TRTMP.Core.Media, TRTMP.RTP.Packet, TRTMP.RTP.RTCP,
  TRTMP.RTP.Session, TRTMP.RTP.Feedback, TRTMP.RTP.Sender, TRTMP.RTP.Payload.AAC;

var
  Draw: Integer;

function FixedRandom: UInt32;
begin
  Inc(Draw);
  case Draw MOD 3 of
    1: Result:=100 + Draw;
    2: Result:=65535;
    else Result:=$FFFFFF00;
  end;
end;

procedure Check(OK: Boolean; const Msg: string);
begin
  if NOT OK then
    raise Exception.Create(Msg);
end;

function Bytes(const Data: array of Byte): TBytes;
begin
  Result:=nil;
  SetLength(Result, Length(Data));
  Move(Data[0], Result[0], Length(Data));
end;

function ReceiveConfig(const Send: TRtpSendConfig; SSRC: UInt32): TRtpReceiveConfig;
begin
  Result:=TRtpReceiveConfig.CreateDefault;
  Result.Track:=Send.Track;
  Result.PayloadType:=Send.Header.PayloadType;
  Result.SSRC:=SSRC;
  Result.LocalSSRC:=200;
end;

procedure TestAac;
var
  C: TRtpSendConfig;
  S: TRtpSender;
  R: TRtpReceiveSession;
  D: TMediaAccessUnit;
  Wire: TBytes;
  Units: TRtpPayloads;
  P: TRtpPacket;
  T: Int64;
begin
  C:=TRtpSendConfig.CreateDefault;
  C.Track.Kind:=mkAudio;
  C.Track.Codec:=mcAAC;
  C.Track.ClockRate:=44100;
  C.Track.Channels:=2;
  C.Track.Revision:=1;
  C.Track.Config:=MediaPayload(Bytes([$12, $10]));
  C.Header.PayloadType:=97;
  S:=TRtpSender.Create(C, FixedRandom);
  R:=TRtpReceiveSession.Create(ReceiveConfig(C, S.SSRC));
  try
    D:=Default(TMediaAccessUnit);
    D.Track:=C.Track;
    D.Payload:=MediaPayload(Bytes([1, 2, 3]));
    Check(Length(AacHbrEncode(D.Payload, 6)) = 0, 'AAC MTU');
    Check(S.Queue(D, 0) AND S.Read(0, Wire), 'Send AAC');
    Check(R.Push(Wire, 100) AND R.Read(100, D) AND (D.Payload.Size = 3) AND
      (D.Payload.Bytes[2] = 3), 'Receive AAC');
    Check(TRtpPacket.TryParse(Wire, P) AND P.Marker, 'AAC marker');
    P.Sequence:=(Integer(P.Sequence) + 1) AND 65535;
    P.Timestamp:=(Int64(P.Timestamp) + 1024) AND $FFFFFFFF;
    P.Payload:=Bytes([0, 32, 0, 16, 0, 8, 4, 5, 6]);
    Check(R.Push(P.Encode, 123) AND R.Read(123, D) AND (D.Payload.Size = 2), 'AAC aggregate');
    T:=D.PTSNS + D.DurationNS;
    Check(R.Read(123, D) AND (D.PTSNS = T) AND (D.Payload.Bytes[0] = 6), 'AAC second AU');
    Check(NOT R.Read(123, D), 'AAC exhausted');
    P.Payload[5]:=9;
    Check(NOT AacHbrDecode(P.Payload, Units), 'AAC interleaving');
    P.Payload[5]:=16;
    Check(NOT AacHbrDecode(P.Payload, Units), 'AAC invalid size');
    Check(NOT AacHbrDecode(Bytes([0, 15, 0, 8, 1]), Units), 'AAC header bits');
    C.Track.Config:=MediaPayload(Bytes([$12, $14]));
    Check(NOT AacHbrTrack(C.Track), 'AAC short frames');
  finally
    R.Free;
    S.Free;
  end;
end;

procedure TestAudio;
var
  C: TRtpSendConfig;
  S: TRtpSender;
  R, Other: TRtpReceiveSession;
  D, OutData: TMediaAccessUnit;
  W: array[0..4] of TBytes;
  Original, CopyData: TBytes;
  Resent: TRtpPayloads;
  I: Integer;
  T: UInt64;
  M, RR: TRtcpMessage;
  P: TRtpPacket;
begin
  C:=TRtpSendConfig.CreateDefault;
  C.Track.Kind:=mkAudio;
  C.Track.Codec:=mcOpus;
  C.Track.ClockRate:=48000;
  C.Track.Channels:=2;
  C.Track.Revision:=1;
  C.Track.Config:=MediaPayload(Bytes([1]));
  C.Header.PayloadType:=111;
  C.Nack:=True;
  S:=TRtpSender.Create(C, FixedRandom);
  R:=TRtpReceiveSession.Create(ReceiveConfig(C, S.SSRC));
  Other:=TRtpReceiveSession.Create(ReceiveConfig(C, 500));
  try
    D:=Default(TMediaAccessUnit);
    D.Track:=C.Track;
    Original:=Bytes([$F8, $FF, $FE]);
    D.Payload:=MediaPayload(Original);
    for I:=0 to High(W) do
    begin
      D.PTSNS:=Int64(I) * 20000000;
      T:=1000000 + I * 20000;
      Check(S.Queue(D, 1000000), 'Queue');
      Check(NOT S.Queue(D, T), 'Pending audio overwritten');
      Check(NOT S.Read(T - 1, W[I]), 'Early release');
      Check(S.Read(T, W[I]), 'Scheduled release');
      Check(TRtpPacket.TryParse(W[I], P) AND (P.Marker = (I = 0)), 'Audio marker');
    end;
    Check(NOT Other.Push(W[0], 1000), 'SSRC isolation');
    Check(R.Push(W[0], 1000) AND R.Read(1000, OutData), 'First audio');
    CopyData:=OutData.Payload.Bytes;
    Check((OutData.DurationNS = 20000000) AND (OutData.PTSNS = 1000000000) AND
      CompareMem(@Original[0], @CopyData[0], 3) AND NOT R.Stats.Synced, 'Audio timing');
    Check(R.Push(W[2], 1040) AND NOT R.Push(W[2], 1041), 'Duplicate');
    Check(NOT R.Read(1041, OutData) AND R.MissingRequest(1041, M) AND (M.PID = 0), 'NACK');
    Resent:=S.Retransmit(M, 1081000);
    Check((Length(Resent) = 1) AND R.Push(Resent[0], 1045), 'Retransmission');
    Check(R.Read(1045, OutData) AND (OutData.PTSNS = 1020000000), 'Reorder');
    Check(R.Read(1045, OutData) AND (OutData.PTSNS = 1040000000), 'Catch up');
    Check((R.Stats.HighestSequence = 65537) AND (R.Stats.ExtendedTimestamp = Int64(4294968960)),
      'Sequence and timestamp wrap');
    Check(NOT R.Push(W[1], 1046), 'Late duplicate');
    Check(Length(S.Retransmit(M, 1600000)) = 0, 'Expired cache');
    M:=S.SenderReport(1100000, UInt64(100) SHL 32);
    Check((M.Packets = 5) AND (M.Octets = 15) AND (M.Timestamp = 4544), 'Sender counts');
    R.SenderReport(M, 1100, M.NTP);
    Check(R.Stats.Synced, 'Missing sender mapping');
    Check(R.Push(W[4], 1101) AND NOT R.Read(1150, OutData), 'Wait for reorder');
    Check(R.Read(1151, OutData) AND OutData.Discontinuity, 'Idle reorder timeout');
    RR:=R.ReceiverReport(1350);
    Check((RR.Reports[0].Lost = 1) AND (RR.Reports[0].FractionLost = 51) AND
      (RR.Reports[0].DLSR = 16384) AND (RR.Reports[0].LSR = 6553600), 'Receiver counts');
    P.Sequence:=4;
    P.Timestamp:=900000;
    Check(R.Push(P.Encode, 1351) AND R.Read(1351, OutData) AND OutData.Discontinuity AND
      (R.Stats.ClockResets = 1) AND NOT R.Stats.Synced, 'Timestamp reset');
    P.Sequence:=12345;
    Check(NOT R.Push(P.Encode, 1360), 'Single outlier');
    Inc(P.Sequence);
    Check(R.Push(P.Encode, 1361) AND R.Read(1361, OutData) AND (R.Stats.Restarts = 1), 'Restart');
    P.SSRC:=500;
    M.SSRC:=500;
    M.Timestamp:=P.Timestamp;
    Other.SenderReport(M, 1300, M.NTP);
    Check(Other.Push(P.Encode, 1361) AND Other.Read(1361, OutData) AND
      (Other.Stats.Accepted = 1), 'Independent SSRC');
    Check(Other.Stats.Synced AND (OutData.PTSNS = 1300000000), 'Sender report before media');
    Other.SenderReport(M, 1370, M.NTP + (UInt64(60) SHL 32));
    Check(NOT Other.Stats.Synced AND (Other.Stats.ClockResets = 1), 'Invalid clock offset');
  finally
    Other.Free;
    R.Free;
    S.Free;
  end;
end;

procedure TestSharedTimeline;
var
  C: TRtpSendConfig;
  Audio, Video: TRtpSender;
  A, V: TMediaAccessUnit;
  Wire: TBytes;
  AP, VP: TRtpPacket;
  ATick, VTick: UInt32;
  Seq: Word;
begin
  C:=TRtpSendConfig.CreateDefault;
  C.Track.Kind:=mkAudio;
  C.Track.Codec:=mcOpus;
  C.Track.ClockRate:=48000;
  C.Track.Channels:=2;
  C.Track.Revision:=1;
  C.Track.Config:=MediaPayload(Bytes([1]));
  C.Header.PayloadType:=111;
  Audio:=TRtpSender.Create(C, FixedRandom);
  Video:=nil;
  try
    A:=Default(TMediaAccessUnit);
    A.Track:=C.Track;
    A.Payload:=MediaPayload(Bytes([$F8, $FF, $FE]));
    C.Track.Kind:=mkVideo;
    C.Track.Codec:=mcH264;
    C.Track.ClockRate:=90000;
    C.Track.Channels:=0;
    C.Track.Config:=nil;
    C.InjectParameters:=False;
    C.Header.PayloadType:=102;
    Video:=TRtpSender.Create(C, FixedRandom);
    V:=Default(TMediaAccessUnit);
    V.Track:=C.Track;
    V.Payload:=MediaPayload(Bytes([$65, 1, 2]));
    V.Keyframe:=True;
    V.PTSNS:=400000000;
    A.PTSNS:=440000000;
    Video.Anchor(V.PTSNS, 1000000);
    Audio.Anchor(V.PTSNS, 1000000);
    Check(Video.Queue(V, 1000000) AND Video.Read(1000000, Wire) AND
      TRtpPacket.TryParse(Wire, VP), 'First video at origin');
    Check(Audio.Queue(A, 1010000) AND NOT Audio.Read(1039999, Wire) AND
      Audio.Read(1040000, Wire) AND TRtpPacket.TryParse(Wire, AP) AND AP.Marker,
      'Audio preserves 40 ms offset despite early queue');
    ATick:=Audio.SenderReport(1100000, 0).Timestamp;
    VTick:=Video.SenderReport(1100000, 0).Timestamp;
    Check((RtpDelta32(ATick, AP.Timestamp) = 2880) AND
      (RtpDelta32(VTick, VP.Timestamp) = 9000), 'Common sender report wall clock');
    Seq:=Audio.NextSequence;
    Audio.Anchor(0, 1100000);
    Video.Anchor(0, 1100000);
    Check((Audio.NextSequence = Seq) AND (Audio.TimestampBase = ATick) AND
      (Video.TimestampBase = VTick), 'Resync preserves sequence and elapsed time');
    A.PTSNS:=0;
    Check(Audio.Queue(A, 1150000) AND Audio.Read(1150000, Wire) AND
      TRtpPacket.TryParse(Wire, AP) AND (AP.Timestamp = ATick), 'Late audio uses origin');
  finally
    Video.Free;
    Audio.Free;
  end;
end;

procedure TestVideoOverload;
var
  Slow, Healthy: TRtpFeedback;
  I: Integer;
begin
  Slow:=TRtpFeedback.Create(100, 96000, 160000);
  Healthy:=TRtpFeedback.Create(101, 96000, 4000000);
  try
    for I:=0 to 9 do
    begin
      Check(Slow.AllowVideo(I * 100, 3000, I = 0), 'Video starts');
      Check(Healthy.AllowVideo(I * 100, 3000, I = 0), 'Healthy starts');
    end;
    Check(NOT Slow.AllowVideo(1000, 3000, False) AND Slow.HoldingVideo, 'Suspend overloaded viewer');
    Check(Healthy.AllowVideo(1000, 3000, False) AND NOT Healthy.HoldingVideo, 'Other viewer continuous');
    Check(NOT Slow.AllowVideo(1200, 3000, True), 'Minimum suspension');
    Check(NOT Slow.AllowVideo(1600, 3000, False), 'Reject dependent video');
    Check(Slow.AllowVideo(1700, 3000, True) AND NOT Slow.HoldingVideo, 'IDR recovery');
    for I:=2 to 15 do
      Check(NOT Slow.AllowVideo(I * 1000, 11000, True), 'Oversized IDR');
    Check(NOT Slow.AllowVideo(16000, 11000, True) AND (Slow.Reason = srVideoOverload) AND
      NOT Slow.CanSend(16000), 'Persistent overload closes');
    Check(Healthy.AllowVideo(16000, 11000, True), 'Healthy viewer survives');
  finally
    Healthy.Free;
    Slow.Free;
  end;
end;

procedure TestFeedback;
var
  F: TRtpFeedback;
  B: TRtcpBlock;
  I, J: Integer;
begin
  B:=Default(TRtcpBlock);
  B.SSRC:=7;
  F:=TRtpFeedback.Create(7, 96000, 4000000);
  try
    F.Sent(0, 1000);
    B.FractionLost:=26;
    B.HighestSequence:=$FFFFFFFE;
    F.Report(1000, 0, B);
    Check(F.Rate = 2000000, 'Loss reduction');
    F.Sent(1200, 1000);
    B.FractionLost:=0;
    B.HighestSequence:=1;
    F.Report(2000, 0, B);
    Check(F.Rate = 2080000, 'Bounded recovery');
    F.Sent(2050, 500, True);
    F.Sent(2060, 500, True);
    Inc(B.HighestSequence);
    F.Report(2600, 0, B);
    Check(F.Rate = 1040000, 'Repaired loss reduction');
    for I:=1 to 5 do
    begin
      F.Sent(1900 + I * 1000, 500);
      F.Report(2000 + I * 1000, 0, B);
      Check(F.CanSend(2000 + I * 1000) = (I < 5), 'Media timeout');
    end;
    Check(F.Reason = srNoProgress, 'Stalled reports');
  finally
    F.Free;
  end;
  F:=TRtpFeedback.Create(7, 96000, 4000000);
  try
    F.Sent(0, 1000);
    B.SSRC:=8;
    F.Report(14000, 0, B);
    Check(F.CanSend(14999) AND NOT F.CanSend(15000) AND (F.Reason = srNoReports), 'Missing reports');
  finally
    F.Free;
  end;
  F:=TRtpFeedback.Create(7, 96000, 4000000);
  try
    B.SSRC:=7;
    B.LSR:=65536;
    B.FractionLost:=128;
    for I:=1 to 3 do
    begin
      for J:=1 to 1000 do
        F.Sent((I - 1) * 5000 + (J - 1) * 5, 1000);
      Inc(B.HighestSequence, 500);
      F.Report(I * 5000, 131072, B);
    end;
    Check((F.RTT = 1000) AND (F.Reason = srCongestion) AND NOT F.CanSend(15000), 'Congestion breaker');
  finally
    F.Free;
  end;
end;

procedure TestVideo;
var
  C: TRtpSendConfig;
  S: TRtpSender;
  R: TRtpReceiveSession;
  D, OutData: TMediaAccessUnit;
  Wire, Picture, Back: TBytes;
  P: TRtpPacket;
  Feedback: TRtcpMessage;
  I, N: Integer;
  NowUS: UInt64;
begin
  C:=TRtpSendConfig.CreateDefault;
  C.Track.Kind:=mkVideo;
  C.Track.Codec:=mcH264;
  C.Track.ClockRate:=90000;
  C.Track.Revision:=1;
  C.Track.Config:=MediaPayload(Bytes([1, 66, 0, 31, 255, 225, 0, 2, $67, 1, 1, 0, 2, $68, 2]));
  C.Header.PayloadType:=102;
  C.Header.HasExtension:=True;
  C.Header.ExtensionProfile:=$BEDE;
  C.Header.Extension:=Bytes([0, 0, 0, 0]);
  C.ProtectionBytes:=16;
  C.PathMTU:=128;
  C.MaxBitrate:=1000000;
  C.Pli:=True;
  S:=TRtpSender.Create(C, FixedRandom);
  R:=TRtpReceiveSession.Create(ReceiveConfig(C, S.SSRC));
  try
    D:=Default(TMediaAccessUnit);
    D.Track:=C.Track;
    D.Keyframe:=True;
    SetLength(Picture, 200);
    Picture[0]:=$65;
    for I:=1 to High(Picture) do
      Picture[I]:=I;
    D.Payload:=MediaPayload(Picture);
    for I:=0 to 2 do
    begin
      if I = 2 then
      begin
        N:=S.NextSequence;
        Inc(C.Track.Revision);
        C.Track.Config:=MediaPayload(Bytes([1, 66, 0, 31, 255, 225, 0, 2, $67, 3, 1, 0, 2, $68, 4]));
        S.UpdateH264(C.Track);
        Check((S.NextSequence = N) AND NOT S.Queue(D, 200000), 'Reject stale H264 revision');
        D.Track:=C.Track;
      end;
      D.PTSNS:=I * 100000000;
      NowUS:=D.PTSNS DIV 1000;
      Check(S.Queue(D, NowUS), 'Queue video');
      N:=0;
      while S.Busy do
      begin
        NowUS:=S.DueUS;
        Check(S.Read(NowUS, Wire) AND TRtpPacket.TryParse(Wire, P), 'Packet output');
        Check((Length(Wire) <= 64) AND (P.Marker <> S.Busy), 'MTU and marker');
        if (I <> 1) OR (N <> 2) then
          Check(R.Push(Wire, NowUS DIV 1000), 'Receive video');
        if S.Busy then
          Check(NOT S.Read(NowUS, Wire), 'Pacer');
        Inc(N);
      end;
      Check(N > 4, 'Fragmentation');
      if I = 1 then
      begin
        Check(NOT R.Read(180, OutData) AND R.NeedsKeyframe, 'Damaged picture');
        Feedback:=Default(TRtcpMessage);
        Feedback.Kind:=rkPli;
        Feedback.MediaSSRC:=S.SSRC;
        Check(S.RequestKeyframe(Feedback, 180000) AND NOT S.RequestKeyframe(Feedback, 181000), 'PLI coalescing');
      end else
      begin
        Check(R.Read(NowUS DIV 1000, OutData) AND OutData.Keyframe AND
          (OutData.Payload.PartCount = 3), 'In-band parameter sets');
        Back:=OutData.Payload.Bytes;
        if I = 2 then
          Check((Back[1] = 3) AND (Back[3] = 4), 'Updated H264 parameter sets');
        Check((Length(Back) = 204) AND CompareMem(@Picture[0], @Back[4], 200), 'H264 bytes');
        Check(OutData.Discontinuity = (I = 2), 'Recovery');
      end;
    end;
  finally
    R.Free;
    S.Free;
  end;
end;

function Half: UInt32;
begin
  Result:=$80000000;
end;

procedure TestSchedule;
var
  Timer: TRtcpSchedule;
  M: TRtcpMessage;
  Parts: TRtcpMessages;
  Due: UInt64;
begin
  Timer:=TRtcpSchedule.Create(500, 'test', 64000, 48, Half);
  try
    M:=Default(TRtcpMessage);
    M.Kind:=rkReceiverReport;
    M.SSRC:=123;
    Due:=Timer.NextMS;
    Check((Due = 2552) AND NOT Timer.Due(Due - 1), 'First interval');
    Check(ParseRtcp(Timer.Emit(Due, M), Parts) AND (Length(Parts) = 2) AND
      (Parts[1].CName = 'test'), 'Periodic RR');
    Check((Timer.NextMS = Due + 4104) AND (Length(Timer.Emit(Due, M)) = 0), 'Report interval');
    Check(ParseRtcp(Timer.Emit(Due + 1, M, True), Parts) AND (Parts[2].Kind = rkBye), 'Goodbye');
    Check(Length(Timer.Emit(Due + 2, M, True)) = 0, 'Duplicate goodbye');
  finally
    Timer.Free;
  end;
end;

begin
  TestFeedback;
  TestVideoOverload;
  TestSharedTimeline;
  TestSchedule;
  TestAudio;
  TestVideo;
  TestAac;
  WriteLn('RTP session tests PASS');
end.
