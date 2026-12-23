unit TRTMP.RTP.Payload.Opus;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils;

// RFC 6716 section 3. Returns zero for invalid packet framing.
function OpusPacketSamples(const Payload: TBytes): Integer;

implementation

function OpusPacketSamples(const Payload: TBytes): Integer;
const
  SilkSamples: array[0..3] of Integer = (480, 960, 1920, 2880);
var
  Config, Samples, Frames, P, Limit, N, I, Used: Integer;
  VBR: Boolean;
begin
  Result:=0;
  if (Length(Payload) = 0) OR (Length(Payload) > 65535) then
    Exit;
  Config:=Payload[0] SHR 3;
  if Config < 12 then
    Samples:=SilkSamples[Config AND 3]
  else if Config < 16 then
    Samples:=480 SHL (Config AND 1)
  else
    Samples:=120 SHL (Config AND 3);
  P:=1;
  Limit:=Length(Payload);
  VBR:=False;
  case Payload[0] AND 3 of
    0: Frames:=1;
    1: Frames:=2;
    2:
      begin
        Frames:=2;
        VBR:=True;
      end;
    else
      begin
        if Limit < 2 then
          Exit;
        Frames:=Payload[1] AND $3F;
        VBR:=(Payload[1] AND $80) <> 0;
        Inc(P);
        if (Payload[1] AND $40) <> 0 then
          repeat
            if P >= Limit then
              Exit;
            N:=Payload[P];
            Inc(P);
            Dec(Limit, N - Ord(N = 255));
          until N <> 255;
      end;
  end;
  if (Frames = 0) OR (Samples * Frames > 5760) OR (P > Limit) then
    Exit;
  if VBR then
  begin
    Used:=0;
    for I:=1 to Frames - 1 do
    begin
      if P >= Limit then
        Exit;
      N:=Payload[P];
      Inc(P);
      if N >= 252 then
      begin
        if P >= Limit then
          Exit;
        Inc(N, 4 * Integer(Payload[P]));
        Inc(P);
      end;
      Inc(Used, N);
      if Used > Limit - P then
        Exit;
    end;
    if Limit - P - Used > 1275 then
      Exit;
  end else
  if ((Limit - P) MOD Frames <> 0) OR ((Limit - P) DIV Frames > 1275) then
    Exit;
  Result:=Frames * Samples;
end;

end.
