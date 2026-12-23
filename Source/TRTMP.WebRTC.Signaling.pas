unit TRTMP.WebRTC.Signaling;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media;

type
  TWebRtcBinding = record
    Enabled, Pli, Nack: Boolean;
    Mid, Profile: string;
    PT: Byte;
  end;
  TWebRtcBindings = array[TMediaKind] of TWebRtcBinding;

// Streaming profile only. The provider handles JSEP and ICE state.
function ParseWebRtcOffer(const SDP: string; Publish: Boolean; out Tracks: TWebRtcBindings): Boolean;
function ParseWebRtcAnswer(const SDP: string; Publish: Boolean; out Tracks: TWebRtcBindings): Boolean;
function LocalMedia(Kind: TMediaKind; const Track: TWebRtcBinding; Sending: Boolean;
  SSRC: UInt32; const CName: string): string;
function WebRtcRandom: UInt32;
function WebRtcToken: string;

implementation

uses
  Classes, TRTMP.Core.Random;

function WebRtcRandom: UInt32;
begin
  Result:=MediaRandom;
end;

function WebRtcToken: string;
var
  I: Integer;
begin
  Result:='';
  for I:=1 to 4 do
    Result:=Result + IntToHex(Int64(WebRtcRandom), 8);
end;

function Starts(const S, Prefix: string): Boolean;
begin
  Result:=Copy(S, 1, Length(Prefix)) = Prefix;
end;

function WordAt(var S: string): string;
var
  P: Integer;
begin
  P:=Pos(' ', S);
  if P = 0 then
    P:=Length(S) + 1;
  Result:=Copy(S, 1, P - 1);
  Delete(S, 1, P);
  S:=TrimLeft(S);
end;

function Parameter(const Line, Key: string): string;
var
  P: Integer;
  S: string;
begin
  S:=';' + StringReplace(LowerCase(Line), ' ', '', [rfReplaceAll]) + ';';
  P:=Pos(';' + Key + '=', S);
  if P = 0 then
    Exit('');
  Delete(S, 1, P + Length(Key) + 1);
  Result:=Copy(S, 1, Pos(';', S) - 1);
end;

function ParseSection(Lines: TStrings; Start, Last: Integer; Publish, Answer: Boolean;
  var Tracks: TWebRtcBindings): Boolean;
var
  Maps, Parameters: array[0..127] of string;
  Included, Pli, Nack: set of Byte;
  Kind: TMediaKind;
  Binding: TWebRtcBinding;
  L, Name, Mid, Profile: string;
  I, PT, Port: Integer;
  Mux, Only, Direction, BundleOnly: Boolean;
begin
  Result:=False;
  Included:=[];
  Pli:=[];
  Nack:=[];
  L:=Copy(Lines[Start], 3, MaxInt);
  Name:=WordAt(L);
  if Name = 'audio' then
    Kind:=mkAudio
  else if Name = 'video' then
    Kind:=mkVideo
  else
    Exit;
  if Tracks[Kind].Enabled then
    Exit;
  Port:=StrToIntDef(WordAt(L), -1);
  if (Port < 0) OR (Port > 65535) OR (Answer AND (Port = 0)) then
    Exit;
  if WordAt(L) <> 'UDP/TLS/RTP/SAVPF' then
    Exit;
  while L <> '' do
  begin
    PT:=StrToIntDef(WordAt(L), -1);
    if (PT < 0) OR (PT > 127) then
      Exit;
    Include(Included, PT);
  end;
  Mid:='';
  Mux:=False;
  BundleOnly:=False;
  Only:=False;
  Direction:=False;
  for I:=Start + 1 to Last do
  begin
    L:=Lines[I];
    if Starts(L, 'a=mid:') then
    begin
      if Mid <> '' then
        Exit;
      Mid:=Copy(L, 7, MaxInt);
    end else if L = 'a=rtcp-mux' then
      Mux:=True
    else if L = 'a=rtcp-mux-only' then
      Only:=True
    else if L = 'a=bundle-only' then
      BundleOnly:=True
    else if (L = 'a=sendonly') OR (L = 'a=recvonly') OR (L = 'a=sendrecv') OR (L = 'a=inactive') then
    begin
      if Direction OR (L = 'a=inactive') OR (Answer AND (L = 'a=sendrecv')) OR
        (Publish AND (L = 'a=recvonly')) OR
        (NOT Publish AND (L = 'a=sendonly')) then
        Exit;
      Direction:=True;
    end else if Starts(L, 'a=rtpmap:') OR Starts(L, 'a=fmtp:') OR Starts(L, 'a=rtcp-fb:') then
    begin
      Name:=Copy(L, 1, Pos(':', L));
      Delete(L, 1, Length(Name));
      PT:=StrToIntDef(WordAt(L), -1);
      if (PT < 0) OR (PT > 127) then
        Continue;
      if Name = 'a=rtpmap:' then
        Maps[PT]:=LowerCase(L)
      else if Name = 'a=fmtp:' then
        Parameters[PT]:=L
      else if L = 'nack pli' then
        Include(Pli, PT)
      else if L = 'nack' then
        Include(Nack, PT);
    end;
  end;
  if (Port = 0) AND NOT BundleOnly then
    Exit;
  if NOT Mux OR (NOT Answer AND NOT Only) OR NOT Direction OR (Mid = '') OR (Length(Mid) > 16) then
    Exit;
  for I:=1 to Length(Mid) do
    if NOT CharInSet(Mid[I], ['A'..'Z', 'a'..'z', '0'..'9', '_', '-']) then
      Exit;
  for PT:=96 to 127 do
    if PT IN Included then
    begin
      Binding:=Default(TWebRtcBinding);
      if Kind = mkAudio then
      begin
        if Maps[PT] <> 'opus/48000/2' then
          Continue;
      end else
      begin
        if (Maps[PT] <> 'h264/90000') OR (Parameter(Parameters[PT], 'packetization-mode') <> '1') then
          Continue;
        Profile:=Parameter(Parameters[PT], 'profile-level-id');
        if (Profile <> '42e01f') AND (Profile <> '42c01f') then
          Continue;
        Binding.Profile:=Profile;
      end;
      Binding.Enabled:=True;
      Binding.Mid:=Mid;
      Binding.PT:=PT;
      Binding.Pli:=PT IN Pli;
      Binding.Nack:=PT IN Nack;
      Tracks[Kind]:=Binding;
      Exit(True);
    end;
end;

function ParseDescription(const SDP: string; Publish, Answer: Boolean; out Tracks: TWebRtcBindings): Boolean;
var
  Lines: TStringList;
  I, Start, Candidates: Integer;
  Bundle, L: string;
  Fingerprint, Ufrag, Password: Boolean;
  Kind: TMediaKind;
begin
  Result:=False;
  Tracks:=Default(TWebRtcBindings);
  if (Length(SDP) > 65535) OR (Pos(#0, SDP) > 0) OR NOT Starts(SDP, 'v=0') then
    Exit;
  Lines:=TStringList.Create;
  try
    Lines.Text:=SDP;
    if (Lines.Count > 768) OR (Lines[0] <> 'v=0') then
      Exit;
    Start:=-1;
    Candidates:=0;
    Bundle:='';
    Fingerprint:=False;
    Ufrag:=False;
    Password:=False;
    for I:=0 to Lines.Count - 1 do
    begin
      L:=Lines[I];
      if Length(L) > 2048 then
        Exit;
      if Starts(L, 'a=group:BUNDLE ') then
        Bundle:=' ' + Copy(L, 16, MaxInt) + ' '
      else if Starts(L, 'a=candidate:') then
        Inc(Candidates)
      else if Starts(L, 'a=fingerprint:sha-256 ') then
        Fingerprint:=True
      else if Starts(L, 'a=ice-ufrag:') then
        Ufrag:=True
      else if Starts(L, 'a=ice-pwd:') then
        Password:=True
      else if Starts(L, 'm=') then
      begin
        if (Start >= 0) AND NOT ParseSection(Lines, Start, I - 1, Publish, Answer, Tracks) then
          Exit;
        Start:=I;
      end;
    end;
    if (Start < 0) OR (Candidates > 64) OR NOT Fingerprint OR NOT Ufrag OR NOT Password OR
      NOT ParseSection(Lines, Start, Lines.Count - 1, Publish, Answer, Tracks) then
      Exit;
    for Kind:=Low(TMediaKind) to High(TMediaKind) do
      if Tracks[Kind].Enabled AND (Pos(' ' + Tracks[Kind].Mid + ' ', Bundle) = 0) then
        Exit;
    if Tracks[mkAudio].Enabled AND Tracks[mkVideo].Enabled AND
      ((Tracks[mkAudio].Mid = Tracks[mkVideo].Mid) OR (Tracks[mkAudio].PT = Tracks[mkVideo].PT)) then
      Exit;
    Result:=True;
  finally
    Lines.Free;
  end;
end;

function ParseWebRtcOffer(const SDP: string; Publish: Boolean; out Tracks: TWebRtcBindings): Boolean;
begin
  Result:=ParseDescription(SDP, Publish, False, Tracks);
end;

function ParseWebRtcAnswer(const SDP: string; Publish: Boolean; out Tracks: TWebRtcBindings): Boolean;
begin
  Result:=ParseDescription(SDP, Publish, True, Tracks);
end;

function LocalMedia(Kind: TMediaKind; const Track: TWebRtcBinding; Sending: Boolean;
  SSRC: UInt32; const CName: string): string;
var
  PT, Codec: string;
begin
  PT:=IntToStr(Track.PT);
  if Kind = mkAudio then
  begin
    Result:='audio';
    Codec:='opus/48000/2';
  end else
  begin
    Result:='video';
    Codec:='H264/90000';
  end;
  Result:=Result + ' 9 UDP/TLS/RTP/SAVPF ' + PT + #13#10'a=mid:' + Track.Mid + #13#10 +
    'a=rtcp-mux-only'#13#10'a=rtpmap:' + PT + ' ' + Codec + #13#10;
  if Kind = mkVideo then
    Result:=Result + 'a=fmtp:' + PT + ' packetization-mode=1;profile-level-id=' + Track.Profile +
      ';level-asymmetry-allowed=1'#13#10;
  if Track.Pli then
    Result:=Result + 'a=rtcp-fb:' + PT + ' nack pli'#13#10;
  if Track.Nack then
    Result:=Result + 'a=rtcp-fb:' + PT + ' nack'#13#10;
  if Sending then
    Result:=Result + 'a=sendonly'#13#10'a=ssrc:' + IntToStr(Int64(SSRC)) + ' cname:' + CName + #13#10
  else
    Result:=Result + 'a=recvonly'#13#10;
end;

end.
