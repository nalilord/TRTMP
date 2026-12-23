unit TRTMP.RTP.Packet;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils;

type
  TRtpPacket = record
    Marker, HasExtension: Boolean;
    PayloadType, Padding: Byte;
    Sequence, ExtensionProfile: Word;
    Timestamp, SSRC: UInt32;
    CSRC: array of UInt32;
    Extension, Payload: TBytes;
    function HeaderSize: Integer;
    function Encode(MaxSize: Integer = 65535): TBytes;
    class function TryParse(const Wire: TBytes; out Packet: TRtpPacket;
      MaxSize: Integer = 65535; MaxExtension: Integer = 4096): Boolean; static;
  end;

  TRtpPackets = array of TRtpPacket;
  TRtpPayloads = array of TBytes;

// Callers check the enclosing structure's bounds before accessing fields.
function RtpRead16(const B: TBytes; P: Integer): Word; inline;
function RtpRead32(const B: TBytes; P: Integer): UInt32; inline;
procedure RtpWrite16(var B: TBytes; P: Integer; Value: Word); inline;
procedure RtpWrite32(var B: TBytes; P: Integer; Value: UInt32); inline;

implementation

function RtpRead16(const B: TBytes; P: Integer): Word;
begin
  Result:=(Word(B[P]) SHL 8) OR B[P + 1];
end;

function RtpRead32(const B: TBytes; P: Integer): UInt32;
begin
  Result:=(UInt32(RtpRead16(B, P)) SHL 16) OR RtpRead16(B, P + 2);
end;

procedure RtpWrite16(var B: TBytes; P: Integer; Value: Word);
begin
  B[P]:=Value SHR 8;
  B[P + 1]:=Value AND 255;
end;

procedure RtpWrite32(var B: TBytes; P: Integer; Value: UInt32);
begin
  RtpWrite16(B, P, Value SHR 16);
  RtpWrite16(B, P + 2, Value AND $FFFF);
end;

function TRtpPacket.HeaderSize: Integer;
begin
  if (Length(CSRC) > 15) OR (Length(Extension) > 65516) OR
    ((Length(Extension) MOD 4) <> 0) OR ((Length(Extension) > 0) AND NOT HasExtension) then
    raise ERangeError.Create('Invalid RTP header dimensions');
  Result:=12 + Length(CSRC) * 4;
  if HasExtension then
    Inc(Result, 4 + Length(Extension));
end;

function TRtpPacket.Encode(MaxSize: Integer): TBytes;
var
  I, P, N: Integer;
begin
  Result:=nil;
  N:=HeaderSize + Padding;
  if (MaxSize < N) OR (MaxSize > 65535) OR (Length(Payload) > MaxSize - N) OR
    (PayloadType > 127) then
    raise ERangeError.Create('Invalid RTP size or payload type');
  SetLength(Result, N + Length(Payload));
  Result[0]:=$80 OR Length(CSRC) OR (Ord(Padding > 0) SHL 5) OR (Ord(HasExtension) SHL 4);
  Result[1]:=PayloadType OR (Ord(Marker) SHL 7);
  RtpWrite16(Result, 2, Sequence);
  RtpWrite32(Result, 4, Timestamp);
  RtpWrite32(Result, 8, SSRC);
  P:=12;
  for I:=0 to High(CSRC) do
  begin
    RtpWrite32(Result, P, CSRC[I]);
    Inc(P, 4);
  end;
  if HasExtension then
  begin
    RtpWrite16(Result, P, ExtensionProfile);
    RtpWrite16(Result, P + 2, Length(Extension) DIV 4);
    Inc(P, 4);
    if Length(Extension) > 0 then
      Move(Extension[0], Result[P], Length(Extension));
    Inc(P, Length(Extension));
  end;
  if Length(Payload) > 0 then
    Move(Payload[0], Result[P], Length(Payload));
  if Padding > 0 then
    Result[High(Result)]:=Padding;
end;

class function TRtpPacket.TryParse(const Wire: TBytes; out Packet: TRtpPacket;
  MaxSize, MaxExtension: Integer): Boolean;
var
  I, Count, P, ExtSize, Pad: Integer;
  Ext: Boolean;
begin
  Result:=False;
  Packet:=Default(TRtpPacket);
  if (Length(Wire) < 12) OR (Length(Wire) > 65535) OR (Length(Wire) > MaxSize) OR
    (Wire[0] SHR 6 <> 2) then
    Exit;
  Count:=Wire[0] AND 15;
  P:=12 + Count * 4;
  if P > Length(Wire) then
    Exit;
  Ext:=(Wire[0] AND $10) <> 0;
  ExtSize:=0;
  if Ext then
  begin
    if Length(Wire) - P < 4 then
      Exit;
    ExtSize:=Integer(RtpRead16(Wire, P + 2)) * 4;
    if (ExtSize > MaxExtension) OR (ExtSize > Length(Wire) - P - 4) then
      Exit;
    Inc(P, 4 + ExtSize);
  end;
  Pad:=0;
  if (Wire[0] AND $20) <> 0 then
  begin
    Pad:=Wire[High(Wire)];
    if (Pad = 0) OR (Pad > Length(Wire) - P) then
      Exit;
  end;
  Packet.Marker:=(Wire[1] AND $80) <> 0;
  Packet.PayloadType:=Wire[1] AND 127;
  Packet.Sequence:=RtpRead16(Wire, 2);
  Packet.Timestamp:=RtpRead32(Wire, 4);
  Packet.SSRC:=RtpRead32(Wire, 8);
  SetLength(Packet.CSRC, Count);
  for I:=0 to Count - 1 do
    Packet.CSRC[I]:=RtpRead32(Wire, 12 + I * 4);
  Packet.HasExtension:=Ext;
  if Ext then
  begin
    Packet.ExtensionProfile:=RtpRead16(Wire, P - ExtSize - 4);
    Packet.Extension:=Copy(Wire, P - ExtSize, ExtSize);
  end;
  Packet.Padding:=Pad;
  Packet.Payload:=Copy(Wire, P, Length(Wire) - P - Pad);
  Result:=True;
end;

end.
