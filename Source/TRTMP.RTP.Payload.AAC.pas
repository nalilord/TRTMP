unit TRTMP.RTP.Payload.AAC;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media, TRTMP.RTP.Packet;

// RFC 3640 AAC-hbr, 13/3/3 AU headers, AAC-LC with 1024 samples per AU.
// No interleaving, auxiliary data or fragmented access units.
function AacHbrTrack(const Track: TMediaTrack): Boolean;
function AacHbrEncode(const UnitData: IMediaPayload; Budget: Integer): TBytes;
function AacHbrDecode(const Payload: TBytes; out Units: TRtpPayloads): Boolean;

implementation

function AacHbrTrack(const Track: TMediaTrack): Boolean;
const
  Rates: array[0..12] of Integer = (96000, 88200, 64000, 48000, 44100, 32000, 24000,
    22050, 16000, 12000, 11025, 8000, 7350);
var
  B: TBytes;
  Index: Integer;
begin
  Result:=False;
  if NOT Track.Valid OR (Track.Codec <> mcAAC) OR (Track.Config.Size < 2) OR
    (Track.Config.Size > 64) then
    Exit;
  B:=Track.Config.Bytes;
  Index:=((B[0] AND 7) SHL 1) OR (B[1] SHR 7);
  Result:=(B[0] SHR 3 = 2) AND (Index <= High(Rates)) AND (Track.ClockRate = Rates[Index]) AND
    (((B[1] SHR 3) AND 15) = Track.Channels) AND ((B[1] AND 7) = 0);
end;

function AacHbrEncode(const UnitData: IMediaPayload; Budget: Integer): TBytes;
var
  N: Integer;
begin
  Result:=nil;
  if UnitData = nil then
    Exit;
  N:=UnitData.Size;
  if (N < 1) OR (N > 8191) OR (N + 4 > Budget) then
    Exit;
  SetLength(Result, N + 4);
  Result[0]:=0;
  Result[1]:=16;
  Result[2]:=N SHR 5;
  Result[3]:=(N AND 31) SHL 3;
  UnitData.CopyTo(0, N, Result[4]);
end;

function AacHbrDecode(const Payload: TBytes; out Units: TRtpPayloads): Boolean;
var
  Sizes: array[0..63] of Integer;
  Count, I, P, Total: Integer;
begin
  Units:=nil;
  Result:=False;
  if (Length(Payload) < 5) OR (Length(Payload) > 65535) then
    Exit;
  Count:=Integer(Payload[0]) * 256 + Payload[1];
  if (Count = 0) OR (Count MOD 16 <> 0) OR (Count > Length(Sizes) * 16) then
    Exit;
  Count:=Count DIV 16;
  P:=2 + Count * 2;
  if P >= Length(Payload) then
    Exit;
  Total:=P;
  for I:=0 to Count - 1 do
  begin
    Sizes[I]:=Integer(Payload[2 + 2 * I]) * 32 + (Payload[3 + 2 * I] SHR 3);
    if (Sizes[I] = 0) OR ((Payload[3 + 2 * I] AND 7) <> 0) then
      Exit;
    Inc(Total, Sizes[I]);
  end;
  if Total <> Length(Payload) then
    Exit;
  SetLength(Units, Count);
  for I:=0 to Count - 1 do
  begin
    Units[I]:=Copy(Payload, P, Sizes[I]);
    Inc(P, Sizes[I]);
  end;
  Result:=True;
end;

end.
