unit TRTMP.RTMP.Media.Buffer;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  Classes,
  Contnrs,
  SyncObjs,
  SysUtils,
  TRTMP.RTMP.Media.Packet,
  TRTMP.RTMP.Types;

type
  TRtmpPinnedTrackPackets = array[0..255] of TRtmpPacket;

  TRtmpCircularBuffer = class
  private
    FItems: TObjectList;
    FLock: TCriticalSection;
    FLatestAudioConfigs: TRtmpPinnedTrackPackets;
    FLatestKeyframe: TRtmpPacket;
    FLatestMetadata: TRtmpPacket;
    FLatestVideoConfigs: TRtmpPinnedTrackPackets;
    FStats: TRtmpBufferStats;
    FMaxPackets: Integer;
    FMaxBytes: UInt64;
    FMaxDurationMS: UInt32;
    FCurrentBytes: UInt64;
    FMaxRetainedBytes: UInt64;
    FRetainedBudgetBytes: UInt64;
    FMediaPacketsPushed: UInt64;
    FPacketOrdinal: UInt64;
    FAssignSequenceNumbers: Boolean;
    FNextSequenceNo: UInt64;
    function GetCount: Integer;
    function GetBootstrapSequenceNoLocked(AFallbackSequenceNo: UInt64): UInt64;
    function GetRetainedBytesLocked: UInt64;
    function GetRetainedPacketCountLocked: Integer;
    function HasPacketWithSequenceNoLocked(ASequenceNo: UInt64): Boolean;
    function HasPinnedConfigLocked(const AConfigs: TRtmpPinnedTrackPackets): Boolean;
    procedure PinCodecConfig(const APacket: TRtmpPacket; AAudio: Boolean);
    procedure PushLocked(APacket: TRtmpPacket);
    procedure ReplacePinnedPacket(var ATarget: TRtmpPacket; ASource: TRtmpPacket);
    procedure SetMaxBytes(AValue: UInt64);
    procedure SetMaxDurationMS(AValue: UInt32);
    procedure SetMaxPackets(AValue: Integer);
    procedure SetMaxRetainedBytes(AValue: UInt64);
    function SnapshotStatsLocked: TRtmpBufferStats;
    procedure TrimToBudget;
  public
    constructor Create(AMaxPackets: Integer; AMaxBytes: UInt64;
      AMaxDurationMS: UInt32 = 0);
    destructor Destroy; override;

    procedure Clear;
    function CurrentBytes: UInt64;
    function GetBootstrapSequenceNo(AFallbackSequenceNo: UInt64): UInt64;
    function GetCoherentBootstrapSequenceNo(AMaxAgeMS: UInt64 = 0): UInt64;
    function GetCodecHeaders: TRtmpPacketArray;
    function GetCodecHeadersSnapshot: TRtmpPacketArray;
    function GetCodecHeadersSnapshotBounded(AMaxPackets: Integer;
      AMaxBytes: UInt64; out ATruncated: Boolean): TRtmpPacketArray;
    function GetLatestKeyframe: TRtmpPacket;
    // Sequence number of the latest keyframe, read under the lock (the
    // packet GetLatestKeyframe returns may be replaced at any time).
    function GetLatestKeyframeSequenceNo(out ASequenceNo: UInt64): Boolean;
    function GetLatestSequenceNo: UInt64;
    function GetDrainStart: UInt64;
    procedure GetDrainPoint(out APacketOrdinal, AMediaOrdinal: UInt64);
    function GetDrainSnapshot(AAfter, AThrough: UInt64; AMaxPackets: Integer;
      AMaxBytes, AMaxAgeMS: UInt64; ARequireCoherence: Boolean): TRtmpPacketArray;
    procedure GetMediaPacketRange(AMaxAgeMS: UInt64; out AFirstOrdinal, ALastOrdinal: UInt64; ACoherentOnly: Boolean = True);
    function HasAudioTrackConfig(ATrackID: Integer): Boolean;
    function HasVideoTrackConfig(ATrackID: Integer): Boolean;
    function GetSinceSequence(ASequenceNo: UInt64): TRtmpPacketArray;
    function GetSinceSequenceSnapshot(ASequenceNo: UInt64): TRtmpPacketArray;
    function GetSinceSequenceSnapshotBounded(ASequenceNo: UInt64;
      AMaxPackets: Integer; AMaxBytes, AMaxAgeMS: UInt64;
      out AFirstAvailable, ANextSequenceNo: UInt64): TRtmpPacketArray;
    function GetStats: TRtmpBufferStats;
    function GetSnapshot: TRtmpPacketArray;
    function PeekLatest: TRtmpPacket;
    procedure Push(APacket: TRtmpPacket);
    function PushAndGetStats(APacket: TRtmpPacket; out ABefore,
      AAfter: TRtmpBufferStats): Boolean;

    property Count: Integer read GetCount;
    property MaxPackets: Integer read FMaxPackets write SetMaxPackets;
    property MaxBytes: UInt64 read FMaxBytes write SetMaxBytes;
    property MaxDurationMS: UInt32 read FMaxDurationMS write SetMaxDurationMS;
    property MaxRetainedBytes: UInt64 read FMaxRetainedBytes write SetMaxRetainedBytes;
    // True: Push replaces each packet's SequenceNo with the buffer's own
    // counter, strictly increasing for the buffer's lifetime (Clear does not
    // reset it). A server playback buffer fed by several publisher sessions
    // in turn needs this, because each session numbers its packets from 0
    // and readers resume by sequence number.
    property AssignSequenceNumbers: Boolean read FAssignSequenceNumbers write FAssignSequenceNumbers;
  end;

implementation

uses
  TRTMP.Core.Compat,
  TRTMP.RTMP.Protocol.FLV;

function ClonePacketArray(const APackets: TRtmpPacketArray): TRtmpPacketArray;
var
  I: Integer;
begin
  Result:=nil;
  SetLength(Result, Length(APackets));
  for I:=0 to High(APackets) do
    if APackets[I] <> nil then
      Result[I]:=APackets[I].CloneShallow
    else
      Result[I]:=nil;
end;

function AppendBoundedClone(var APackets: TRtmpPacketArray;
  APacket: TRtmpPacket; AMaxPackets: Integer; AMaxBytes: UInt64;
  var ACurrentBytes: UInt64): Boolean;
begin
  Result:=False;
  if (APacket = nil) OR (Length(APackets) >= AMaxPackets) OR
    (UInt64(APacket.PayloadSize) > AMaxBytes - ACurrentBytes) then
    Exit;
  SetLength(APackets, Length(APackets) + 1);
  APackets[High(APackets)]:=APacket.CloneShallow;
  Inc(ACurrentBytes, UInt64(APacket.PayloadSize));
  Result:=True;
end;

constructor TRtmpCircularBuffer.Create(AMaxPackets: Integer; AMaxBytes: UInt64;
  AMaxDurationMS: UInt32);
begin
  inherited Create;
  FItems:=TObjectList.Create(True);
  FLock:=TCriticalSection.Create;
  FMaxPackets:=AMaxPackets;
  FMaxBytes:=AMaxBytes;
  FMaxDurationMS:=AMaxDurationMS;
  FCurrentBytes:=0;
  FMaxRetainedBytes:=0;
  FRetainedBudgetBytes:=0;
  FStats:=Default(TRtmpBufferStats);
  FStats.MaxPackets:=AMaxPackets;
  FStats.MaxBytes:=AMaxBytes;
  FStats.MaxDurationMS:=AMaxDurationMS;
  FLatestMetadata:=nil;
  FLatestKeyframe:=nil;
end;

destructor TRtmpCircularBuffer.Destroy;
begin
  Clear;
  FLock.Free;
  FItems.Free;
  inherited Destroy;
end;

procedure TRtmpCircularBuffer.Clear;
var
  I: Integer;
begin
  FLock.Acquire;
  try
    FItems.Clear;
    FCurrentBytes:=0;
    FRetainedBudgetBytes:=0;
    FStats:=Default(TRtmpBufferStats);
    FMediaPacketsPushed:=0;
    FStats.MaxPackets:=FMaxPackets;
    FStats.MaxBytes:=FMaxBytes;
    FStats.MaxDurationMS:=FMaxDurationMS;
    FreeAndNil(FLatestMetadata);
    for I:=0 to 255 do
    begin
      FreeAndNil(FLatestAudioConfigs[I]);
      FreeAndNil(FLatestVideoConfigs[I]);
    end;
    FreeAndNil(FLatestKeyframe);
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.CurrentBytes: UInt64;
begin
  FLock.Acquire;
  try
    Result:=FCurrentBytes;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetBootstrapSequenceNo(
  AFallbackSequenceNo: UInt64): UInt64;
begin
  FLock.Acquire;
  try
    Result:=GetBootstrapSequenceNoLocked(AFallbackSequenceNo);
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetCoherentBootstrapSequenceNo(
  AMaxAgeMS: UInt64): UInt64;
var
  I: Integer;
  NowTick: UInt64;
  Packet: TRtmpPacket;
begin
  Result:=0;
  NowTick:=RtmpGetTickCount64;
  FLock.Acquire;
  try
    if (FLatestKeyframe <> nil) AND
      ((AMaxAgeMS = 0) OR
       (NowTick - FLatestKeyframe.ArrivalTick <= AMaxAgeMS)) AND
      (HasPacketWithSequenceNoLocked(FLatestKeyframe.SequenceNo) OR
       HasPacketWithSequenceNoLocked(FLatestKeyframe.SequenceNo + 1)) then
      Exit(FLatestKeyframe.SequenceNo);
    for I:=FItems.Count - 1 downto 0 do
    begin
      Packet:=TRtmpPacket(FItems[I]);
      if Packet.HasFlag(pfIsKeyframe) AND
        (NOT Packet.HasFlag(pfIsCodecConfig)) AND
        ((AMaxAgeMS = 0) OR
         (NowTick - Packet.ArrivalTick <= AMaxAgeMS)) then
        Exit(Packet.SequenceNo);
    end;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetBootstrapSequenceNoLocked(
  AFallbackSequenceNo: UInt64): UInt64;
begin
  if FLatestKeyframe <> nil then
    Result:=FLatestKeyframe.SequenceNo
  else
    Result:=AFallbackSequenceNo;
end;

procedure SortPacketsBySequence(var APackets: TRtmpPacketArray); forward;

function TRtmpCircularBuffer.GetCodecHeaders: TRtmpPacketArray;
var
  I: Integer;
  J: Integer;
  Packet: TRtmpPacket;
  Seen: Boolean;
begin
  Result:=nil;
  FLock.Acquire;
  try
    if FLatestMetadata <> nil then
    begin
      SetLength(Result, 1);
      Result[0]:=FLatestMetadata;
    end;
    for I:=0 to 511 do
    begin
      if I <= 255 then
        Packet:=FLatestAudioConfigs[I]
      else
        Packet:=FLatestVideoConfigs[I - 256];
      if Packet = nil then
        Continue;
      Seen:=False;
      for J:=0 to High(Result) do
        if (Result[J].SequenceNo = Packet.SequenceNo) AND
          (Result[J].MessageType = Packet.MessageType) then
        begin
          Seen:=True;
          Break;
        end;
      if NOT Seen then
      begin
        SetLength(Result, Length(Result) + 1);
        Result[High(Result)]:=Packet;
      end;
    end;
    SortPacketsBySequence(Result);
  finally
    FLock.Release;
  end;
end;

procedure SortPacketsBySequence(var APackets: TRtmpPacketArray);
var
  I: Integer;
  J: Integer;
  Temp: TRtmpPacket;
begin
  for I:=1 to High(APackets) do
  begin
    J:=I;
    while (J > 0) AND
      (APackets[J - 1].SequenceNo > APackets[J].SequenceNo) do
    begin
      Temp:=APackets[J - 1];
      APackets[J - 1]:=APackets[J];
      APackets[J]:=Temp;
      Dec(J);
    end;
  end;
end;

function TRtmpCircularBuffer.GetCodecHeadersSnapshot: TRtmpPacketArray;
var
  I: Integer;
  J: Integer;
  Packet: TRtmpPacket;
  Seen: Boolean;
begin
  Result:=nil;
  FLock.Acquire;
  try
    if FLatestMetadata <> nil then
    begin
      SetLength(Result, 1);
      Result[0]:=FLatestMetadata.CloneShallow;
    end;
    for I:=0 to 511 do
    begin
      if I <= 255 then
        Packet:=FLatestAudioConfigs[I]
      else
        Packet:=FLatestVideoConfigs[I - 256];
      if Packet = nil then
        Continue;
      Seen:=False;
      for J:=0 to High(Result) do
        if (Result[J].SequenceNo = Packet.SequenceNo) AND
          (Result[J].MessageType = Packet.MessageType) then
        begin
          Seen:=True;
          Break;
        end;
      if NOT Seen then
      begin
        SetLength(Result, Length(Result) + 1);
        Result[High(Result)]:=Packet.CloneShallow;
      end;
    end;
    SortPacketsBySequence(Result);
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetCodecHeadersSnapshotBounded(
  AMaxPackets: Integer; AMaxBytes: UInt64;
  out ATruncated: Boolean): TRtmpPacketArray;
var
  Bytes: UInt64;
  Candidates: array[0..512] of TRtmpPacket;
  Count: Integer;
  I: Integer;
  J: Integer;
  Packet: TRtmpPacket;
  Seen: Boolean;
  Temp: TRtmpPacket;
begin
  if (AMaxPackets < 1) OR (AMaxBytes < 1) then
    raise EArgumentOutOfRangeException.Create('Invalid header snapshot limits');
  Result:=nil;
  ATruncated:=False;
  Bytes:=0;
  Count:=0;
  FLock.Acquire;
  try
    if FLatestMetadata <> nil then
    begin
      Candidates[Count]:=FLatestMetadata;
      Inc(Count);
    end;
    for I:=0 to 511 do
    begin
      if I < 256 then
        Packet:=FLatestAudioConfigs[I]
      else
        Packet:=FLatestVideoConfigs[I - 256];
      if Packet = nil then
        Continue;
      Seen:=False;
      for J:=0 to Count - 1 do
        if (Candidates[J].SequenceNo = Packet.SequenceNo) AND
          (Candidates[J].MessageType = Packet.MessageType) then
        begin
          Seen:=True;
          Break;
        end;
      if NOT Seen then
      begin
        Candidates[Count]:=Packet;
        Inc(Count);
      end;
    end;
    for I:=1 to Count - 1 do
    begin
      J:=I;
      while (J > 0) AND
        (Candidates[J - 1].SequenceNo > Candidates[J].SequenceNo) do
      begin
        Temp:=Candidates[J - 1];
        Candidates[J - 1]:=Candidates[J];
        Candidates[J]:=Temp;
        Dec(J);
      end;
    end;
    for I:=0 to Count - 1 do
      if NOT AppendBoundedClone(Result, Candidates[I], AMaxPackets,
        AMaxBytes, Bytes) then
      begin
        ATruncated:=True;
        Break;
      end;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetCount: Integer;
begin
  FLock.Acquire;
  try
    Result:=FItems.Count;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetRetainedBytesLocked: UInt64;
var
  I: Integer;
  J: Integer;
  Unique: Boolean;
begin
  Result:=0;
  if FLatestMetadata <> nil then
    Inc(Result, UInt64(FLatestMetadata.PayloadSize));
  for I:=0 to 255 do
    if FLatestAudioConfigs[I] <> nil then
    begin
      Unique:=True;
      for J:=0 to I - 1 do
        if (FLatestAudioConfigs[J] <> nil) AND
          (FLatestAudioConfigs[J].SequenceNo = FLatestAudioConfigs[I].SequenceNo) then
        begin
          Unique:=False;
          Break;
        end;
      if Unique then
        Inc(Result, UInt64(FLatestAudioConfigs[I].PayloadSize));
    end;
  for I:=0 to 255 do
    if FLatestVideoConfigs[I] <> nil then
    begin
      Unique:=True;
      for J:=0 to I - 1 do
        if (FLatestVideoConfigs[J] <> nil) AND
          (FLatestVideoConfigs[J].SequenceNo = FLatestVideoConfigs[I].SequenceNo) then
        begin
          Unique:=False;
          Break;
        end;
      if Unique then
        Inc(Result, UInt64(FLatestVideoConfigs[I].PayloadSize));
    end;
  if FLatestKeyframe <> nil then
    Inc(Result, UInt64(FLatestKeyframe.PayloadSize));
end;

function TRtmpCircularBuffer.GetRetainedPacketCountLocked: Integer;
var
  I: Integer;
  J: Integer;
  Unique: Boolean;
begin
  Result:=0;
  if FLatestMetadata <> nil then
    Inc(Result);
  for I:=0 to 255 do
    if FLatestAudioConfigs[I] <> nil then
    begin
      Unique:=True;
      for J:=0 to I - 1 do
        if (FLatestAudioConfigs[J] <> nil) AND
          (FLatestAudioConfigs[J].SequenceNo = FLatestAudioConfigs[I].SequenceNo) then
        begin
          Unique:=False;
          Break;
        end;
      if Unique then
        Inc(Result);
    end;
  for I:=0 to 255 do
    if FLatestVideoConfigs[I] <> nil then
    begin
      Unique:=True;
      for J:=0 to I - 1 do
        if (FLatestVideoConfigs[J] <> nil) AND
          (FLatestVideoConfigs[J].SequenceNo = FLatestVideoConfigs[I].SequenceNo) then
        begin
          Unique:=False;
          Break;
        end;
      if Unique then
        Inc(Result);
    end;
  if FLatestKeyframe <> nil then
    Inc(Result);
end;

function TRtmpCircularBuffer.HasPinnedConfigLocked(
  const AConfigs: TRtmpPinnedTrackPackets): Boolean;
var
  I: Integer;
begin
  Result:=False;
  for I:=0 to 255 do
    if AConfigs[I] <> nil then
      Exit(True);
end;

function TRtmpCircularBuffer.HasAudioTrackConfig(ATrackID: Integer): Boolean;
begin
  Result:=False;
  if (ATrackID < 0) OR (ATrackID > 255) then
    Exit;
  FLock.Acquire;
  try
    Result:=FLatestAudioConfigs[ATrackID] <> nil;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.HasVideoTrackConfig(ATrackID: Integer): Boolean;
begin
  Result:=False;
  if (ATrackID < 0) OR (ATrackID > 255) then
    Exit;
  FLock.Acquire;
  try
    Result:=FLatestVideoConfigs[ATrackID] <> nil;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpCircularBuffer.PinCodecConfig(const APacket: TRtmpPacket;
  AAudio: Boolean);
var
  I: Integer;
  Info: TRtmpFlvTagInfo;
  Parsed: Boolean;
begin
  if (APacket = nil) OR (APacket.Payload = nil) then
    Exit;
  Info:=Default(TRtmpFlvTagInfo);
  if AAudio then
    Parsed:=RtmpInspectFlvTag(mtAudio, APacket.Payload.Bytes, Info)
  else
    Parsed:=RtmpInspectFlvTag(mtVideo, APacket.Payload.Bytes, Info);

  if Parsed AND Info.IsMultitrack AND (Info.TrackCount > 0) then
  begin
    for I:=0 to Info.TrackCount - 1 do
      if AAudio then
        ReplacePinnedPacket(FLatestAudioConfigs[Info.Tracks[I].TrackID], APacket)
      else
        ReplacePinnedPacket(FLatestVideoConfigs[Info.Tracks[I].TrackID], APacket);
  end
  else if AAudio then
    ReplacePinnedPacket(FLatestAudioConfigs[0], APacket)
  else
    ReplacePinnedPacket(FLatestVideoConfigs[0], APacket);
end;

function TRtmpCircularBuffer.GetLatestKeyframe: TRtmpPacket;
begin
  FLock.Acquire;
  try
    Result:=FLatestKeyframe;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetLatestKeyframeSequenceNo(out ASequenceNo: UInt64): Boolean;
begin
  FLock.Acquire;
  try
    Result:=FLatestKeyframe <> nil;
    if Result then
      ASequenceNo:=FLatestKeyframe.SequenceNo
    else
      ASequenceNo:=0;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetLatestSequenceNo: UInt64;
begin
  FLock.Acquire;
  try
    Result:=0;
    if FItems.Count > 0 then
      Result:=TRtmpPacket(FItems.Last).SequenceNo;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetStats: TRtmpBufferStats;
begin
  FLock.Acquire;
  try
    Result:=SnapshotStatsLocked;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetDrainStart: UInt64;
begin
  FLock.Acquire;
  try
    Result:=FPacketOrdinal;
    if FItems.Count > 0 then
      Result:=TRtmpPacket(FItems[0]).BufferOrdinal - 1;
    if (FLatestKeyframe <> nil) AND (FLatestKeyframe.BufferOrdinal <= Result) then
      Result:=FLatestKeyframe.BufferOrdinal - 1;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpCircularBuffer.GetDrainPoint(out APacketOrdinal, AMediaOrdinal: UInt64);
begin
  FLock.Acquire;
  try
    APacketOrdinal:=FPacketOrdinal;
    AMediaOrdinal:=FMediaPacketsPushed;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetDrainSnapshot(AAfter, AThrough: UInt64;
  AMaxPackets: Integer; AMaxBytes, AMaxAgeMS: UInt64; ARequireCoherence: Boolean): TRtmpPacketArray;
var
  Bytes: UInt64;
  I: Integer;
  NowTick: UInt64;
  Packet: TRtmpPacket;
begin
  Result:=nil;
  Bytes:=0;
  NowTick:=RtmpGetTickCount64;
  FLock.Acquire;
  try
    // A keyframe pinned outside the ring may still be the next usable packet.
    Packet:=FLatestKeyframe;
    if (Packet <> nil) AND (Packet.BufferOrdinal > AAfter) AND
      (Packet.BufferOrdinal <= AThrough) AND
      ((FItems.Count = 0) OR (Packet.BufferOrdinal < TRtmpPacket(FItems[0]).BufferOrdinal)) AND
      ((NOT ARequireCoherence) OR
       ((FItems.Count > 0) AND (TRtmpPacket(FItems[0]).BufferOrdinal = Packet.BufferOrdinal + 1))) AND
      ((AMaxAgeMS = 0) OR (NowTick - Packet.ArrivalTick <= AMaxAgeMS)) then
      AppendBoundedClone(Result, Packet, AMaxPackets, AMaxBytes, Bytes);

    for I:=0 to FItems.Count - 1 do
    begin
      Packet:=TRtmpPacket(FItems[I]);
      if Packet.BufferOrdinal > AThrough then
        Break;
      if (Packet.BufferOrdinal <= AAfter) OR
        ((AMaxAgeMS > 0) AND (NowTick - Packet.ArrivalTick > AMaxAgeMS)) OR
        (UInt64(Packet.PayloadSize) > AMaxBytes) then
        Continue;
      if NOT AppendBoundedClone(Result, Packet, AMaxPackets, AMaxBytes, Bytes) then
        Break;
    end;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetSinceSequence(ASequenceNo: UInt64): TRtmpPacketArray;
var
  I: Integer;
  CountFound: Integer;
  IncludeRetainedKeyframe: Boolean;
begin
  Result:=nil;
  CountFound:=0;

  FLock.Acquire;
  try
    IncludeRetainedKeyframe:=(FLatestKeyframe <> nil) AND
      (FLatestKeyframe.SequenceNo >= ASequenceNo) AND
      (NOT HasPacketWithSequenceNoLocked(FLatestKeyframe.SequenceNo));
    if IncludeRetainedKeyframe then
      Inc(CountFound);

    for I:=0 to FItems.Count - 1 do
      if TRtmpPacket(FItems[I]).SequenceNo >= ASequenceNo then
        Inc(CountFound);

    SetLength(Result, CountFound);
    CountFound:=0;

    if IncludeRetainedKeyframe then
    begin
      Result[CountFound]:=FLatestKeyframe;
      Inc(CountFound);
    end;

    for I:=0 to FItems.Count - 1 do
      if TRtmpPacket(FItems[I]).SequenceNo >= ASequenceNo then
      begin
        Result[CountFound]:=TRtmpPacket(FItems[I]);
        Inc(CountFound);
    end;
    SortPacketsBySequence(Result);
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetSinceSequenceSnapshot(
  ASequenceNo: UInt64): TRtmpPacketArray;
var
  I: Integer;
  CountFound: Integer;
  IncludeRetainedKeyframe: Boolean;
begin
  Result:=nil;
  CountFound:=0;

  FLock.Acquire;
  try
    IncludeRetainedKeyframe:=(FLatestKeyframe <> nil) AND
      (FLatestKeyframe.SequenceNo >= ASequenceNo) AND
      (NOT HasPacketWithSequenceNoLocked(FLatestKeyframe.SequenceNo));
    if IncludeRetainedKeyframe then
      Inc(CountFound);

    for I:=0 to FItems.Count - 1 do
      if TRtmpPacket(FItems[I]).SequenceNo >= ASequenceNo then
        Inc(CountFound);

    SetLength(Result, CountFound);
    CountFound:=0;

    if IncludeRetainedKeyframe then
    begin
      Result[CountFound]:=FLatestKeyframe.CloneShallow;
      Inc(CountFound);
    end;

    for I:=0 to FItems.Count - 1 do
      if TRtmpPacket(FItems[I]).SequenceNo >= ASequenceNo then
      begin
        Result[CountFound]:=TRtmpPacket(FItems[I]).CloneShallow;
        Inc(CountFound);
      end;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.GetSinceSequenceSnapshotBounded(
  ASequenceNo: UInt64; AMaxPackets: Integer;
  AMaxBytes, AMaxAgeMS: UInt64;
  out AFirstAvailable, ANextSequenceNo: UInt64): TRtmpPacketArray;
var
  Bytes: UInt64;
  I: Integer;
  NowTick: UInt64;
  Packet: TRtmpPacket;
begin
  if (AMaxPackets < 1) OR (AMaxBytes < 1) then
    raise EArgumentOutOfRangeException.Create('Invalid reader snapshot limits');
  Result:=nil;
  AFirstAvailable:=0;
  ANextSequenceNo:=ASequenceNo;
  Bytes:=0;
  NowTick:=RtmpGetTickCount64;
  FLock.Acquire;
  try
    if (FLatestKeyframe <> nil) AND
      (FLatestKeyframe.SequenceNo >= ASequenceNo) AND
      ((AMaxAgeMS = 0) OR
       (NowTick - FLatestKeyframe.ArrivalTick <= AMaxAgeMS)) AND
      (NOT HasPacketWithSequenceNoLocked(FLatestKeyframe.SequenceNo)) AND
      HasPacketWithSequenceNoLocked(FLatestKeyframe.SequenceNo + 1) then
    begin
      Packet:=FLatestKeyframe;
      AFirstAvailable:=Packet.SequenceNo;
      if NOT AppendBoundedClone(Result, Packet, AMaxPackets,
        AMaxBytes, Bytes) then
      begin
        ANextSequenceNo:=Packet.SequenceNo + 1;
        Exit;
      end;
      ANextSequenceNo:=Packet.SequenceNo + 1;
    end;
    for I:=0 to FItems.Count - 1 do
    begin
      Packet:=TRtmpPacket(FItems[I]);
      if (Packet.SequenceNo < ASequenceNo) OR
        ((AMaxAgeMS > 0) AND
         (NowTick - Packet.ArrivalTick > AMaxAgeMS)) then
        Continue;
      if AFirstAvailable = 0 then
        AFirstAvailable:=Packet.SequenceNo;
      if NOT AppendBoundedClone(Result, Packet, AMaxPackets,
        AMaxBytes, Bytes) then
      begin
        if Length(Result) = 0 then
          ANextSequenceNo:=Packet.SequenceNo + 1;
        Break;
      end;
      ANextSequenceNo:=Packet.SequenceNo + 1;
    end;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.HasPacketWithSequenceNoLocked(ASequenceNo: UInt64): Boolean;
var
  I: Integer;
begin
  Result:=False;
  for I:=0 to FItems.Count - 1 do
    if TRtmpPacket(FItems[I]).SequenceNo = ASequenceNo then
      Exit(True);
end;

function TRtmpCircularBuffer.GetSnapshot: TRtmpPacketArray;
var
  I: Integer;
begin
  Result:=nil;
  FLock.Acquire;
  try
    SetLength(Result, FItems.Count);
    for I:=0 to FItems.Count - 1 do
      Result[I]:=TRtmpPacket(FItems[I]);
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.PeekLatest: TRtmpPacket;
begin
  Result:=nil;

  FLock.Acquire;
  try
    if FItems.Count > 0 then
      Result:=TRtmpPacket(FItems[FItems.Count - 1]);
  finally
    FLock.Release;
  end;
end;

procedure TRtmpCircularBuffer.Push(APacket: TRtmpPacket);
begin
  if APacket = nil then
    Exit;

  FLock.Acquire;
  try
    PushLocked(APacket);
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.PushAndGetStats(APacket: TRtmpPacket; out ABefore,
  AAfter: TRtmpBufferStats): Boolean;
begin
  ABefore:=Default(TRtmpBufferStats);
  AAfter:=Default(TRtmpBufferStats);
  Result:=False;
  if APacket = nil then
    Exit;

  FLock.Acquire;
  try
    ABefore:=SnapshotStatsLocked;
    PushLocked(APacket);
    AAfter:=SnapshotStatsLocked;
    Result:=True;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpCircularBuffer.GetMediaPacketRange(AMaxAgeMS: UInt64; out AFirstOrdinal, ALastOrdinal: UInt64; ACoherentOnly: Boolean);
var
  I: Integer;
  NowTick: UInt64;
  Packet: TRtmpPacket;
begin
  NowTick:=RtmpGetTickCount64;
  FLock.Acquire;
  try
    ALastOrdinal:=FMediaPacketsPushed;
    AFirstOrdinal:=ALastOrdinal + 1;
    for I:=0 to FItems.Count - 1 do
    begin
      Packet:=TRtmpPacket(FItems[I]);
      if (Packet.MediaOrdinal > 0) AND ((AMaxAgeMS = 0) OR (NowTick - Packet.ArrivalTick <= AMaxAgeMS)) then
      begin
        AFirstOrdinal:=Packet.MediaOrdinal;
        Break;
      end;
    end;
    if (FLatestKeyframe <> nil) AND (FLatestKeyframe.MediaOrdinal > 0) AND
      (FLatestKeyframe.MediaOrdinal < AFirstOrdinal) AND
      ((AMaxAgeMS = 0) OR (NowTick - FLatestKeyframe.ArrivalTick <= AMaxAgeMS)) AND
      ((NOT ACoherentOnly) OR HasPacketWithSequenceNoLocked(FLatestKeyframe.SequenceNo) OR
       HasPacketWithSequenceNoLocked(FLatestKeyframe.SequenceNo + 1)) then
      AFirstOrdinal:=FLatestKeyframe.MediaOrdinal;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpCircularBuffer.PushLocked(APacket: TRtmpPacket);
begin
  Inc(FPacketOrdinal);
  APacket.BufferOrdinal:=FPacketOrdinal;
  if FAssignSequenceNumbers then
  begin
    APacket.SequenceNo:=FNextSequenceNo;
    Inc(FNextSequenceNo);
  end;
  APacket.MediaOrdinal:=0;
  if (APacket.MessageType IN [mtAudio, mtVideo]) AND (NOT APacket.HasFlag(pfIsCodecConfig)) then
  begin
    Inc(FMediaPacketsPushed);
    APacket.MediaOrdinal:=FMediaPacketsPushed;
  end;
  if APacket.HasFlag(pfIsMetadata) then
    ReplacePinnedPacket(FLatestMetadata, APacket);
  if APacket.HasFlag(pfIsAudio) AND APacket.HasFlag(pfIsCodecConfig) then
    PinCodecConfig(APacket, True);
  if APacket.HasFlag(pfIsVideo) AND APacket.HasFlag(pfIsCodecConfig) then
    PinCodecConfig(APacket, False);
  if APacket.HasFlag(pfIsKeyframe) AND NOT APacket.HasFlag(pfIsCodecConfig) then
    ReplacePinnedPacket(FLatestKeyframe, APacket);

  FItems.Add(APacket);
  Inc(FCurrentBytes, UInt64(APacket.PayloadSize));
  Inc(FStats.TotalPacketsPushed);
  Inc(FStats.TotalBytesPushed, UInt64(APacket.PayloadSize));
  TrimToBudget;
end;

procedure TRtmpCircularBuffer.ReplacePinnedPacket(var ATarget: TRtmpPacket;
  ASource: TRtmpPacket);
var
  PayloadBytes: UInt64;
begin
  if ATarget <> nil then
    Dec(FRetainedBudgetBytes, UInt64(ATarget.PayloadSize));
  FreeAndNil(ATarget);
  if ASource <> nil then
  begin
    PayloadBytes:=UInt64(ASource.PayloadSize);
    if (FMaxRetainedBytes > 0) AND
      (PayloadBytes > FMaxRetainedBytes - FRetainedBudgetBytes) then
    begin
      Inc(FStats.FPinnedBudgetDrops);
      Exit;
    end;
    ATarget:=ASource.CloneShallow;
    Inc(FRetainedBudgetBytes, PayloadBytes);
  end;
end;

procedure TRtmpCircularBuffer.SetMaxRetainedBytes(AValue: UInt64);
begin
  FLock.Acquire;
  try
    if (AValue > 0) AND (AValue < FRetainedBudgetBytes) then
      raise EArgumentOutOfRangeException.Create(
        'Retained byte cap is below the current pinned payload');
    FMaxRetainedBytes:=AValue;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpCircularBuffer.SetMaxBytes(AValue: UInt64);
begin
  FLock.Acquire;
  try
    FMaxBytes:=AValue;
    FStats.MaxBytes:=AValue;
    TrimToBudget;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpCircularBuffer.SetMaxDurationMS(AValue: UInt32);
begin
  FLock.Acquire;
  try
    FMaxDurationMS:=AValue;
    FStats.MaxDurationMS:=AValue;
    TrimToBudget;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpCircularBuffer.SetMaxPackets(AValue: Integer);
begin
  FLock.Acquire;
  try
    FMaxPackets:=AValue;
    FStats.MaxPackets:=AValue;
    TrimToBudget;
  finally
    FLock.Release;
  end;
end;

function TRtmpCircularBuffer.SnapshotStatsLocked: TRtmpBufferStats;
var
  I: Integer;
begin
  Result:=FStats;
  Result.PacketCount:=FItems.Count;
  Result.ByteCount:=FCurrentBytes;
  Result.MaxPackets:=FMaxPackets;
  Result.MaxBytes:=FMaxBytes;
  Result.MaxDurationMS:=FMaxDurationMS;
  if FItems.Count > 1 then
    Result.WindowDurationMS:=TRtmpPacket(FItems[FItems.Count - 1]).Timestamp -
      TRtmpPacket(FItems[0]).Timestamp
  else
    Result.WindowDurationMS:=0;
  Result.HasMetadata:=FLatestMetadata <> nil;
  Result.HasAudioConfig:=HasPinnedConfigLocked(FLatestAudioConfigs);
  Result.HasVideoConfig:=HasPinnedConfigLocked(FLatestVideoConfigs);
  Result.AudioConfigTrackCount:=0;
  Result.VideoConfigTrackCount:=0;
  for I:=0 to 255 do
  begin
    if FLatestAudioConfigs[I] <> nil then
      Inc(Result.AudioConfigTrackCount);
    if FLatestVideoConfigs[I] <> nil then
      Inc(Result.VideoConfigTrackCount);
  end;
  Result.HasKeyframe:=FLatestKeyframe <> nil;
  Result.RetainedPackets:=GetRetainedPacketCountLocked;
  Result.RetainedBytes:=GetRetainedBytesLocked;
  Result.FPinnedBudgetBytes:=FRetainedBudgetBytes;
end;

procedure TRtmpCircularBuffer.TrimToBudget;
var
  DueToAgeLimit: Boolean;
  DueToByteLimit: Boolean;
  OldPacket: TRtmpPacket;
  TrimmedByBytes: Boolean;
  TrimmedByPackets: Boolean;
  TrimmedByAge: Boolean;
  DueToPacketLimit: Boolean;
  LatestPacket: TRtmpPacket;
  WindowDurationMS: UInt32;
begin
  TrimmedByBytes:=False;
  TrimmedByPackets:=False;
  TrimmedByAge:=False;
  while ((FMaxPackets > 0) AND (FItems.Count > FMaxPackets)) OR
    ((FMaxBytes > 0) AND (FCurrentBytes > FMaxBytes)) OR
    ((FMaxDurationMS > 0) AND (FItems.Count > 1)) do
  begin
    if FItems.Count = 0 then
      Break;

    DueToAgeLimit:=False;
    DueToPacketLimit:=(FMaxPackets > 0) AND (FItems.Count > FMaxPackets);
    DueToByteLimit:=(NOT DueToPacketLimit) AND (FMaxBytes > 0) AND
      (FCurrentBytes > FMaxBytes);

    if (NOT DueToPacketLimit) AND (NOT DueToByteLimit) AND
      (FMaxDurationMS > 0) AND (FItems.Count > 1) then
    begin
      LatestPacket:=TRtmpPacket(FItems[FItems.Count - 1]);
      OldPacket:=TRtmpPacket(FItems[0]);
      if (LatestPacket <> nil) AND (OldPacket <> nil) AND
        (LatestPacket.Timestamp >= OldPacket.Timestamp) then
      begin
        WindowDurationMS:=LatestPacket.Timestamp - OldPacket.Timestamp;
        DueToAgeLimit:=WindowDurationMS > FMaxDurationMS;
      end;
    end;

    if DueToPacketLimit then
      TrimmedByPackets:=True
    else if DueToAgeLimit then
      TrimmedByAge:=True
    else if DueToByteLimit then
      TrimmedByBytes:=True;

    if NOT (DueToPacketLimit OR DueToAgeLimit OR DueToByteLimit) then
      Break;

    OldPacket:=TRtmpPacket(FItems[0]);
    if OldPacket <> nil then
    begin
      Dec(FCurrentBytes, UInt64(OldPacket.PayloadSize));
      Inc(FStats.EvictedPackets);
      Inc(FStats.EvictedBytes, UInt64(OldPacket.PayloadSize));
      if DueToPacketLimit then
        Inc(FStats.EvictedByPacketLimit)
      else if DueToAgeLimit then
        Inc(FStats.EvictedByAgeLimit)
      else if DueToByteLimit then
        Inc(FStats.EvictedByByteLimit);
    end;
    FItems.Delete(0);
  end;

  if TrimmedByPackets then
    Inc(FStats.TrimEventsByPackets);
  if TrimmedByBytes then
    Inc(FStats.TrimEventsByBytes);
  if TrimmedByAge then
    Inc(FStats.TrimEventsByAge);
end;

end.
