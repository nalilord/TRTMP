unit TRTMP.RTP.Session;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media, TRTMP.RTP.Packet, TRTMP.RTP.RTCP,
  TRTMP.RTP.Payload.H264;

type
  TRtpReceiveConfig = record
    Track: TMediaTrack;
    SSRC, LocalSSRC: UInt32;
    PayloadType: Byte;
    Window, MaxPacket, MaxExtension: Integer;
    ReorderMS, PictureMS, ClockJumpMS: Cardinal;
    class function CreateDefault: TRtpReceiveConfig; static;
  end;

  TRtpReceiveStats = record
    Accepted, Late, Reordered, Duplicate, Invalid, Missing, Dropped, Restarts, ClockResets: UInt64;
    HighestSequence, ExtendedTimestamp: Int64;
    Jitter: UInt32;
    Synced: Boolean;
  end;

  // One owner thread per session. All NowMS values use the same monotonic clock.
  TRtpReceiveSession = class
  private type
    TSlot = record
      Used: Boolean;
      Sequence: Int64;
      Arrival: UInt64;
      Packet: TRtpPacket;
    end;
  private
    FConfig: TRtpReceiveConfig;
    FStats: TRtpReceiveStats;
    FSlots: array of TSlot;
    FAssembler: TH264Assembler;
    FAac: TRtpPayloads;
    FAacIndex: Integer;
    FAacPTS: Int64;
    FAacArrival: UInt64;
    FExpected, FBase, FLastTS, FAnchorTS, FAnchorNS, FLastPTS, FTransit: Int64;
    FStarted, FHaveTime, FHavePTS, FGap, FNeedIDR, FHaveTransit: Boolean;
    FBadSequence, FCount: Integer;
    FReceived, FReported, FExpectedPrior, FLastSRAt: UInt64;
    FLastSR, FPendingTimestamp: UInt32;
    FPendingNS: Int64;
    FPendingReport: Boolean;
    FJitter: Int64;
    function ReadAac(out Data: TMediaAccessUnit): Boolean;
    function FindFirst: Integer;
    procedure LosePicture;
    procedure Start(Sequence: Word);
    function Presentation(Timestamp: UInt32; Arrival: UInt64): Int64;
  public
    constructor Create(const Config: TRtpReceiveConfig);
    destructor Destroy; override;
    function Push(const Wire: TBytes; NowMS: UInt64): Boolean;
    function Read(NowMS: UInt64; out Data: TMediaAccessUnit): Boolean;
    procedure SenderReport(const SR: TRtcpMessage; NowMS, LocalNTP: UInt64);
    function ReceiverReport(NowMS: UInt64): TRtcpMessage;
    function MissingRequest(NowMS: UInt64; out Nack: TRtcpMessage): Boolean;
    property Stats: TRtpReceiveStats read FStats;
    property NeedsKeyframe: Boolean read FNeedIDR;
  end;

function RtpRescale(Value: Int64; FromRate, ToRate: Integer): Int64;
function RtpDelta32(A, B: UInt32): Int64;

implementation

uses
  TRTMP.RTP.Payload.Opus, TRTMP.RTP.Payload.AAC;

function RtpRescale(Value: Int64; FromRate, ToRate: Integer): Int64;
begin
  Result:=(Value DIV FromRate) * ToRate + ((Value MOD FromRate) * ToRate) DIV FromRate;
end;

function RtpDelta32(A, B: UInt32): Int64;
begin
  Result:=Int64(A) - Int64(B);
  if Result > High(Int32) then
    Dec(Result, Int64(1) SHL 32)
  else if Result < Low(Int32) then
    Inc(Result, Int64(1) SHL 32);
end;

function NtpDeltaNS(A, B: UInt64): Int64;
begin
  Result:=RtpDelta32(A SHR 32, B SHR 32) * 1000000000 +
    ((Int64(A AND $FFFFFFFF) - Int64(B AND $FFFFFFFF)) * 1000000000) DIV (Int64(1) SHL 32);
end;

class function TRtpReceiveConfig.CreateDefault: TRtpReceiveConfig;
begin
  Result:=Default(TRtpReceiveConfig);
  Result.Window:=128;
  Result.MaxPacket:=2048;
  Result.MaxExtension:=256;
  Result.ReorderMS:=50;
  Result.PictureMS:=250;
  Result.ClockJumpMS:=2000;
end;

constructor TRtpReceiveSession.Create(const Config: TRtpReceiveConfig);
begin
  inherited Create;
  // An inbound H.264 stream can supply its configuration in the first IDR.
  if (NOT Config.Track.Valid AND NOT ((Config.Track.Codec = mcH264) AND
    (Config.Track.Kind = mkVideo) AND (Config.Track.ClockRate = 90000) AND
    (Config.Track.Config = nil))) OR ((Config.Track.Codec = mcAAC) AND NOT AacHbrTrack(Config.Track)) OR
    (Config.SSRC = Config.LocalSSRC) OR (Config.PayloadType > 127) OR
    (Config.Window < 2) OR (Config.Window > 2048) OR (Config.MaxPacket < 13) OR
    (Config.MaxPacket > 65535) OR (Config.MaxExtension < 0) OR (Config.ReorderMS = 0) OR
    (Config.PictureMS = 0) OR (Config.ClockJumpMS = 0) then
    raise EArgumentException.Create('Invalid RTP receive configuration');
  FConfig:=Config;
  SetLength(FSlots, Config.Window);
  if Config.Track.Codec = mcH264 then
  begin
    FAssembler:=TH264Assembler.Create(8388608, 8192, Config.PictureMS);
    FNeedIDR:=True;
  end;
end;

destructor TRtpReceiveSession.Destroy;
begin
  FAssembler.Free;
  inherited Destroy;
end;

procedure TRtpReceiveSession.LosePicture;
begin
  FGap:=True;
  if FAssembler <> nil then
  begin
    FAssembler.Reset;
    FNeedIDR:=True;
  end;
end;

procedure TRtpReceiveSession.Start(Sequence: Word);
var
  I: Integer;
begin
  if FStarted then
  begin
    Inc(FStats.Restarts);
    FAac:=nil;
    for I:=0 to High(FSlots) do
      FSlots[I]:=Default(TSlot);
    FCount:=0;
    FHaveTime:=False;
    FHaveTransit:=False;
    FStats.Synced:=False;
    FLastSR:=0;
    FPendingReport:=False;
    FJitter:=0;
    LosePicture;
  end;
  FStarted:=True;
  FBadSequence:=-1;
  FBase:=Sequence;
  FExpected:=Sequence;
  FStats.HighestSequence:=Sequence;
  FExpectedPrior:=0;
  FReceived:=0;
  FReported:=0;
end;

function TRtpReceiveSession.Push(const Wire: TBytes; NowMS: UInt64): Boolean;
var
  P: TRtpPacket;
  Seq, Delta, Transit: Int64;
  I: Integer;
begin
  Result:=False;
  if NOT TRtpPacket.TryParse(Wire, P, FConfig.MaxPacket, FConfig.MaxExtension) OR
    (P.SSRC <> FConfig.SSRC) OR (P.PayloadType <> FConfig.PayloadType) OR
    (Length(P.Payload) = 0) then
  begin
    Inc(FStats.Invalid);
    Exit;
  end;
  if NOT FStarted then
    Start(P.Sequence);
  Delta:=Int64(P.Sequence) - (FStats.HighestSequence AND $FFFF);
  if Delta > 32767 then
    Dec(Delta, 65536)
  else if Delta < -32768 then
    Inc(Delta, 65536);
  // A single outlier must not advance the replay window.
  if (Delta >= 3000) OR (Delta < -FConfig.Window) then
  begin
    if FBadSequence <> P.Sequence then
    begin
      FBadSequence:=(Integer(P.Sequence) + 1) AND 65535;
      Inc(FStats.Invalid);
      Exit;
    end;
    Start(P.Sequence);
    Delta:=0;
  end;
  FBadSequence:=-1;
  Seq:=FStats.HighestSequence + Delta;
  if Seq < FExpected then
  begin
    Inc(FStats.Late);
    Exit;
  end;
  I:=Seq MOD FConfig.Window;
  if FSlots[I].Used AND (FSlots[I].Sequence = Seq) then
  begin
    Inc(FStats.Duplicate);
    Exit;
  end;
  if Seq >= FExpected + FConfig.Window then
  begin
    LosePicture;
    while Seq >= FExpected + FConfig.Window do
    begin
      I:=FExpected MOD FConfig.Window;
      if FSlots[I].Used then
      begin
        FSlots[I]:=Default(TSlot);
        Dec(FCount);
        Inc(FStats.Dropped);
      end else
        Inc(FStats.Missing);
      Inc(FExpected);
    end;
    I:=Seq MOD FConfig.Window;
  end;
  Transit:=RtpDelta32(UInt32(RtpRescale(NowMS, 1000, FConfig.Track.ClockRate) AND $FFFFFFFF), P.Timestamp);
  if FHaveTransit then
  begin
    Delta:=Abs(RtpDelta32(UInt32(Transit AND $FFFFFFFF), UInt32(FTransit AND $FFFFFFFF)));
    Inc(FJitter, Delta - ((FJitter + 8) DIV 16));
  end;
  FTransit:=Transit;
  FHaveTransit:=True;
  FStats.Jitter:=FJitter DIV 16;
  if Seq < FStats.HighestSequence then
    Inc(FStats.Reordered);
  if Seq > FStats.HighestSequence then
    FStats.HighestSequence:=Seq;
  FSlots[I].Sequence:=Seq;
  FSlots[I].Arrival:=NowMS;
  FSlots[I].Packet:=P;
  FSlots[I].Used:=True;
  Inc(FCount);
  Inc(FReceived);
  Inc(FStats.Accepted);
  Result:=True;
end;

function TRtpReceiveSession.FindFirst: Integer;
var
  I: Integer;
begin
  Result:=-1;
  for I:=0 to High(FSlots) do
    if FSlots[I].Used AND ((Result < 0) OR (FSlots[I].Sequence < FSlots[Result].Sequence)) then
      Result:=I;
end;

function TRtpReceiveSession.MissingRequest(NowMS: UInt64; out Nack: TRtcpMessage): Boolean;
var
  I, Gap: Integer;
begin
  Nack:=Default(TRtcpMessage);
  I:=FindFirst;
  Result:=False;
  if (I < 0) OR (FSlots[I].Sequence = FExpected) OR
    (NowMS - FSlots[I].Arrival >= FConfig.ReorderMS) then
    Exit;
  Gap:=FSlots[I].Sequence - FExpected;
  if Gap > 17 then
    Gap:=17;
  Nack.Kind:=rkNack;
  Nack.SSRC:=FConfig.LocalSSRC;
  Nack.MediaSSRC:=FConfig.SSRC;
  Nack.PID:=FExpected AND $FFFF;
  Nack.Mask:=(1 SHL (Gap - 1)) - 1;
  Result:=True;
end;

function TRtpReceiveSession.Presentation(Timestamp: UInt32; Arrival: UInt64): Int64;
var
  Delta: Int64;
begin
  if FHaveTime then
  begin
    Delta:=RtpDelta32(Timestamp, UInt32(FLastTS AND $FFFFFFFF));
    if Abs(Delta) * 1000 > Int64(FConfig.ClockJumpMS) * FConfig.Track.ClockRate then
    begin
      Inc(FStats.ClockResets);
      LosePicture;
      FHaveTime:=False;
      FStats.Synced:=False;
    end else
      Inc(FLastTS, Delta);
  end;
  if NOT FHaveTime then
  begin
    FLastTS:=Timestamp;
    FAnchorTS:=FLastTS;
    FAnchorNS:=Int64(Arrival) * 1000000;
    if FPendingReport then
    begin
      Delta:=FPendingNS + RtpRescale(RtpDelta32(Timestamp, FPendingTimestamp),
        FConfig.Track.ClockRate, 1000000000) - FAnchorNS;
      if Abs(Delta) <= Int64(FConfig.ClockJumpMS) * 1000000 then
      begin
        Inc(FAnchorNS, Delta);
        FStats.Synced:=True;
      end;
      FPendingReport:=False;
    end;
    FHaveTime:=True;
  end;
  FStats.ExtendedTimestamp:=FLastTS;
  Result:=FAnchorNS + RtpRescale(FLastTS - FAnchorTS, FConfig.Track.ClockRate, 1000000000);
  if FHavePTS AND (Result < FLastPTS) then
    Result:=FLastPTS;
end;

function TRtpReceiveSession.ReadAac(out Data: TMediaAccessUnit): Boolean;
begin
  Data:=Default(TMediaAccessUnit);
  Data.Track:=FConfig.Track;
  Data.ArrivalMS:=FAacArrival;
  Data.Discontinuity:=FGap;
  FGap:=False;
  Data.Payload:=MediaPayload(FAac[FAacIndex]);
  Data.PTSNS:=FAacPTS + RtpRescale(FAacIndex * 1024, FConfig.Track.ClockRate, 1000000000);
  Inc(FAacIndex);
  Data.DurationNS:=FAacPTS + RtpRescale(FAacIndex * 1024, FConfig.Track.ClockRate, 1000000000) - Data.PTSNS;
  if FAacIndex = Length(FAac) then
    FAac:=nil;
  FLastPTS:=Data.PTSNS;
  FHavePTS:=True;
  Result:=True;
end;

function TRtpReceiveSession.Read(NowMS: UInt64; out Data: TMediaAccessUnit): Boolean;
var
  I, Samples: Integer;
  Item: TSlot;
  PTS: Int64;
  Status: TH264Result;
begin
  Result:=False;
  Data:=Default(TMediaAccessUnit);
  if Length(FAac) > 0 then
    Exit(ReadAac(Data));
  if (FAssembler <> nil) AND FAssembler.Expire(NowMS) then
  begin
    FNeedIDR:=True;
    FGap:=True;
    Inc(FStats.Dropped);
  end;
  while FCount > 0 do
  begin
    I:=FExpected MOD FConfig.Window;
    if NOT FSlots[I].Used then
    begin
      I:=FindFirst;
      if NowMS - FSlots[I].Arrival < FConfig.ReorderMS then
        Exit;
      Inc(FStats.Missing, FSlots[I].Sequence - FExpected);
      FExpected:=FSlots[I].Sequence;
      LosePicture;
    end;
    Item:=FSlots[I];
    FSlots[I]:=Default(TSlot);
    Dec(FCount);
    Inc(FExpected);
    PTS:=Presentation(Item.Packet.Timestamp, Item.Arrival);
    if FAssembler <> nil then
    begin
      Status:=FAssembler.Push(Item.Packet, NowMS, Data);
      if Data.Discontinuity OR (Status = hrDropped) then
      begin
        FNeedIDR:=True;
        FGap:=True;
        Inc(FStats.Dropped);
      end;
      if Status <> hrPicture then
        Continue;
      if FNeedIDR AND NOT Data.Keyframe then
      begin
        Inc(FStats.Dropped);
        Continue;
      end;
      FNeedIDR:=False;
    end else if FConfig.Track.Codec = mcAAC then
    begin
      if NOT Item.Packet.Marker OR NOT AacHbrDecode(Item.Packet.Payload, FAac) then
      begin
        Inc(FStats.Invalid);
        FGap:=True;
        Continue;
      end;
      FAacIndex:=0;
      FAacPTS:=PTS;
      FAacArrival:=Item.Arrival;
      Exit(ReadAac(Data));
    end else
    begin
      Samples:=OpusPacketSamples(Item.Packet.Payload);
      if Samples = 0 then
      begin
        Inc(FStats.Invalid);
        FGap:=True;
        Continue;
      end;
      Data.Payload:=MediaPayload(Item.Packet.Payload);
      Data.ArrivalMS:=Item.Arrival;
      Data.DurationNS:=RtpRescale(Samples, 48000, 1000000000);
    end;
    Data.Track:=FConfig.Track;
    Data.PTSNS:=PTS;
    Data.Discontinuity:=FGap;
    FGap:=False;
    FLastPTS:=PTS;
    FHavePTS:=True;
    Exit(True);
  end;
end;

procedure TRtpReceiveSession.SenderReport(const SR: TRtcpMessage; NowMS, LocalNTP: UInt64);
var
  NewNS, OldNS, NewTS: Int64;
begin
  if (SR.Kind <> rkSenderReport) OR (SR.SSRC <> FConfig.SSRC) OR (SR.NTP = 0) then
    Exit;
  FLastSR:=(SR.NTP SHR 16) AND $FFFFFFFF;
  FLastSRAt:=NowMS;
  NewNS:=Int64(NowMS) * 1000000 + NtpDeltaNS(SR.NTP, LocalNTP);
  if NOT FHaveTime then
  begin
    FPendingReport:=True;
    FPendingTimestamp:=SR.Timestamp;
    FPendingNS:=NewNS;
    Exit;
  end;
  NewTS:=FLastTS + RtpDelta32(SR.Timestamp, UInt32(FLastTS AND $FFFFFFFF));
  OldNS:=FAnchorNS + RtpRescale(NewTS - FAnchorTS, FConfig.Track.ClockRate, 1000000000);
  if Abs(NewNS - OldNS) > Int64(FConfig.ClockJumpMS) * 1000000 then
  begin
    Inc(FStats.ClockResets);
    LosePicture;
    // Keep an unrelated sender wall clock from shifting the route by years.
    FStats.Synced:=False;
    FHaveTime:=False;
    Exit;
  end;
  FAnchorNS:=NewNS;
  FAnchorTS:=NewTS;
  FStats.Synced:=True;
end;

function TRtpReceiveSession.ReceiverReport(NowMS: UInt64): TRtcpMessage;
var
  Expected, Interval, Lost: Int64;
begin
  Result:=Default(TRtcpMessage);
  Result.Kind:=rkReceiverReport;
  Result.SSRC:=FConfig.LocalSSRC;
  if NOT FStarted then
    Exit;
  SetLength(Result.Reports, 1);
  Expected:=FStats.HighestSequence - FBase + 1;
  Interval:=Expected - Int64(FExpectedPrior);
  Lost:=Interval - Int64(FReceived - FReported);
  if (Interval > 0) AND (Lost > 0) then
    Result.Reports[0].FractionLost:=(Lost * 256) DIV Interval;
  FExpectedPrior:=Expected;
  FReported:=FReceived;
  Lost:=Expected - Int64(FReceived);
  if Lost > 8388607 then
    Lost:=8388607;
  Result.Reports[0].Lost:=Lost;
  Result.Reports[0].SSRC:=FConfig.SSRC;
  Result.Reports[0].HighestSequence:=FStats.HighestSequence AND $FFFFFFFF;
  Result.Reports[0].Jitter:=FStats.Jitter;
  Result.Reports[0].LSR:=FLastSR;
  if FLastSR <> 0 then
    Result.Reports[0].DLSR:=(((NowMS - FLastSRAt) * 65536) DIV 1000) AND $FFFFFFFF;
end;

end.
