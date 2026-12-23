unit TRTMP.RTP.Feedback;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  TRTMP.RTP.RTCP;

type
  TRtpStopReason = (srNone, srNoReports, srNoProgress, srCongestion, srVideoOverload);

  // Per-SSRC unicast policy. Regular reports expected at least every five
  // seconds. A terminal decision lasts for this sender's entire lifetime.
  TRtpFeedback = class
  private type
    TSample = record
      Duration, Packets, Bytes: UInt64;
      Loss: Byte;
    end;
  private
    FWindow: array[0..63] of TSample;
    FIndex, FStale, FRTT: Integer;
    FSSRC, FRate, FMax, FMin, FHighest: UInt32;
    FStarted, FReported: Boolean;
    FLast, FSent, FLastChange, FPackets, FBytes: UInt64;
    FRepairs, FOffered: UInt64;
    FReason: TRtpStopReason;
    FVideoWindow, FVideoBytes, FHoldSince, FOverloadStart, FLastOverload: UInt64;
    FMeasuring, FHolding, FOverloaded: Boolean;
    procedure CheckThroughput;
  public
    constructor Create(SSRC, Minimum, Maximum: UInt32);
    procedure Sent(NowMS: UInt64; Size: Integer; Repair: Boolean = False);
    procedure Report(NowMS: UInt64; CompactNTP: UInt32; const Block: TRtcpBlock);
    function CanSend(NowMS: UInt64): Boolean;
    function AllowVideo(NowMS: UInt64; Size: Integer; Keyframe: Boolean): Boolean;
    property HoldingVideo: Boolean read FHolding;
    property Rate: UInt32 read FRate;
    property RTT: Integer read FRTT;
    property Reason: TRtpStopReason read FReason;
  end;

implementation

uses
  SysUtils, TRTMP.RTP.Session;

constructor TRtpFeedback.Create(SSRC, Minimum, Maximum: UInt32);
begin
  inherited Create;
  if (Minimum = 0) OR (Maximum < Minimum) OR (Maximum > 1000000000) then
    raise EArgumentException.Create('Invalid RTP rate limits');
  FMin:=Minimum;
  FMax:=Maximum;
  FRate:=Maximum;
  FSSRC:=SSRC;
  FRTT:=-1;
end;

procedure TRtpFeedback.Sent(NowMS: UInt64; Size: Integer; Repair: Boolean);
begin
  if (Size <= 0) OR (Size > 65535) then
    raise EArgumentException.Create('Invalid RTP packet length');
  if NOT FStarted OR (NowMS - FSent > 15000) then
  begin
    FStarted:=True;
    FLast:=NowMS;
    FReported:=False;
    FPackets:=0;
    FBytes:=0;
    FStale:=0;
    FRepairs:=0;
    FOffered:=0;
    FillChar(FWindow, SizeOf(FWindow), 0);
  end;
  FSent:=NowMS;
  Inc(FOffered);
  if Repair then
    Inc(FRepairs);
  Inc(FPackets);
  Inc(FBytes, Size);
end;

function TRtpFeedback.CanSend(NowMS: UInt64): Boolean;
begin
  if (FReason = srNone) AND FStarted AND (NowMS - FSent <= 15000) AND (NowMS - FLast >= 15000) then
    FReason:=srNoReports;
  Result:=FReason = srNone;
end;

// Fixed-rate passthrough cannot ask a shared encoder to adapt per viewer.
// Bound backlog, discard whole pictures and resume only at a new IDR.
function TRtpFeedback.AllowVideo(NowMS: UInt64; Size: Integer; Keyframe: Boolean): Boolean;
var
  Elapsed: UInt64;
begin
  Result:=False;
  if (Size <= 0) OR (FReason <> srNone) then
    Exit;
  if FOverloaded AND NOT FHolding AND (NowMS - FLastOverload > 5000) then
    FOverloaded:=False;
  if FOverloaded AND (NowMS - FOverloadStart >= 15000) then
  begin
    FReason:=srVideoOverload;
    Exit;
  end;
  if FHolding then
  begin
    if NOT Keyframe OR (NowMS - FHoldSince < 500) then
      Exit;
    FHolding:=False;
    FMeasuring:=False;
  end;
  if NOT FMeasuring then
  begin
    FVideoWindow:=NowMS;
    FVideoBytes:=0;
    FMeasuring:=True;
  end;
  Elapsed:=NowMS - FVideoWindow;
  // Limit any single picture to half a second at this viewer's ceiling.
  // Allow 10% variation when comparing the preceding second of media.
  if (UInt64(Size) * 16 > FRate) OR ((Elapsed >= 1000) AND
    (FVideoBytes * 80000 > UInt64(FRate) * Elapsed * 11)) then
  begin
    if NOT FOverloaded then
      FOverloadStart:=NowMS;
    FLastOverload:=NowMS;
    FOverloaded:=True;
    FHolding:=True;
    FHoldSince:=NowMS;
    Exit;
  end;
  if Elapsed >= 1000 then
  begin
    FVideoWindow:=NowMS;
    FVideoBytes:=0;
  end;
  Inc(FVideoBytes, Size);
  Result:=True;
end;

procedure TRtpFeedback.CheckThroughput;
var
  I, J: Integer;
  Duration, Loss, Bytes, Packets: UInt64;
  TCP, Actual: Double;
begin
  if FRTT <= 0 then
    Exit;
  Duration:=0;
  Loss:=0;
  Packets:=0;
  Bytes:=0;
  // Time-weighted loss over at least three reports and 15 seconds.
  for I:=1 to Length(FWindow) do
  begin
    J:=(FIndex + Length(FWindow) - I) MOD Length(FWindow);
    if FWindow[J].Duration = 0 then
      Exit;
    Inc(Duration, FWindow[J].Duration);
    Inc(Loss, FWindow[J].Duration * FWindow[J].Loss);
    Inc(Bytes, FWindow[J].Bytes);
    Inc(Packets, FWindow[J].Packets);
    if (I >= 3) AND (Duration >= 15000) then
    begin
      if (Loss = 0) OR (Packets * 5000 < Duration) then
        Exit;
      TCP:=(Bytes / Packets) * 1000 / (FRTT * Sqrt(2 * Loss / (3 * 256 * Duration)));
      Actual:=Bytes * 1000 / Duration;
      if Actual > 10 * TCP then
        FReason:=srCongestion;
      Exit;
    end;
  end;
end;

procedure TRtpFeedback.Report(NowMS: UInt64; CompactNTP: UInt32; const Block: TRtcpBlock);
var
  Sample: Integer;
begin
  if (Block.SSRC <> FSSRC) OR NOT FStarted OR (FReason <> srNone) OR (NowMS <= FLast) then
    Exit;
  Sample:=RtcpRoundTripMS(CompactNTP, Block);
  if (Sample >= 0) AND (Sample <= 5000) then
    FRTT:=Sample;
  if FReported AND (RtpDelta32(Block.HighestSequence, FHighest) <= 0) then
  begin
    if FPackets > 0 then
      Inc(FStale);
    if FStale >= 5 then
      FReason:=srNoProgress;
  end else
  begin
    FStale:=0;
    FHighest:=Block.HighestSequence;
  end;
  FReported:=True;
  FWindow[FIndex].Duration:=NowMS - FLast;
  FWindow[FIndex].Loss:=Block.FractionLost;
  FWindow[FIndex].Packets:=FPackets;
  FWindow[FIndex].Bytes:=FBytes;
  FIndex:=(FIndex + 1) MOD Length(FWindow);
  CheckThroughput;
  if (FPackets <> 0) AND (NowMS - FLastChange >= 500) then
  begin
    // A repaired loss may disappear from the next receiver report.
    if (Block.FractionLost >= 13) OR ((FRepairs >= 2) AND (FRepairs * 20 >= FOffered)) then
    begin
      FRate:=FRate DIV 2;
      if FRate < FMin then
        FRate:=FMin;
    end else if (Block.FractionLost <= 2) AND (FRepairs = 0) then
    begin
      Inc(FRate, FMax DIV 50);
      if FRate > FMax then
        FRate:=FMax;
    end;
    FRepairs:=0;
    FOffered:=0;
    FLastChange:=NowMS;
  end;
  FLast:=NowMS;
  FBytes:=0;
  FPackets:=0;
end;

end.
