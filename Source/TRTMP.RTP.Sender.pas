unit TRTMP.RTP.Sender;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media, TRTMP.RTP.Packet, TRTMP.RTP.RTCP;

type
  TRtpSendConfig = record
    Track: TMediaTrack;
    Header: TRtpPacket;
    PathMTU, TransportBytes, ProtectionBytes: Integer;
    CacheSize, CacheBytes: Integer;
    CacheMS, PliIntervalMS: Cardinal;
    MaxBitrate: UInt32;
    Nack, Pli, InjectParameters: Boolean;
    class function CreateDefault: TRtpSendConfig; static;
  end;

  // One pending access unit. The caller retains subsequent units until drained.
  TRtpSender = class
  private type
    TCacheEntry = record
      Wire: TBytes;
      Sequence: Word;
      SentUS: UInt64;
    end;
  private
    FConfig: TRtpSendConfig;
    FHeader: TRtpPacket;
    FPayloads: TRtpPayloads;
    FIndex, FBudget, FMaxWire: Integer;
    FCache: array of TCacheEntry;
    FHead, FCount, FBytes: Integer;
    FStartUS, FDueUS, FNextUS, FLastPli: UInt64;
    FFirstPTS: Int64;
    FTimestampBase, FPacketCount, FOctetCount: UInt32;
    FStarted, FHavePli, FTalkspurt, FFirstPacket: Boolean;
    procedure Evict;
    procedure Expire(NowUS: UInt64);
    procedure Remember(const Wire: TBytes; NowUS: UInt64);
    function GetBusy: Boolean;
    function GetSSRC: UInt32;
    function GetSequence: Word;
  public
    constructor Create(const Config: TRtpSendConfig; RandomSource: TRtpRandom);
    function Queue(const Data: TMediaAccessUnit; NowUS: UInt64): Boolean;
    procedure ResetTimeline;
    procedure Anchor(OriginNS: Int64; NowUS: UInt64);
    procedure UpdateH264(const Track: TMediaTrack);
    function Read(NowUS: UInt64; out Wire: TBytes): Boolean;
    function Retransmit(const Nack: TRtcpMessage; NowUS: UInt64): TRtpPayloads;
    function RequestKeyframe(const Pli: TRtcpMessage; NowUS: UInt64): Boolean;
    function SenderReport(NowUS, NTP: UInt64): TRtcpMessage;
    property MaxBitrate: UInt32 read FConfig.MaxBitrate write FConfig.MaxBitrate;
    property Busy: Boolean read GetBusy;
    property SSRC: UInt32 read GetSSRC;
    property NextSequence: Word read GetSequence;
    property TimestampBase: UInt32 read FTimestampBase;
    property DueUS: UInt64 read FDueUS;
  end;

implementation

uses
  TRTMP.RTP.Session, TRTMP.RTP.Payload.H264, TRTMP.RTP.Payload.Opus, TRTMP.RTP.Payload.AAC;

class function TRtpSendConfig.CreateDefault: TRtpSendConfig;
begin
  Result:=Default(TRtpSendConfig);
  Result.PathMTU:=1280;
  Result.TransportBytes:=48;
  Result.CacheSize:=256;
  Result.CacheBytes:=512 * 1024;
  Result.CacheMS:=500;
  Result.PliIntervalMS:=500;
  Result.InjectParameters:=True;
end;

constructor TRtpSender.Create(const Config: TRtpSendConfig; RandomSource: TRtpRandom);
begin
  inherited Create;
  if NOT Assigned(RandomSource) OR (NOT Config.Track.Valid AND NOT
    ((Config.Track.Codec = mcH264) AND (Config.Track.Kind = mkVideo) AND
    (Config.Track.ClockRate = 90000) AND (Config.Track.Config = nil) AND NOT Config.InjectParameters)) OR
    ((Config.Track.Codec = mcAAC) AND NOT AacHbrTrack(Config.Track)) OR (Config.Header.PayloadType > 127) OR
    (Config.PathMTU < 16) OR (Config.PathMTU > 65535) OR
    (Config.TransportBytes < 0) OR (Config.TransportBytes >= Config.PathMTU) OR
    (Config.ProtectionBytes < 0) OR (Config.ProtectionBytes >= Config.PathMTU) OR
    (Config.CacheSize < 1) OR (Config.CacheSize > 32768) OR (Config.CacheBytes < 1) OR
    (Config.CacheMS = 0) OR (Config.PliIntervalMS = 0) then
    raise EArgumentException.Create('Invalid RTP sender configuration');
  FConfig:=Config;
  FHeader:=Config.Header;
  FHeader.Extension:=Copy(Config.Header.Extension, 0, Length(Config.Header.Extension));
  FHeader.CSRC:=Copy(Config.Header.CSRC, 0, Length(Config.Header.CSRC));
  if FHeader.SSRC = 0 then
    FHeader.SSRC:=RandomSource();
  FHeader.Sequence:=RandomSource() AND $FFFF;
  FTimestampBase:=RandomSource();
  FMaxWire:=Config.PathMTU - Config.TransportBytes - Config.ProtectionBytes;
  FBudget:=FMaxWire - FHeader.HeaderSize - FHeader.Padding;
  if FBudget < 3 then
    raise EArgumentException.Create('RTP header consumes MTU');
  if Config.Nack then
    SetLength(FCache, Config.CacheSize);
end;

function TRtpSender.GetSSRC: UInt32;
begin
  Result:=FHeader.SSRC;
end;

function TRtpSender.GetSequence: Word;
begin
  Result:=FHeader.Sequence;
end;

function TRtpSender.GetBusy: Boolean;
begin
  Result:=FIndex < Length(FPayloads);
end;

procedure TRtpSender.UpdateH264(const Track: TMediaTrack);
begin
  if Busy OR (FConfig.Track.Codec <> mcH264) OR (Track.Codec <> mcH264) OR
    NOT Track.Valid OR (Track.ClockRate <> FConfig.Track.ClockRate) OR
    (Track.Revision <= FConfig.Track.Revision) then
    raise EArgumentException.Create('Invalid H.264 update');
  while FCount > 0 do
    Evict;
  FConfig.Track:=Track;
end;

procedure TRtpSender.ResetTimeline;
begin
  FPayloads:=nil;
  FIndex:=0;
  FStarted:=False;
  FNextUS:=0;
  FTimestampBase:=(Int64(FHeader.Timestamp) + FConfig.Track.ClockRate) AND $FFFFFFFF;
  while FCount > 0 do
    Evict;
end;

// Bind all tracks in one presentation to the same time origin. Preserve
// the RTP clock on a live resync, even when the source PTS starts over.
procedure TRtpSender.Anchor(OriginNS: Int64; NowUS: UInt64);
begin
  if Busy OR (FStarted AND (NowUS < FStartUS)) then
    raise EArgumentException.Create('Invalid RTP timeline anchor');
  if FStarted then
    FTimestampBase:=SenderReport(NowUS, 0).Timestamp;
  FStartUS:=NowUS;
  FFirstPTS:=OriginNS;
  FStarted:=True;
  FFirstPacket:=True;
  while FCount > 0 do
    Evict;
end;

function TRtpSender.Queue(const Data: TMediaAccessUnit; NowUS: UInt64): Boolean;
var
  Parts, Prefix: TRtpPayloads;
  Params: IMediaPayload;
  Delta, Rounded: Int64;
  I: Integer;
begin
  Result:=False;
  if Busy OR (Data.Payload = nil) OR (Data.Track.Revision <> FConfig.Track.Revision) OR
    (Data.Track.Codec <> FConfig.Track.Codec) OR (Data.Track.ID <> FConfig.Track.ID) then
    Exit;
  Prefix:=nil;
  if Data.Track.Codec = mcH264 then
  begin
    if Data.Keyframe AND FConfig.InjectParameters then
    begin
      Params:=H264ParameterSets(FConfig.Track.Config.Bytes);
      if Params = nil then
        Exit;
      Prefix:=H264Packetize(Params, FBudget);
    end;
    Parts:=H264Packetize(Data.Payload, FBudget);
  end else if Data.Track.Codec = mcAAC then
  begin
    SetLength(Parts, 1);
    Parts[0]:=AacHbrEncode(Data.Payload, FBudget);
    if Length(Parts[0]) = 0 then
      Exit;
  end else
  begin
    if Data.Payload.Size > FBudget then
      Exit;
    SetLength(Parts, 1);
    Parts[0]:=Data.Payload.Bytes;
    if OpusPacketSamples(Parts[0]) = 0 then
      Exit;
  end;
  SetLength(FPayloads, Length(Prefix) + Length(Parts));
  for I:=0 to High(Prefix) do
    FPayloads[I]:=Prefix[I];
  for I:=0 to High(Parts) do
    FPayloads[Length(Prefix) + I]:=Parts[I];
  FIndex:=0;
  FTalkspurt:=FFirstPacket OR NOT FStarted OR Data.Discontinuity;
  FFirstPacket:=False;
  if NOT FStarted OR Data.Discontinuity then
  begin
    if FStarted then
      FTimestampBase:=SenderReport(NowUS, 0).Timestamp;
    FStarted:=True;
    FFirstPTS:=Data.PTSNS;
    FStartUS:=NowUS;
  end;
  // Scale absolute deltas so timestamp rounding never accumulates per frame.
  Delta:=Data.PTSNS - FFirstPTS;
  Rounded:=Delta;
  if Data.Track.Codec = mcAAC then
    Inc(Rounded, 500000000 DIV FConfig.Track.ClockRate);
  FHeader.Timestamp:=(Int64(FTimestampBase) +
    RtpRescale(Rounded, 1000000000, FConfig.Track.ClockRate)) AND $FFFFFFFF;
  FDueUS:=FStartUS;
  if Delta > 0 then
    Inc(FDueUS, Delta DIV 1000);
  if FDueUS < FNextUS then
    FDueUS:=FNextUS;
  Result:=True;
end;

procedure TRtpSender.Evict;
begin
  Dec(FBytes, Length(FCache[FHead].Wire));
  FCache[FHead].Wire:=nil;
  FHead:=(FHead + 1) MOD Length(FCache);
  Dec(FCount);
end;

procedure TRtpSender.Expire(NowUS: UInt64);
begin
  while (FCount > 0) AND (NowUS - FCache[FHead].SentUS >= UInt64(FConfig.CacheMS) * 1000) do
    Evict;
end;

procedure TRtpSender.Remember(const Wire: TBytes; NowUS: UInt64);
var
  I: Integer;
begin
  if NOT FConfig.Nack OR (Length(Wire) > FConfig.CacheBytes) then
    Exit;
  Expire(NowUS);
  while (FCount = Length(FCache)) OR (Length(Wire) > FConfig.CacheBytes - FBytes) do
    Evict;
  I:=(FHead + FCount) MOD Length(FCache);
  FCache[I].Wire:=Copy(Wire, 0, Length(Wire));
  FCache[I].Sequence:=FHeader.Sequence;
  FCache[I].SentUS:=NowUS;
  Inc(FCount);
  Inc(FBytes, Length(Wire));
end;

function TRtpSender.Read(NowUS: UInt64; out Wire: TBytes): Boolean;
var
  Bits: UInt64;
begin
  Wire:=nil;
  Result:=Busy AND (NowUS >= FDueUS);
  if NOT Result then
    Exit;
  if FConfig.Track.Codec <> mcOpus then
    FHeader.Marker:=FIndex = High(FPayloads)
  else
    FHeader.Marker:=FTalkspurt;
  FHeader.Payload:=FPayloads[FIndex];
  Wire:=FHeader.Encode(FMaxWire);
  Remember(Wire, NowUS);
  FPacketCount:=(UInt64(FPacketCount) + 1) AND $FFFFFFFF;
  FOctetCount:=(UInt64(FOctetCount) + UInt64(Length(FHeader.Payload))) AND $FFFFFFFF;
  FHeader.Sequence:=(Integer(FHeader.Sequence) + 1) AND $FFFF;
  FHeader.Payload:=nil;
  Inc(FIndex);
  if NOT Busy then
    FPayloads:=nil;
  // A coarse host clock can wake late. Recover at most one 16 ms tick.
  FNextUS:=FDueUS;
  if NowUS - FNextUS > 16000 then
    FNextUS:=NowUS - 16000;
  if FConfig.MaxBitrate > 0 then
  begin
    Bits:=UInt64(Length(Wire) + FConfig.TransportBytes + FConfig.ProtectionBytes) * 8;
    Inc(FNextUS, (Bits * 1000000 + FConfig.MaxBitrate - 1) DIV FConfig.MaxBitrate);
  end;
  FDueUS:=FNextUS;
end;

function TRtpSender.Retransmit(const Nack: TRtcpMessage; NowUS: UInt64): TRtpPayloads;
var
  I, J, K, N, Delta: Integer;
begin
  Result:=nil;
  if NOT FConfig.Nack OR (Nack.Kind <> rkNack) OR (Nack.MediaSSRC <> SSRC) then
    Exit;
  Expire(NowUS);
  N:=0;
  SetLength(Result, 17);
  for I:=0 to FCount - 1 do
  begin
    J:=(FHead + I) MOD Length(FCache);
    Delta:=(Integer(FCache[J].Sequence) - Nack.PID) AND $FFFF;
    if (Delta = 0) OR ((Delta <= 16) AND ((Nack.Mask AND (1 SHL (Delta - 1))) <> 0)) then
    begin
      K:=Length(FCache[J].Wire);
      Result[N]:=Copy(FCache[J].Wire, 0, K);
      Inc(N);
    end;
  end;
  SetLength(Result, N);
end;

function TRtpSender.RequestKeyframe(const Pli: TRtcpMessage; NowUS: UInt64): Boolean;
begin
  Result:=FConfig.Pli AND (FConfig.Track.Kind = mkVideo) AND (Pli.Kind = rkPli) AND
    (Pli.MediaSSRC = SSRC) AND (NOT FHavePli OR (NowUS - FLastPli >= UInt64(FConfig.PliIntervalMS) * 1000));
  if Result then
  begin
    FHavePli:=True;
    FLastPli:=NowUS;
  end;
end;

function TRtpSender.SenderReport(NowUS, NTP: UInt64): TRtcpMessage;
begin
  Result:=Default(TRtcpMessage);
  Result.Kind:=rkSenderReport;
  Result.SSRC:=SSRC;
  Result.NTP:=NTP;
  Result.Packets:=FPacketCount;
  Result.Octets:=FOctetCount;
  Result.Timestamp:=(Int64(FTimestampBase) +
    RtpRescale(NowUS - FStartUS, 1000000, FConfig.Track.ClockRate)) AND $FFFFFFFF;
end;

end.
