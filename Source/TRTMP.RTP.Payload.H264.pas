unit TRTMP.RTP.Payload.H264;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media, TRTMP.RTP.Packet;

type
  TH264Result = (hrPending, hrPicture, hrDropped);

  // Ordered RTP input for one negotiated SSRC. Call Expire on idle ticks.
  TH264Assembler = class
  private
    FLimit, FPacketLimit, FPackets, FCount, FUsed: Integer;
    FStartMS: UInt64;
    FTimeoutMS, FTimestamp: UInt32;
    FExpected: Word;
    FFragment: Byte;
    FDiscard, FKey: Boolean;
    FData: TBytes;
    FParts: array[0..1023] of TMediaRange;
    function Append(const B: TBytes; P, N: Integer; Header: Byte): Boolean;
    function Decode(const B: TBytes): Boolean;
    procedure Discard;
  public
    constructor Create(MaxBytes: Integer = 8388608; MaxPackets: Integer = 8192; MaxAgeMS: Cardinal = 250);
    procedure Reset;
    function Expire(NowMS: UInt64): Boolean;
    function Push(const Packet: TRtpPacket; NowMS: UInt64; out Data: TMediaAccessUnit): TH264Result;
  end;

// Budget is the available RTP payload after transport, extensions and protection.
function H264Packetize(const Picture: IMediaPayload; Budget: Integer;
  MaxPackets: Integer = 8192): TRtpPayloads;
function H264ParameterSets(const AVCC: TBytes): IMediaPayload;

implementation

function ValidHeader(Header: Byte): Boolean;
begin
  Result:=((Header AND $80) = 0) AND ((Header AND 31) IN [1..23]);
end;

function H264ParameterSets(const AVCC: TBytes): IMediaPayload;
var
  Parts: array[0..285] of TMediaRange;
  Group, P, I, Count, N, K: Integer;
begin
  Result:=nil;
  if (Length(AVCC) < 7) OR (AVCC[0] <> 1) OR ((AVCC[4] AND 3) = 2) then
    Exit;
  P:=5;
  K:=0;
  for Group:=7 to 8 do
  begin
    if P >= Length(AVCC) then
      Exit;
    Count:=AVCC[P];
    if Group = 7 then
      Count:=Count AND 31;
    if Count = 0 then
      Exit;
    Inc(P);
    for I:=1 to Count do
    begin
      if Length(AVCC) - P < 2 then
        Exit;
      N:=RtpRead16(AVCC, P);
      Inc(P, 2);
      if (N = 0) OR (N > Length(AVCC) - P) OR ((AVCC[P] AND $9F) <> Group) then
        Exit;
      Parts[K].Offset:=P;
      Parts[K].Size:=N;
      Inc(K);
      Inc(P, N);
    end;
  end;
  Result:=MediaPayload(AVCC, Slice(Parts, K));
end;

function H264Packetize(const Picture: IMediaPayload; Budget, MaxPackets: Integer): TRtpPayloads;
var
  I, J, P, Last, N, Used, Count: Integer;
  Part: TMediaRange;
  Header, NRI: Byte;
  Packets: TRtpPayloads;

  procedure AllocatePacket(Size: Integer);
  begin
    if Count >= MaxPackets then
      raise ERangeError.Create('H.264 packet count exceeds limit');
    if Count = Length(Packets) then
      SetLength(Packets, Count * 2 + 1);
    SetLength(Packets[Count], Size);
    Inc(Count);
  end;

begin
  if (Budget < 3) OR (Budget > 65523) OR (Picture = nil) OR
    (MaxPackets < 1) OR (MaxPackets > 65535) then
    raise ERangeError.Create('Invalid H.264 packetizer input');
  Count:=0;
  I:=0;
  while I < Picture.PartCount do
  begin
    Part:=Picture.Part(I);
    Picture.CopyTo(Part.Offset, 1, Header);
    if NOT ValidHeader(Header) then
      raise ERangeError.Create('Expected a single H.264 NAL per range');
    if Part.Size > Budget then
    begin
      P:=1;
      while P < Part.Size do
      begin
        N:=Part.Size - P;
        if N > Budget - 2 then
          N:=Budget - 2;
        AllocatePacket(N + 2);
        Packets[Count - 1][0]:=(Header AND $60) OR 28;
        Packets[Count - 1][1]:=(Header AND 31) OR (Ord(P = 1) SHL 7) OR
          (Ord(P + N = Part.Size) SHL 6);
        Picture.CopyTo(Part.Offset + P, N, Packets[Count - 1][2]);
        Inc(P, N);
      end;
      Inc(I);
      Continue;
    end;
    Last:=I;
    Used:=Part.Size + 3;
    NRI:=Header AND $60;
    while Last + 1 < Picture.PartCount do
    begin
      Part:=Picture.Part(Last + 1);
      if Part.Size > Budget - Used - 2 then
        Break;
      Picture.CopyTo(Part.Offset, 1, Header);
      if NOT ValidHeader(Header) then
        raise ERangeError.Create('Invalid STAP-A member');
      if (Header AND $60) > NRI then
        NRI:=Header AND $60;
      Inc(Used, Part.Size + 2);
      Inc(Last);
    end;
    if Last = I then
    begin
      Part:=Picture.Part(I);
      AllocatePacket(Part.Size);
      Picture.CopyTo(Part.Offset, Part.Size, Packets[Count - 1][0]);
    end else
    begin
      AllocatePacket(Used);
      Packets[Count - 1][0]:=NRI OR 24;
      P:=1;
      for J:=I to Last do
      begin
        Part:=Picture.Part(J);
        RtpWrite16(Packets[Count - 1], P, Part.Size);
        Picture.CopyTo(Part.Offset, Part.Size, Packets[Count - 1][P + 2]);
        Inc(P, Part.Size + 2);
      end;
    end;
    I:=Last + 1;
  end;
  SetLength(Packets, Count);
  Result:=Packets;
end;

constructor TH264Assembler.Create(MaxBytes, MaxPackets: Integer; MaxAgeMS: Cardinal);
begin
  inherited Create;
  if (MaxBytes < 1) OR (MaxPackets < 1) OR (MaxAgeMS = 0) then
    raise ERangeError.Create('Invalid H.264 assembly limits');
  FLimit:=MaxBytes;
  FPacketLimit:=MaxPackets;
  FTimeoutMS:=MaxAgeMS;
end;

procedure TH264Assembler.Reset;
begin
  FUsed:=0;
  FCount:=0;
  FPackets:=0;
  FKey:=False;
  FFragment:=0;
  FDiscard:=False;
end;

procedure TH264Assembler.Discard;
begin
  Reset;
  FDiscard:=True;
end;

function TH264Assembler.Expire(NowMS: UInt64): Boolean;
begin
  Result:=(FPackets > 0) AND (NowMS - FStartMS >= FTimeoutMS);
  if Result then
    Discard;
end;

function TH264Assembler.Append(const B: TBytes; P, N: Integer; Header: Byte): Boolean;
var
  Needed, Capacity: Integer;
begin
  Result:=False;
  if (N < 0) OR (N > FLimit - FUsed - Ord(Header <> 0)) then
    Exit;
  Needed:=FUsed + N + Ord(Header <> 0);
  if Needed > Length(FData) then
  begin
    Capacity:=Length(FData);
    if Capacity > FLimit DIV 2 then
      Capacity:=FLimit
    else
      Capacity:=Capacity * 2;
    if Capacity < Needed then
      Capacity:=Needed;
    SetLength(FData, Capacity);
  end;
  if Header <> 0 then
  begin
    if (FCount = Length(FParts)) OR NOT ValidHeader(Header) then
      Exit;
    FParts[FCount].Offset:=FUsed;
    FParts[FCount].Size:=1;
    Inc(FCount);
    FData[FUsed]:=Header;
    Inc(FUsed);
    if (Header AND 31) = 5 then
      FKey:=True;
  end;
  if N > 0 then
    Move(B[P], FData[FUsed], N);
  Inc(FParts[FCount - 1].Size, N);
  Inc(FUsed, N);
  Result:=True;
end;

function TH264Assembler.Decode(const B: TBytes): Boolean;
var
  P, N: Integer;
  Header: Byte;
begin
  Result:=False;
  if (Length(B) < 1) OR (Length(B) > 65523) OR ((B[0] AND $80) <> 0) then
    Exit;
  if (B[0] AND 31) = 28 then
  begin
    if (Length(B) < 2) OR ((B[1] AND $C0) = $C0) then
      Exit;
    Header:=(B[0] AND $60) OR (B[1] AND 31);
    if NOT ValidHeader(Header) then
      Exit;
    if (B[1] AND $80) <> 0 then
    begin
      if FFragment <> 0 then
        Exit;
      FFragment:=Header;
    end else
    begin
      if FFragment <> Header then
        Exit;
      Header:=0;
    end;
    if (B[1] AND $40) <> 0 then
      FFragment:=0;
    Exit(Append(B, 2, Length(B) - 2, Header));
  end;
  if FFragment <> 0 then
    Exit;
  if (B[0] AND 31) <> 24 then
    Exit(ValidHeader(B[0]) AND Append(B, 1, Length(B) - 1, B[0]));
  P:=1;
  while P < Length(B) do
  begin
    if Length(B) - P < 2 then
      Exit;
    N:=RtpRead16(B, P);
    Inc(P, 2);
    if (N = 0) OR (N > Length(B) - P) OR NOT ValidHeader(B[P]) OR
      NOT Append(B, P + 1, N - 1, B[P]) then
      Exit;
    Inc(P, N);
  end;
  Result:=P > 1;
end;

function TH264Assembler.Push(const Packet: TRtpPacket; NowMS: UInt64;
  out Data: TMediaAccessUnit): TH264Result;
var
  Lost: Boolean;
begin
  Data:=Default(TMediaAccessUnit);
  Lost:=Expire(NowMS);
  if (FPackets > 0) AND (FTimestamp <> Packet.Timestamp) then
  begin
    Reset;
    Lost:=True;
  end;
  if FDiscard AND (FTimestamp = Packet.Timestamp) then
    Exit(hrDropped);
  if FPackets = 0 then
  begin
    FDiscard:=False;
    FStartMS:=NowMS;
    FTimestamp:=Packet.Timestamp;
    FExpected:=Packet.Sequence;
  end;
  if (FExpected <> Packet.Sequence) OR (FPackets >= FPacketLimit) OR
    NOT Decode(Packet.Payload) OR (Packet.Marker AND (FFragment <> 0)) then
  begin
    Discard;
    Exit(hrDropped);
  end;
  FExpected:=(Integer(Packet.Sequence) + 1) AND $FFFF;
  Inc(FPackets);
  Data.Discontinuity:=Lost;
  if NOT Packet.Marker then
    Exit(hrPending);
  Data.Payload:=MediaPayload(Copy(FData, 0, FUsed), Slice(FParts, FCount));
  Data.Keyframe:=FKey;
  Data.ArrivalMS:=FStartMS;
  Reset;
  Result:=hrPicture;
end;

end.
