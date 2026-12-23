unit TRTMP.RTMP.Media.Bridge;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media, TRTMP.Core.Audio, TRTMP.Core.Routing, TRTMP.RTMP.Types,
  TRTMP.RTMP.Media.Packet, TRTMP.RTMP.Media.Buffer;

type
  TBridgeResult = (brIgnored, brMissingTrack, brUnsupported, brMalformed,
    brNeedConfig, brConfigured, brPublished, brRejected);

  // One ordered reader per publisher generation.
  TRtmpMediaReader = class
  private
    FPublisher: IMediaPublisher;
    FToOpus: IMediaAudioConverter;
    FConvertedRevision: UInt32;
    FGap: Boolean;
    FTracks: array[TMediaKind] of TMediaTrack;
    FSelected: array[TMediaKind] of Integer;
    FTimeMS: Int64;
    FHaveTime: Boolean;
    function Extend(Time: UInt32): Int64;
  public
    constructor Create(const Publisher: IMediaPublisher; AudioID: Integer = -1; VideoID: Integer = -1;
      const ToOpus: IMediaAudioConverter = nil);
    procedure Discontinuity;
    procedure InvalidateConfig(Kind: TMediaKind);
    function Consume(Packet: TRtmpPacket): TBridgeResult;
  end;

  // One route per output buffer. The caller owns the buffer.
  TMediaToRtmpSink = class
  private
    FBuffer: TRtmpCircularBuffer;
    FToAAC: IMediaAudioFactory;
    FConverter: IMediaAudioConverter;
    FGeneration, FSequence: UInt64;
    FEnhancedOpus, FNoReorder, FHaveOrigin: Boolean;
    FOriginNS: Int64;
    FRevision: array[TMediaKind] of UInt32;
    function WriteEvent(const Event: TMediaEvent): TBridgeResult;
  public
    constructor Create(Buffer: TRtmpCircularBuffer; EnhancedOpus: Boolean = False;
      NoVideoReordering: Boolean = False; const ToAAC: IMediaAudioFactory = nil);
    function Consume(const Event: TMediaEvent): TBridgeResult;
  end;

implementation

uses
  TRTMP.Core.Bytes, TRTMP.RTMP.Protocol.FLV;

function ReadAVCC(const B: TBytes): Boolean;
var
  Offset, Group, Count, I, N: Integer;
begin
  Result:=False;
  if (Length(B) < 7) OR (B[0] <> 1) OR ((B[4] AND 3) = 2) then
    Exit;
  Offset:=5;
  for Group:=7 to 8 do
  begin
    if Offset >= Length(B) then
      Exit;
    Count:=B[Offset];
    if Group = 7 then
      Count:=Count AND 31;
    if Count = 0 then
      Exit;
    Inc(Offset);
    for I:=1 to Count do
    begin
      if Length(B) - Offset < 2 then
        Exit;
      N:=Integer(B[Offset]) * 256 + B[Offset + 1];
      Inc(Offset, 2);
      if (N = 0) OR (N > Length(B) - Offset) OR ((B[Offset] AND 31) <> Group) then
        Exit;
      Inc(Offset, N);
    end;
  end;
  Result:=True;
end;

function ConfigureTrack(var Track: TMediaTrack; const B: TBytes): Boolean;
const
  Rates: array[0..12] of Integer = (96000, 88200, 64000, 48000, 44100,
    32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350);
  OpusMagic: AnsiString = 'OpusHead';
var
  I: Integer;
begin
  Result:=False;
  case Track.Codec of
    mcH264:
      begin
        if NOT ReadAVCC(B) then
          Exit;
        Track.ClockRate:=90000;
      end;
    mcAAC:
      begin
        if (Length(B) < 2) OR (B[0] SHR 3 <> 2) then
          Exit;
        I:=(B[0] AND 7) * 2 + (B[1] SHR 7);
        if I > High(Rates) then
          Exit;
        Track.ClockRate:=Rates[I];
        Track.Channels:=(B[1] SHR 3) AND 15;
        if NOT (Track.Channels IN [1, 2]) then
          Exit;
      end;
    mcOpus:
      begin
        if (Length(B) < 19) OR NOT CompareMem(@B[0], PAnsiChar(OpusMagic), 8) OR
          (B[8] <> 1) OR NOT (B[9] IN [1, 2]) OR (B[18] <> 0) then
          Exit;
        Track.ClockRate:=48000;
        Track.Channels:=B[9];
      end;
  end;
  Track.Config:=MediaPayload(B);
  Result:=True;
end;

function ReadPicture(const B: TBytes; Width: Integer; var Data: TMediaAccessUnit): Boolean;
var
  P, I, Count: Integer;
  N: UInt32;
  Parts: array[0..1023] of TMediaRange;
begin
  Result:=False;
  P:=0;
  Count:=0;
  while P < Length(B) do
  begin
    if (Length(B) - P < Width) OR (Count > High(Parts)) then
      Exit;
    N:=0;
    for I:=1 to Width do
    begin
      N:=(N SHL 8) OR B[P];
      Inc(P);
    end;
    if (N = 0) OR (N > UInt32(Length(B) - P)) OR ((B[P] AND $80) <> 0) then
      Exit;
    Parts[Count].Offset:=P;
    Parts[Count].Size:=N;
    Inc(Count);
    if (B[P] AND 31) = 5 then
      Data.Keyframe:=True;
    Inc(P, N);
  end;
  if Count = 0 then
    Exit;
  Data.Payload:=MediaPayload(B, Slice(Parts, Count));
  Result:=True;
end;

constructor TRtmpMediaReader.Create(const Publisher: IMediaPublisher; AudioID, VideoID: Integer;
  const ToOpus: IMediaAudioConverter);
begin
  inherited Create;
  if (Publisher = nil) OR (AudioID < -1) OR (AudioID > 255) OR (VideoID < -1) OR (VideoID > 255) then
    raise EArgumentException.Create('Invalid publisher or track selection');
  FPublisher:=Publisher;
  FToOpus:=ToOpus;
  FSelected[mkAudio]:=AudioID;
  FSelected[mkVideo]:=VideoID;
end;

procedure TRtmpMediaReader.InvalidateConfig(Kind: TMediaKind);
begin
  FTracks[Kind].Config:=nil;
  Discontinuity;
end;

procedure TRtmpMediaReader.Discontinuity;
begin
  FGap:=True;
  FPublisher.Discontinuity;
end;

function TRtmpMediaReader.Extend(Time: UInt32): Int64;
var
  Delta: Int64;
begin
  if FHaveTime then
  begin
    Delta:=Int64(Time) - (FTimeMS AND $FFFFFFFF);
    if Delta > High(Int32) then
      Dec(Delta, Int64(1) SHL 32)
    else if Delta < Low(Int32) then
      Inc(Delta, Int64(1) SHL 32);
    Inc(FTimeMS, Delta);
  end else
  begin
    FTimeMS:=Time;
    FHaveTime:=True;
  end;
  Result:=FTimeMS;
end;

function TRtmpMediaReader.Consume(Packet: TRtmpPacket): TBridgeResult;
var
  Converted: TAudioUnits;
  Info: TRtmpFlvTagInfo;
  Kind: TMediaKind;
  T: TMediaTrack;
  Data: TMediaAccessUnit;
  B, Body, Config: TBytes;
  FourCC: string;
  ID, I, Selected, Offset, Size, CTS, PT: Integer;
begin
  if (Packet = nil) OR NOT (Packet.MessageType IN [mtAudio, mtVideo]) then
    Exit(brIgnored);
  if Packet.Payload = nil then
    Exit(brMalformed);
  B:=Packet.Payload.Bytes;
  if NOT RtmpInspectFlvTag(Packet.MessageType, B, Info) then
    Exit(brMalformed);
  if Info.IsVideo then
  begin
    Kind:=mkVideo;
    PT:=Info.VideoPacketType;
  end else
  begin
    Kind:=mkAudio;
    PT:=Info.AudioPacketType;
  end;
  ID:=0;
  Offset:=Info.PayloadOffset;
  Size:=Info.PayloadSize;
  CTS:=Info.CompositionTimeOffset;
  FourCC:=Info.CodecFourCC;
  if Info.IsMultitrack then
  begin
    Selected:=-1;
    for I:=0 to Info.TrackCount - 1 do
      if (Info.Tracks[I].TrackID = FSelected[Kind]) OR
        ((FSelected[Kind] < 0) AND ((Selected < 0) OR (Info.Tracks[I].TrackID = 0))) then
        Selected:=I;
    if Selected < 0 then
      Exit(brMissingTrack);
    ID:=Info.Tracks[Selected].TrackID;
    Offset:=Info.Tracks[Selected].PayloadOffset;
    Size:=Info.Tracks[Selected].PayloadSize;
    CTS:=Info.Tracks[Selected].CompositionTimeOffset;
    FourCC:=Info.Tracks[Selected].CodecFourCC;
  end else
  if FSelected[Kind] > 0 then
    Exit(brMissingTrack);
  if NOT Info.IsEnhanced then
  begin
    if Info.IsVideo AND (Info.VideoCodecID = 7) then
    begin
      Offset:=5;
      FourCC:='avc1';
    end else
    if Info.IsAudio AND (Info.AudioCodecID = 10) then
    begin
      Offset:=2;
      FourCC:='mp4a';
    end else
      Exit(brUnsupported);
    Size:=Length(B) - Offset;
  end;
  if NOT ((PT IN [0, 1]) OR (Info.IsEnhanced AND Info.IsVideo AND (PT = 3))) then
    Exit(brIgnored);
  if (Size <= 0) OR (Offset < 0) OR (Offset > Length(B) - Size) then
    Exit(brMalformed);
  T:=Default(TMediaTrack);
  T.ID:=ID;
  T.Kind:=Kind;
  if Info.IsVideo AND (FourCC = 'avc1') then
    T.Codec:=mcH264
  else if Info.IsAudio AND (FourCC = 'mp4a') then
    T.Codec:=mcAAC
  else if Info.IsAudio AND (FourCC = 'Opus') then
    T.Codec:=mcOpus
  else
    Exit(brUnsupported);
  Body:=Copy(B, Offset, Size);
  if Info.IsCodecConfig then
  begin
    if NOT ConfigureTrack(T, Body) then
    begin
      InvalidateConfig(Kind);
      Exit(brMalformed);
    end;
    T.Revision:=FTracks[Kind].Revision + 1;
    if ((FToOpus = nil) OR (T.Codec <> mcAAC)) AND NOT FPublisher.Configure(T) then
    begin
      InvalidateConfig(Kind);
      Exit(brRejected);
    end;
    FTracks[Kind]:=T;
    Exit(brConfigured);
  end;
  if (FTracks[Kind].Config = nil) OR (T.ID <> FTracks[Kind].ID) OR
    (T.Codec <> FTracks[Kind].Codec) then
    Exit(brNeedConfig);
  Data:=Default(TMediaAccessUnit);
  Data.Track:=FTracks[Kind];
  if Info.IsVideo then
  begin
    Config:=Data.Track.Config.Bytes;
    if NOT ReadPicture(Body, (Config[4] AND 3) + 1, Data) then
    begin
      FPublisher.Discontinuity;
      Exit(brMalformed);
    end;
  end else
    Data.Payload:=MediaPayload(Body);
  Data.HasDTS:=True;
  Data.DTSNS:=Extend(Packet.Timestamp) * 1000000 + Info.TimestampNanoOffset;
  Data.PTSNS:=Data.DTSNS + Int64(CTS) * 1000000;
  Data.ArrivalMS:=Packet.ArrivalTick;
  if (FToOpus <> nil) AND (T.Codec = mcAAC) then
  begin
    Data.Discontinuity:=FGap;
    Converted:=FToOpus.Convert(Data);
    FGap:=False;
    Result:=brIgnored;
    for I:=0 to High(Converted) do
    begin
      Converted[I].Track.Revision:=Data.Track.Revision;
      if FConvertedRevision <> Data.Track.Revision then
      begin
        if NOT FPublisher.Configure(Converted[I].Track) then
          Exit(brRejected);
        FConvertedRevision:=Data.Track.Revision;
      end;
      if NOT FPublisher.Publish(Converted[I]) then
        Exit(brRejected);
      Result:=brPublished;
    end;
    Exit;
  end;
  if FPublisher.Publish(Data) then
    Result:=brPublished
  else
    Result:=brRejected;
end;

constructor TMediaToRtmpSink.Create(Buffer: TRtmpCircularBuffer; EnhancedOpus, NoVideoReordering: Boolean;
  const ToAAC: IMediaAudioFactory);
begin
  inherited Create;
  if Buffer = nil then
    raise EArgumentException.Create('Expected dedicated RTMP buffer');
  FBuffer:=Buffer;
  FToAAC:=ToAAC;
  FBuffer.AssignSequenceNumbers:=True;
  FEnhancedOpus:=EnhancedOpus;
  FNoReorder:=NoVideoReordering;
end;

function TMediaToRtmpSink.Consume(const Event: TMediaEvent): TBridgeResult;
var
  Units: TAudioUnits;
  E: TMediaEvent;
  I: Integer;
begin
  if (FToAAC = nil) OR NOT (Event.Kind IN [meConfig, meUnit]) OR
    (Event.Data.Track.Codec <> mcOpus) then
  begin
    Result:=WriteEvent(Event);
    if (Result <> brRejected) AND (Event.Kind IN [meStart, meGap, meEnd, meTimeout]) then
      FConverter:=nil;
    Exit;
  end;
  if (FGeneration = 0) OR (Event.Generation <> FGeneration) then
    Exit(brRejected);
  if Event.Kind = meConfig then
  begin
    FConverter:=RequireAudioConverter(FToAAC, mcAAC);
    FRevision[mkAudio]:=0;
    Exit(brConfigured);
  end;
  if FConverter = nil then
    Exit(brNeedConfig);
  Units:=FConverter.Convert(Event.Data);
  Result:=brIgnored;
  E:=Event;
  for I:=0 to High(Units) do
  begin
    E.Data:=Units[I];
    if FRevision[mkAudio] <> E.Data.Track.Revision then
    begin
      E.Kind:=meConfig;
      Result:=WriteEvent(E);
      if Result <> brConfigured then
        Exit;
    end;
    E.Kind:=meUnit;
    Result:=WriteEvent(E);
    if Result <> brPublished then
      Exit;
  end;
end;

function TMediaToRtmpSink.WriteEvent(const Event: TMediaEvent): TBridgeResult;
var
  D: TMediaAccessUnit;
  T: TMediaTrack;
  W: TRtmpByteWriter;
  B: TBytes;
  IsConfig: Boolean;
  DTS, CTS: Int64;
  Timestamp, CSID: UInt32;
  MessageType: TRtmpMessageType;
  I: Integer;
  Part: TMediaRange;
  Flags: TRtmpPacketFlags;
  Info: TRtmpFlvTagInfo;
begin
  if Event.Kind = meStart then
  begin
    if Event.Generation <= FGeneration then
      Exit(brRejected);
    FGeneration:=Event.Generation;
    FHaveOrigin:=False;
  end else
  if (FGeneration = 0) OR (Event.Generation <> FGeneration) then
    Exit(brRejected);
  if Event.Kind IN [meStart, meGap, meEnd, meTimeout] then
  begin
    FBuffer.Clear;
    FRevision[mkAudio]:=0;
    FRevision[mkVideo]:=0;
    Exit(brIgnored);
  end;
  D:=Event.Data;
  T:=D.Track;
  if NOT T.Valid then
    Exit(brMalformed);
  if (T.Codec = mcOpus) AND NOT FEnhancedOpus then
    Exit(brUnsupported);
  IsConfig:=Event.Kind = meConfig;
  CTS:=0;
  Timestamp:=0;
  if IsConfig then
  begin
    B:=T.Config.Bytes;
    if T.Codec = mcH264 then
    begin
      if NOT ReadAVCC(B) then
        Exit(brMalformed);
      B[4]:=B[4] OR 3;
    end;
  end else
  begin
    if FRevision[T.Kind] <> T.Revision then
      Exit(brNeedConfig);
    if D.Payload = nil then
      Exit(brMalformed);
    if D.HasDTS then
      DTS:=D.DTSNS
    else if (T.Kind = mkAudio) OR FNoReorder then
      DTS:=D.PTSNS
    else
      Exit(brUnsupported);
    CTS:=(D.PTSNS - DTS) DIV 1000000;
    if (CTS < -8388608) OR (CTS > 8388607) then
      Exit(brUnsupported);
    if NOT FHaveOrigin then
    begin
      FOriginNS:=DTS;
      FHaveOrigin:=True;
    end;
    if DTS < FOriginNS then
      Exit(brRejected);
    Timestamp:=UInt32(((DTS - FOriginNS) DIV 1000000) AND $FFFFFFFF);
    B:=D.Payload.Bytes;
  end;
  W:=TRtmpByteWriter.Create;
  try
    if T.Kind = mkVideo then
    begin
      MessageType:=mtVideo;
      CSID:=6;
      if IsConfig OR D.Keyframe then
        W.WriteUInt8($17)
      else
        W.WriteUInt8($27);
      W.WriteUInt8(Ord(NOT IsConfig));
      W.WriteUInt24BE(UInt32(CTS AND $FFFFFF));
    end else
    begin
      MessageType:=mtAudio;
      CSID:=4;
      if T.Codec = mcAAC then
      begin
        W.WriteUInt8($AF);
        W.WriteUInt8(Ord(NOT IsConfig));
      end else
      begin
        W.WriteUInt8($90 + Ord(NOT IsConfig));
        W.WriteUInt32BE($4F707573);
      end;
    end;
    if (T.Kind = mkVideo) AND NOT IsConfig then
      for I:=0 to D.Payload.PartCount - 1 do
      begin
        Part:=D.Payload.Part(I);
        W.WriteUInt32BE(Part.Size);
        W.WriteBytesRange(B, Part.Offset, Part.Size);
      end
    else
      W.WriteBytes(B);
    B:=W.ToBytes;
  finally
    W.Free;
  end;
  if NOT RtmpInspectFlvTag(MessageType, B, Info) then
    Exit(brMalformed);
  Flags:=RtmpPacketFlagsFromFlvTag(MessageType, Info, Timestamp >= $FFFFFF);
  Inc(FSequence);
  FBuffer.Push(TRtmpPacket.Create(MessageType, Timestamp, 0, 1, CSID,
    TRtmpSharedPayload.Create(B), Flags, FSequence));
  if IsConfig then
  begin
    FRevision[T.Kind]:=T.Revision;
    Result:=brConfigured;
  end else
    Result:=brPublished;
end;

end.
