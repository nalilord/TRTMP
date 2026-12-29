program RtmpTimestampResetSmoke;

{$IFDEF FPC}{$MODE DELPHI}{$H+}{$ELSE}{$APPTYPE CONSOLE}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils,
  TRTMP.RTMP.Media.Analyzer,
  TRTMP.RTMP.Media.Buffer,
  TRTMP.RTMP.Media.Packet,
  TRTMP.RTMP.Protocol.Chunk,
  TRTMP.RTMP.Types;

procedure Check(ACondition: Boolean; const AMessage: string);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function Keyframe(ATimestamp: UInt32): TRtmpPacket;
begin
  Result:=TRtmpPacket.Create(mtVideo, ATimestamp, 0, 1, 6,
    TRtmpSharedPayload.Create(TBytes.Create($17, 1, 0, 0, 0, $65)),
    [pfIsVideo, pfIsKeyframe], 0);
end;

procedure CheckBuffer;
var
  After, Before: TRtmpBufferStats;
  Buffer: TRtmpCircularBuffer;
begin
  Buffer:=TRtmpCircularBuffer.Create(3, 4096, 80);
  try
    Buffer.AssignSequenceNumbers:=True;
    Buffer.Push(Keyframe(1000));
    Buffer.Push(Keyframe(1040));
    Check(Buffer.PushAndGetStats(Keyframe(0), Before, After), 'Reset packet rejected');
    Check((Before.WindowDurationMS = 40) AND (After.WindowDurationMS = 0),
      'Invalid duration across two publisher clocks');
    Check((After.PacketCount = 3) AND (After.EvictedPackets = 0), 'Spurious age eviction');
    Buffer.Push(Keyframe(40));
    Buffer.Push(Keyframe(80));
    Check(Buffer.GetStats.WindowDurationMS = 80, 'New publisher duration');
    Buffer.Push(Keyframe(160));
    After:=Buffer.GetStats;
    Check((After.PacketCount = 2) AND (After.WindowDurationMS = 80) AND
      (After.EvictedByAgeLimit = 1), 'Age limit did not recover');
  finally
    Buffer.Free;
  end;
end;

procedure CheckIntervals;
var
  Analyzer: TRtmpAnalyzer;

  procedure Feed(ATimestamp: UInt32; AExpected: Integer);
  var
    Packet: TRtmpPacket;
  begin
    Packet:=Keyframe(ATimestamp);
    try
      Analyzer.Feed(Packet);
      Check(Analyzer.GetSnapshot.KeyframeIntervalMS = AExpected, 'Unexpected keyframe interval');
    finally
      Packet.Free;
    end;
  end;

begin
  Analyzer:=TRtmpAnalyzer.Create;
  try
    Feed(1000, 0);
    Feed(1040, 40);
    Feed(0, 0);
    Feed(60, 60);
  finally
    Analyzer.Free;
  end;
end;

procedure CheckChunks;
var
  Reader: TRtmpChunkReassembler;

  procedure Expect(ATimestamp: UInt32);
  var
    Message: TRtmpChunkMessage;
  begin
    Check(Reader.TryReadMessage(Message), 'Missing message');
    Check(Message.Timestamp = ATimestamp, 'Incorrect message time');
    Check((Length(Message.Payload) = 1) AND (Message.Payload[0] = $17), 'Changed payload');
  end;

begin
  Reader:=TRtmpChunkReassembler.Create;
  try
    // Two absolute headers on CSID 6, followed by a compressed header
    // reusing the difference. Each message contains a single video byte.
    Reader.AppendBytes(TBytes.Create(
      $06, 0, 3, $E8, 0, 0, 1, 9, 1, 0, 0, 0, $17,
      $06, 0, 2, $58, 0, 0, 1, 9, 1, 0, 0, 0, $17,
      $C6, $17));
    Expect(1000);
    Expect(600);
    Expect(200);

    // Absolute zero, delta-only, then an extended time just before wrap.
    Reader.AppendBytes(TBytes.Create(
      $06, 0, 0, 0, 0, 0, 1, 9, 1, 0, 0, 0, $17,
      $86, 0, 0, 40, $17,
      $06, $FF, $FF, $FF, 0, 0, 1, 9, 1, 0, 0, 0, $FF, $FF, $FF, $F0, $17,
      $46, 0, 0, 32, 0, 0, 1, 9, $17));
    Expect(0);
    Expect(40);
    Expect($FFFFFFF0);
    Expect(16);
    Check((Reader.PendingBytes = 0) AND (Reader.ActiveBytes = 0), 'Unconsumed chunk data');
  finally
    Reader.Free;
  end;
end;

begin
  CheckBuffer;
  CheckIntervals;
  CheckChunks;
  Writeln('RtmpTimestampResetSmoke PASS');
end.
