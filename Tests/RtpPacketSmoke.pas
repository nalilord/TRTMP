program RtpPacketSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  SysUtils, TRTMP.Core.Media, TRTMP.RTP.Packet, TRTMP.RTP.RTCP, TRTMP.RTP.Payload.H264,
  TRTMP.RTP.Payload.Opus;

procedure Check(OK: Boolean; const Msg: string);
begin
  if NOT OK then
    raise Exception.Create(Msg);
end;

function Bytes(const Data: array of Byte): TBytes;
begin
  Result:=nil;
  SetLength(Result, Length(Data));
  if Length(Data) > 0 then
    Move(Data[0], Result[0], Length(Data));
end;

function Same(const A, B: TBytes): Boolean;
begin
  Result:=(Length(A) = Length(B)) AND CompareMem(@A[0], @B[0], Length(A));
end;

procedure TestHeader;
var
  Wire, Bad: TBytes;
  P: TRtpPacket;
  I: Integer;
begin
  Wire:=Bytes([$B1, $E0, $FF, $FF, $FF, $FF, $FF, $FE, 1, 2, 3, 4,
    5, 6, 7, 8, $BE, $DE, 0, 1, 9, 10, 11, 12, 13, 14, 0, 2]);
  Check(TRtpPacket.TryParse(Wire, P), 'Header parse');
  Check(P.Marker AND (P.PayloadType = 96) AND (P.Sequence = 65535) AND
    (P.Timestamp = UInt32($FFFFFFFE)) AND (P.SSRC = $01020304), 'Header fields');
  Check((P.CSRC[0] = $05060708) AND (P.Padding = 2) AND (P.ExtensionProfile = $BEDE) AND
    (P.HeaderSize = 24) AND Same(P.Payload, Bytes([13, 14])), 'Header lengths');
  Check(Same(P.Encode, Wire), 'Header encode');
  for I:=0 to 24 do
    Check(NOT TRtpPacket.TryParse(Copy(Wire, 0, I), P), 'Truncated packet');
  Check(NOT TRtpPacket.TryParse(Wire, P, 27), 'Size cap');
  Check(NOT TRtpPacket.TryParse(Wire, P, 28, 3), 'Extension cap');
  Bad:=Copy(Wire, 0, Length(Wire));
  Bad[High(Bad)]:=0;
  Check(NOT TRtpPacket.TryParse(Bad, P), 'Zero padding');
  Bad[High(Bad)]:=5;
  Check(NOT TRtpPacket.TryParse(Bad, P), 'Padding overlap');
  Bad[High(Bad)]:=2;
  Bad[18]:=255;
  Check(NOT TRtpPacket.TryParse(Bad, P), 'Extension length');
  Bad[0]:=$40;
  Check(NOT TRtpPacket.TryParse(Bad, P), 'Version');
end;

procedure TestH264;
var
  Assembler: TH264Assembler;
  Picture, Config: IMediaPayload;
  Parts: array[0..2] of TMediaRange;
  Packets: TRtpPayloads;
  P: TRtpPacket;
  D: TMediaAccessUnit;
  Status: TH264Result;
  I, Budget: Integer;
  B: TBytes;
begin
  Config:=H264ParameterSets(Bytes([1, 66, 0, 31, 255, 225, 0, 2, $67, 1, 1, 0, 2, $68, 2]));
  Check((Config <> nil) AND (Config.PartCount = 2), 'AVCC');
  Packets:=H264Packetize(Config, 10);
  Check((Length(Packets) = 1) AND Same(Packets[0], Bytes([$78, 0, 2, $67, 1, 0, 2, $68, 2])), 'STAP-A');
  B:=Bytes([$67, 1, $68, 2, $65, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
  Parts[0].Offset:=0;
  Parts[0].Size:=2;
  Parts[1].Offset:=2;
  Parts[1].Size:=2;
  Parts[2].Offset:=4;
  Parts[2].Size:=13;
  Picture:=MediaPayload(B, Parts);
  Assembler:=TH264Assembler.Create(32, 16, 20);
  try
    P:=Default(TRtpPacket);
    Status:=hrDropped;
    for Budget:=3 to 24 do
    begin
      P.Timestamp:=Budget;
      Packets:=H264Packetize(Picture, Budget);
      for I:=0 to High(Packets) do
      begin
        P.Sequence:=(65535 + I) AND 65535;
        P.Marker:=I = High(Packets);
        P.Payload:=Packets[I];
        Check(Length(P.Payload) <= Budget, 'Payload exceeds budget');
        Status:=Assembler.Push(P, I, D);
        if NOT P.Marker then
          Check(Status = hrPending, 'Premature picture');
      end;
      Check((Status = hrPicture) AND D.Keyframe AND Same(D.Payload.Bytes, B) AND
        (D.Payload.PartCount = 3), 'Reassembly');
    end;
    P.Sequence:=0;
    P.Marker:=False;
    P.Payload:=Bytes([$7C, $85, 1]);
    Check(Assembler.Push(P, 0, D) = hrPending, 'Start FU');
    P.Sequence:=2;
    P.Marker:=True;
    P.Payload:=Bytes([$7C, $45, 3]);
    Check(Assembler.Push(P, 2, D) = hrDropped, 'Missing middle fragment');
    Inc(P.Timestamp);
    P.Payload:=Bytes([$78, 0, 4, $65]);
    Check(Assembler.Push(P, 3, D) = hrDropped, 'Bad STAP length');
    Inc(P.Timestamp);
    P.Payload:=Bytes([$78, 0, 1, $78]);
    Check(Assembler.Push(P, 4, D) = hrDropped, 'Nested STAP');
    Inc(P.Timestamp);
    P.Payload:=Bytes([$7C, $85, 1]);
    P.Marker:=False;
    Check(Assembler.Push(P, 5, D) = hrPending, 'Partial');
    Check(Assembler.Expire(25), 'Idle fragment');
    P.Marker:=True;
    P.Payload:=Bytes([$65, 1]);
    Check(Assembler.Push(P, 26, D) = hrDropped, 'Expired tail');
    Inc(P.Timestamp);
    Check(Assembler.Push(P, 27, D) = hrPicture, 'After timeout');
    SetLength(P.Payload, 33);
    Check(Assembler.Push(P, 28, D) = hrDropped, 'Reassembly size cap');
  finally
    Assembler.Free;
  end;
end;

procedure TestOpus;
begin
  Check(OpusPacketSamples(Bytes([$F8, $FF, $FE])) = 960, '20 ms');
  Check(OpusPacketSamples(Bytes([$80, 1])) = 120, '2.5 ms');
  Check(OpusPacketSamples(Bytes([$19, 1, 2])) = 5760, '120 ms');
  Check(OpusPacketSamples(Bytes([$FA, 1, 1, 2, 3])) = 1920, 'VBR two');
  Check(OpusPacketSamples(Bytes([$FB, $C2, 1, 1, 1, 2, 3, 0])) = 1920, 'Padded VBR');
  Check(OpusPacketSamples(Bytes([$FB, 7])) = 0, 'Over 120 ms');
  Check(OpusPacketSamples(Bytes([$FB, 0])) = 0, 'Missing frame');
  Check(OpusPacketSamples(Bytes([$FB, $42, 255])) = 0, 'Bad padding');
  Check(OpusPacketSamples(Bytes([$FA, 252])) = 0, 'Truncated frame size');
  Check(OpusPacketSamples(Bytes([$F9, 1])) = 0, 'Uneven CBR');
end;

procedure TestBoundedParsing;
var
  I, J: Integer;
  Value: UInt32;
  B: TBytes;
  P: TRtpPacket;
  Messages: TRtcpMessages;
  D: TMediaAccessUnit;
  Assembler: TH264Assembler;
begin
  Value:=37;
  Assembler:=TH264Assembler.Create(512, 16, 5);
  try
    for I:=0 to 4095 do
    begin
      SetLength(B, I MOD 128);
      for J:=0 to High(B) do
      begin
        Value:=(UInt64(Value) * 1664525 + 1013904223) AND $FFFFFFFF;
        B[J]:=Value SHR 24;
      end;
      if TRtpPacket.TryParse(B, P) then
        Check(Length(P.Encode) = Length(B), 'Re-encoded length');
      if Length(B) >= 4 then
      begin
        B[0]:=$80 OR (I AND 31);
        B[1]:=200 + ((I DIV 128) MOD 7);
        RtpWrite16(B, 2, Length(B) DIV 4 - 1);
        ParseRtcp(B, Messages);
      end;
      P.Payload:=B;
      P.Timestamp:=I;
      P.Marker:=True;
      Assembler.Push(P, I, D);
      OpusPacketSamples(B);
    end;
  finally
    Assembler.Free;
  end;
end;

procedure TestControl;
var
  M: TRtcpMessage;
  Parts: TRtcpMessages;
  Wire: TBytes;
begin
  M:=Default(TRtcpMessage);
  M.Kind:=rkSenderReport;
  M.SSRC:=123;
  M.NTP:=(UInt64($F0000001) SHL 32) OR $80000000;
  M.Timestamp:=42;
  M.Packets:=9;
  M.Octets:=7000;
  SetLength(M.Reports, 1);
  M.Reports[0].SSRC:=567;
  M.Reports[0].Lost:=-3;
  M.Reports[0].FractionLost:=191;
  M.Reports[0].HighestSequence:=65539;
  M.Reports[0].Jitter:=484;
  M.Reports[0].LSR:=$FFFF0000;
  M.Reports[0].DLSR:=$10000;
  Wire:=RtcpCompound(M, 'sample', True);
  Check(ParseRtcp(Wire, Parts) AND (Length(Parts) = 3), 'Compound RTCP');
  Check((Parts[0].NTP = M.NTP) AND (Parts[0].Octets = 7000) AND (Parts[0].Packets = 9)
    AND (Parts[0].Timestamp = 42), 'SR counters');
  Check((Parts[0].Reports[0].Lost = -3) AND (Parts[0].Reports[0].FractionLost = 191) AND
    (Parts[0].Reports[0].Jitter = 484) AND (Parts[0].Reports[0].HighestSequence = 65539), 'Report block');
  Check(RtcpRoundTripMS($4000, Parts[0].Reports[0]) = 250, 'RTT wrap');
  Check((Parts[1].CName = 'sample') AND (Parts[2].Kind = rkBye), 'SDES or BYE');
  Wire[High(Wire) - 5]:=$FF;
  Check(NOT ParseRtcp(Wire, Parts) AND (Length(Parts) = 0), 'Compound tail');
  Check(NOT ParseRtcp(Bytes([$81, 201, 0, 1, 0, 0, 0, 1]), Parts), 'Short RR');
  Check(NOT ParseRtcp(Bytes([$81, 202, 0, 2, 0, 0, 0, 1, 1, 255, 0, 0]), Parts), 'Short SDES');
  M:=Default(TRtcpMessage);
  M.SSRC:=1;
  M.MediaSSRC:=2;
  M.Kind:=rkPli;
  Check(Same(M.Encode, Bytes([$81, 206, 0, 2, 0, 0, 0, 1, 0, 0, 0, 2])), 'PLI wire');
  M.Kind:=rkNack;
  M.PID:=65535;
  M.Mask:=7;
  Check(ParseRtcp(M.Encode, Parts) AND (Length(Parts) = 1) AND
    (Parts[0].PID = 65535) AND (Parts[0].Mask = 7), 'NACK');
end;

begin
  TestBoundedParsing;
  TestControl;
  TestHeader;
  TestH264;
  TestOpus;
  WriteLn('RTP packet and payload tests PASS');
end.
