program RtmpRelaySequenceSmoke;

{$IFDEF FPC}{$MODE DELPHI}{$H+}{$ENDIF}

{
  Regression: a server playback buffer fed by one publisher session after
  another. Every session numbers its packets from 0; players resume by
  sequence number. Without AssignSequenceNumbers a player that read session
  A up to sequence 9 waits for the next session to pass 9, and a new player
  bootstraps at session A's last keyframe. With it, both follow session B at
  once. (Seen live: a waiting player got session B only near its end.)
}

uses
  SysUtils,
  TRTMP.RTMP.Media.Buffer,
  TRTMP.RTMP.Media.Packet,
  TRTMP.RTMP.Types;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

// One publisher session: ACount video packets numbered 0.., keyframe every 5.
procedure PublishSession(ABuffer: TRtmpCircularBuffer; ACount: Integer; ATimestampBase: UInt32);
var
  Flags: TRtmpPacketFlags;
  I: Integer;
begin
  for I:=0 to ACount - 1 do
  begin
    Flags:=[pfIsVideo];
    if I MOD 5 = 0 then
      Include(Flags, pfIsKeyframe);
    ABuffer.Push(TRtmpPacket.Create(mtVideo, ATimestampBase + UInt32(I * 40), 40, 1, 6,
      TRtmpSharedPayload.Create(4), Flags, UInt64(I), 0));
  end;
end;

// Reads like TRtmpServerSession.PumpPlayPackets; returns packets delivered.
function Pump(ABuffer: TRtmpCircularBuffer; var APosition: UInt64): Integer;
var
  I: Integer;
  Packets: TRtmpPacketArray;
begin
  Result:=0;
  Packets:=ABuffer.GetSinceSequenceSnapshot(APosition);
  try
    for I:=0 to High(Packets) do
      if Packets[I].SequenceNo >= APosition then
      begin
        Inc(Result);
        APosition:=Packets[I].SequenceNo + 1;
      end;
  finally
    for I:=0 to High(Packets) do
      Packets[I].Free;
  end;
end;

procedure RunCase(AAssign: Boolean; out AWaitingGot, ANewGot: Integer);
var
  Buffer: TRtmpCircularBuffer;
  Waiting: UInt64;
  Joining: UInt64;
begin
  Buffer:=TRtmpCircularBuffer.Create(1000, 1024 * 1024);
  try
    Buffer.AssignSequenceNumbers:=AAssign;
    Waiting:=0;
    PublishSession(Buffer, 10, 0);
    Check(Pump(Buffer, Waiting) = 10, 'player missed session A');
    // Session A leaves, session B publishes 6 packets (numbered 0..5).
    PublishSession(Buffer, 6, 0);
    AWaitingGot:=Pump(Buffer, Waiting);
    // A player joining now bootstraps at the latest keyframe.
    if NOT Buffer.GetLatestKeyframeSequenceNo(Joining) then
      Joining:=0;
    ANewGot:=Pump(Buffer, Joining);
  finally
    Buffer.Free;
  end;
end;

var
  WaitingGot, NewGot: Integer;
  OldWaiting, OldNew: Integer;
begin
  RunCase(False, OldWaiting, OldNew);
  Check(OldWaiting = 0, 'expected the old failure without buffer numbering');
  RunCase(True, WaitingGot, NewGot);
  Check(WaitingGot = 6, 'waiting player must receive all of session B');
  // Latest keyframe of session B is its packet 5; the joiner gets that one.
  Check(NewGot = 1, 'joining player must start at session B''s latest keyframe');
  Writeln('RtmpRelaySequenceSmoke: PASS (playback buffer sequence across publisher sessions)');
  Writeln(Format('caller numbering: waiting player got %d of 6, new player got %d', [OldWaiting, OldNew]));
  Writeln(Format('buffer numbering: waiting player got %d of 6, new player got %d', [WaitingGot, NewGot]));
end.
