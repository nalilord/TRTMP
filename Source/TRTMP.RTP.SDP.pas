unit TRTMP.RTP.SDP;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media, TRTMP.RTP.Datagram;

type
  TRtpDescription = record
    Track: TMediaTrack;
    PayloadType: Byte;
    Endpoints: TRtpEndpoints;
    Feedback: Boolean;
    Parameters, Control: string;
  end;
  TRtpDescriptions = array of TRtpDescription;

function ParseRtpSDP(const Text: string; out Tracks: TRtpDescriptions; RTSP: Boolean = False): Boolean;
function WriteRtpSDP(const Tracks: TRtpDescriptions; RTSP: Boolean = False): string;

implementation

uses
  {$IFDEF FPC}Base64,{$ELSE}System.NetEncoding,{$ENDIF}
  Classes, TRTMP.Core.Bytes, TRTMP.RTP.Payload.AAC, TRTMP.RTP.Payload.H264, TRTMP.Transport.Datagram.Native;

function Take(var S: string; Delimiter: Char = ' '): string;
var
  P: Integer;
begin
  P:=Pos(Delimiter, S);
  if P = 0 then
    P:=Length(S) + 1;
  Result:=Trim(Copy(S, 1, P - 1));
  Delete(S, 1, P);
  S:=TrimLeft(S);
end;

function Decimal(const S: string; Max: Integer): Integer;
var
  I: Integer;
begin
  Result:=-1;
  if (Length(S) = 0) OR (Length(S) > 6) then
    Exit;
  for I:=1 to Length(S) do
    if NOT CharInSet(S[I], ['0'..'9']) then
      Exit;
  Result:=StrToIntDef(S, -1);
  if Result > Max then
    Result:=-1;
end;

function Connection(const S: string; out Address: string): Boolean;
var
  V6: Boolean;
begin
  Result:=NumericAddress(Copy(S, 8, MaxInt), Address, V6) AND
    (((Copy(S, 1, 7) = 'IN IP4 ') AND NOT V6) OR ((Copy(S, 1, 7) = 'IN IP6 ') AND V6));
  if NOT Result then
    Exit;
  if V6 then
    Result:=(LowerCase(Copy(Address, 1, 2)) <> 'ff') AND (Pos('.', Address) = 0)
  else
    Result:=StrToIntDef(Copy(Address, 1, Pos('.', Address) - 1), 255) < 224;
end;

function HexBytes(const S: string): TBytes;
var
  I, A, B: Integer;
begin
  Result:=nil;
  if Odd(Length(S)) OR (Length(S) > 128) then
    Exit;
  SetLength(Result, Length(S) DIV 2);
  for I:=0 to High(Result) do
  begin
    A:=Pos(UpCase(S[2 * I + 1]), '0123456789ABCDEF') - 1;
    B:=Pos(UpCase(S[2 * I + 2]), '0123456789ABCDEF') - 1;
    if (A < 0) OR (B < 0) then
      Exit(nil);
    Result[I]:=A * 16 + B;
  end;
end;

function Encode64(const B: TBytes): string;
{$IFDEF FPC}
var
  S: AnsiString;
begin
  SetString(S, PAnsiChar(@B[0]), Length(B));
  Result:=EncodeStringBase64(S);
{$ELSE}
begin
  Result:=TNetEncoding.Base64.EncodeBytesToString(B);
  Result:=StringReplace(Result, #13#10, '', [rfReplaceAll]);
{$ENDIF}
end;

function Decode64(const Text: string): TBytes;
{$IFDEF FPC}
var
  S: AnsiString;
begin
  S:=DecodeStringBase64(Text);
  Result:=nil;
  SetLength(Result, Length(S));
  if S <> '' then
    Move(S[1], Result[0], Length(S));
{$ELSE}
begin
  Result:=TNetEncoding.Base64.DecodeStringToBytes(Text);
{$ENDIF}
end;

function VideoConfig(S: string): IMediaPayload;
var
  SPS, PPS: TBytes;
  W: TRtmpByteWriter;
begin
  Result:=nil;
  try
    SPS:=Decode64(Take(S, ','));
    PPS:=Decode64(S);
  except
    Exit;
  end;
  if (Length(SPS) < 4) OR (Length(PPS) < 2) OR ((SPS[0] AND 31) <> 7) OR
    ((PPS[0] AND 31) <> 8) then
    Exit;
  W:=TRtmpByteWriter.Create;
  try
    W.WriteUInt8(1);
    W.WriteBytesRange(SPS, 1, 3);
    W.WriteUInt8(255);
    W.WriteUInt8(225);
    W.WriteUInt16BE(Length(SPS));
    W.WriteBytes(SPS);
    W.WriteUInt8(1);
    W.WriteUInt16BE(Length(PPS));
    W.WriteBytes(PPS);
    Result:=MediaPayload(W.ToBytes);
  finally
    W.Free;
  end;
end;

function VideoParameters(const Track: TMediaTrack): string;
var
  Headers: IMediaPayload;
  P: TMediaRange;
  B: TBytes;
  I: Integer;
begin
  Result:='packetization-mode=1';
  if Track.Config = nil then
    Exit;
  B:=Track.Config.Bytes;
  Headers:=H264ParameterSets(B);
  if (Headers = nil) OR (Headers.PartCount <> 2) then
    raise EArgumentException.Create('Expected one SPS and PPS');
  Result:=Result + ';profile-level-id=' + IntToHex(B[1], 2) + IntToHex(B[2], 2) +
    IntToHex(B[3], 2) + ';sprop-parameter-sets=';
  B:=Headers.Bytes;
  for I:=0 to 1 do
  begin
    P:=Headers.Part(I);
    if I > 0 then
      Result:=Result + ',';
    Result:=Result + Encode64(Copy(B, P.Offset, P.Size));
  end;
end;

function BindCodec(var D: TRtpDescription; Map: string): Boolean;
var
  Params: TStringList;
  S, K, V, Codec: string;
  B: TBytes;
begin
  Result:=False;
  Params:=TStringList.Create;
  try
    S:=D.Parameters;
    while S <> '' do
    begin
      V:=Take(S, ';');
      K:=Take(V, '=');
      if (K = '') OR (V = '') OR (Params.IndexOfName(K) >= 0) then
        Exit;
      Params.Values[K]:=V;
    end;
    D.Track.Revision:=1;
    if D.Track.Kind = mkVideo then
    begin
      D.Track.Codec:=mcH264;
      D.Track.ClockRate:=90000;
      if Params.IndexOfName('sprop-parameter-sets') >= 0 then
      begin
        D.Track.Config:=VideoConfig(Params.Values['sprop-parameter-sets']);
        if D.Track.Config = nil then
          Exit;
      end;
      Exit(SameText(Map, 'H264/90000') AND (Params.Values['packetization-mode'] = '1'));
    end;
    Codec:=Take(Map, '/');
    D.Track.ClockRate:=Decimal(Take(Map, '/'), 96000);
    D.Track.Channels:=Decimal(Map, 2);
    if SameText(Codec, 'opus') then
    begin
      if (D.Track.ClockRate <> 48000) OR (D.Track.Channels <> 2) then
        Exit;
      D.Track.Codec:=mcOpus;
      B:=RtmpStringToUtf8Bytes('OpusHead');
      SetLength(B, 19);
      B[8]:=1;
      B[9]:=2;
      B[12]:=$80;
      B[13]:=$BB;
      D.Track.Config:=MediaPayload(B);
      Exit(True);
    end;
    if NOT SameText(Codec, 'MPEG4-GENERIC') OR NOT SameText(Params.Values['mode'], 'AAC-hbr') OR
      (Params.Values['sizelength'] <> '13') OR (Params.Values['indexlength'] <> '3') OR
      (Params.Values['indexdeltalength'] <> '3') OR
      ((Params.IndexOfName('constantduration') >= 0) AND (Params.Values['constantduration'] <> '1024')) OR
      (Params.IndexOfName('ctsdeltalength') >= 0) OR (Params.IndexOfName('dtsdeltalength') >= 0) OR
      (Params.IndexOfName('auxiliarydatasizelength') >= 0) OR (Params.IndexOfName('maxdisplacement') >= 0) then
      Exit;
    B:=HexBytes(Params.Values['config']);
    if Length(B) < 2 then
      Exit;
    D.Track.Codec:=mcAAC;
    D.Track.Config:=MediaPayload(B);
    Result:=AacHbrTrack(D.Track);
  finally
    Params.Free;
  end;
end;

function Media(Lines: TStrings; Start, Last: Integer; const SessionAddress: string;
  RTSP: Boolean; out D: TRtpDescription): Boolean;
var
  S, Name, Map, Address, ControlAddress: string;
  Port, ControlPort, PT, I: Integer;
  Mux, HasConnection: Boolean;
begin
  Result:=False;
  D:=Default(TRtpDescription);
  S:=Copy(Lines[Start], 3, MaxInt);
  Name:=Take(S);
  if Name = 'audio' then
    D.Track.Kind:=mkAudio
  else if Name = 'video' then
    D.Track.Kind:=mkVideo
  else
    Exit;
  Port:=Decimal(Take(S), 65535);
  Name:=Take(S);
  D.Feedback:=Name = 'RTP/AVPF';
  PT:=Decimal(S, 127);
  if (Port < 0) OR ((Port = 0) AND NOT RTSP) OR (PT < 96) OR
    (NOT D.Feedback AND (Name <> 'RTP/AVP')) then
    Exit;
  D.PayloadType:=PT;
  Address:=SessionAddress;
  ControlAddress:='';
  ControlPort:=-1;
  Map:='';
  Mux:=False;
  HasConnection:=False;
  for I:=Start + 1 to Last do
  begin
    S:=Lines[I];
    if Copy(S, 1, 2) = 'c=' then
    begin
      if HasConnection OR NOT Connection(Copy(S, 3, MaxInt), Address) then
        Exit;
      HasConnection:=True;
    end else if S = 'a=rtcp-mux' then
      Mux:=True
    else if Copy(S, 1, 7) = 'a=rtcp:' then
    begin
      if ControlPort >= 0 then
        Exit;
      Delete(S, 1, 7);
      ControlPort:=Decimal(Take(S), 65535);
      if (ControlPort < 1) OR ((S <> '') AND NOT Connection(S, ControlAddress)) then
        Exit;
    end else if Copy(S, 1, 10) = 'a=control:' then
    begin
      if D.Control <> '' then
        Exit;
      D.Control:=Copy(S, 11, MaxInt);
    end else if (Copy(S, 1, 9) = 'a=rtpmap:') OR (Copy(S, 1, 7) = 'a=fmtp:') then
    begin
      Name:=Take(S, ':');
      if (Decimal(Take(S), 127) <> PT) OR (S = '') then
        Exit;
      if Name = 'a=rtpmap' then
      begin
        if Map <> '' then
          Exit;
        Map:=S;
      end else
      begin
        if D.Parameters <> '' then
          Exit;
        D.Parameters:=S;
      end;
    end;
  end;
  if (Address = '') OR NOT BindCodec(D, Map) then
    Exit;
  if ControlAddress = '' then
    ControlAddress:=Address;
  if ControlPort < 0 then
    ControlPort:=Port + Ord(NOT Mux AND (Port <> 0));
  if (ControlPort > 65535) OR ((Port <> 0) AND
    (Mux <> ((ControlPort = Port) AND (ControlAddress = Address)))) then
    Exit;
  D.Endpoints:=TRtpEndpoints.Create(Address, Port, ControlPort, Mux);
  D.Endpoints.Control.Address:=ControlAddress;
  Result:=True;
end;

function ParseRtpSDP(const Text: string; out Tracks: TRtpDescriptions; RTSP: Boolean): Boolean;
var
  Lines: TStringList;
  I, Start, Count: Integer;
  Address, L: string;
  Parsed: TRtpDescriptions;
begin
  Tracks:=nil;
  Result:=False;
  if (Length(Text) > 65535) OR (Pos(#0, Text) > 0) then
    Exit;
  Lines:=TStringList.Create;
  try
    Lines.Text:=Text;
    if (Lines.Count = 0) OR (Lines.Count > 256) OR (Lines[0] <> 'v=0') then
      Exit;
    Start:=-1;
    Address:='';
    Count:=0;
    SetLength(Parsed, 2);
    for I:=1 to Lines.Count do
    begin
      if I = Lines.Count then
        L:='m='
      else
        L:=Lines[I];
      if Length(L) > 4096 then
        Exit;
      if Copy(L, 1, 2) = 'm=' then
      begin
        if Start >= 0 then
        begin
          if (Count >= 2) OR NOT Media(Lines, Start, I - 1, Address, RTSP, Parsed[Count]) then
            Exit;
          Inc(Count);
        end;
        Start:=I;
      end else if (Start < 0) AND (Copy(L, 1, 2) = 'c=') then
      begin
        if (Address <> '') OR NOT Connection(Copy(L, 3, MaxInt), Address) then
          Exit;
      end;
    end;
    if Count = 0 then
      Exit;
    if (Count = 2) AND ((Parsed[0].Track.Kind = Parsed[1].Track.Kind) OR
      ((Parsed[0].Endpoints.Media.Port <> 0) AND
      (Parsed[0].Endpoints.Media.Port = Parsed[1].Endpoints.Media.Port) AND
      (Parsed[0].Endpoints.Media.Address = Parsed[1].Endpoints.Media.Address))) then
      Exit;
    SetLength(Parsed, Count);
    Tracks:=Parsed;
    Result:=True;
  finally
    Lines.Free;
  end;
end;

function AddressText(const Address: string): string;
begin
  if Pos(':', Address) > 0 then
    Result:='IN IP6 ' + Address
  else
    Result:='IN IP4 ' + Address;
end;

function WriteRtpSDP(const Tracks: TRtpDescriptions; RTSP: Boolean): string;
var
  I, J: Integer;
  D: TRtpDescription;
  PT, Map, Params, Name, Profile: string;
  Verify: TRtpDescriptions;
  B: TBytes;
begin
  if (Length(Tracks) < 1) OR (Length(Tracks) > 2) then
    raise EArgumentException.Create('Expected one or two tracks');
  Result:='v=0'#13#10'o=- 0 0 ' + AddressText(Tracks[0].Endpoints.Media.Address) +
    #13#10's=TRTMP'#13#10't=0 0'#13#10;
  if RTSP then
    Result:=Result + 'a=control:*'#13#10;
  for I:=0 to High(Tracks) do
  begin
    D:=Tracks[I];
    PT:=IntToStr(D.PayloadType);
    Name:='audio';
    Params:=D.Parameters;
    case D.Track.Codec of
      mcH264:
        begin
          Name:='video';
          Map:='H264/90000';
          if Params = '' then
            Params:=VideoParameters(D.Track);
        end;
      mcOpus: Map:='opus/48000/2';
      mcAAC:
        begin
          if NOT AacHbrTrack(D.Track) then
            raise EArgumentException.Create('Invalid AAC-hbr track');
          Map:='MPEG4-GENERIC/' + IntToStr(D.Track.ClockRate) + '/' + IntToStr(D.Track.Channels);
          if Params = '' then
          begin
            Params:='mode=AAC-hbr;sizeLength=13;indexLength=3;indexDeltaLength=3;config=';
            B:=D.Track.Config.Bytes;
            for J:=0 to High(B) do
              Params:=Params + IntToHex(B[J], 2);
          end;
        end;
    end;
    Profile:='RTP/AVP';
    if D.Feedback then
      Profile:='RTP/AVPF';
    if (Pos(#13, Params + D.Control + D.Endpoints.Media.Address + D.Endpoints.Control.Address) > 0) OR
      (Pos(#10, Params + D.Control + D.Endpoints.Media.Address + D.Endpoints.Control.Address) > 0) then
      raise EArgumentException.Create('Invalid SDP field');
    Result:=Result + 'm=' + Name + ' ' + IntToStr(D.Endpoints.Media.Port) + ' ' + Profile + ' ' + PT +
      #13#10'c=' + AddressText(D.Endpoints.Media.Address) + #13#10'a=rtpmap:' + PT + ' ' + Map + #13#10;
    if Params <> '' then
      Result:=Result + 'a=fmtp:' + PT + ' ' + Params + #13#10;
    if D.Endpoints.Mux then
      Result:=Result + 'a=rtcp-mux'#13#10
    else if D.Endpoints.Control.Port > 0 then
      Result:=Result + 'a=rtcp:' + IntToStr(D.Endpoints.Control.Port) + ' ' +
        AddressText(D.Endpoints.Control.Address) + #13#10;
    if D.Control <> '' then
      Result:=Result + 'a=control:' + D.Control + #13#10;
  end;
  if NOT ParseRtpSDP(Result, Verify, RTSP) then
    raise EArgumentException.Create('Invalid RTP description');
end;

end.
