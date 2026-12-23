unit TRTMP.WebRTC.Ice;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, Classes, TRTMP.WebRTC.Provider;

const
  IceFragmentType = 'application/trickle-ice-sdpfrag';

type
  TWebRtcIceGeneration = class
  private
    FMid, FMedia, FGroup, FUfrag, FPassword: string;
    FSeen: TStringList;
    FSDP, FOptions: string;
    function Parse(const Peer: IWebRtcPeer; const Body: string; Restart: Boolean;
      out Description: string): Integer;
  public
    constructor Create(const SDP: string);
    destructor Destroy; override;
    function Apply(const Peer: IWebRtcPeer; const Fragment: string): Integer;
    function RestartSDP(const Body: string; out Description: string): Integer;
    class function RestartBody(const SDP: string): string; static;
    function Fragment(const SDP: string): string;
  end;

implementation

function Starts(const S, Prefix: string): Boolean;
begin
  Result:=Copy(S, 1, Length(Prefix)) = Prefix;
end;

function First(const S: string): string;
begin
  Result:=Copy(S, 1, Pos(' ', S + ' ') - 1);
end;

constructor TWebRtcIceGeneration.Create(const SDP: string);
var
  Lines: TStringList;
  I: Integer;
  L: string;
  InBundle: Boolean;
begin
  inherited Create;
  FSDP:=SDP;
  FSeen:=TStringList.Create;
  FSeen.CaseSensitive:=True;
  Lines:=TStringList.Create;
  try
    Lines.Text:=SDP;
    InBundle:=True;
    for I:=0 to Lines.Count - 1 do
    begin
      L:=Lines[I];
      if Starts(L, 'a=group:BUNDLE ') then
      begin
        FGroup:=L;
        FMid:=First(Copy(L, 16, MaxInt));
      end else if Starts(L, 'm=') then
      begin
        if FMedia = '' then
          FMedia:=L
        else
          InBundle:=False;
      end else if Starts(L, 'a=candidate:') then
        FSeen.Add(L)
      else if InBundle then
      begin
        if Starts(L, 'a=mid:') AND (Copy(L, 7, MaxInt) <> FMid) then
          raise EWebRtc.Create('Expected bundle tag first');
        if Starts(L, 'a=ice-ufrag:') then
          FUfrag:=L
        else if Starts(L, 'a=ice-pwd:') then
          FPassword:=L
        else if Starts(L, 'a=ice-options:') OR Starts(L, 'a=ice-pacing:') OR (L = 'a=ice-lite') then
          FOptions:=FOptions + L + #13#10;
      end;
    end;
    if (FMid = '') OR (FMedia = '') OR (Length(FUfrag) <= 12) OR (Length(FPassword) <= 10) OR
      (FSeen.Count > 64) then
      raise EWebRtc.Create('Invalid ICE generation');
  finally
    Lines.Free;
  end;
end;

destructor TWebRtcIceGeneration.Destroy;
begin
  FSeen.Free;
  inherited Destroy;
end;

function TWebRtcIceGeneration.Fragment(const SDP: string): string;
var
  Complete: TWebRtcIceGeneration;
  I: Integer;
begin
  Complete:=TWebRtcIceGeneration.Create(SDP);
  try
    if (Complete.FMid <> FMid) OR (Complete.FUfrag <> FUfrag) OR (Complete.FPassword <> FPassword) then
      raise EWebRtc.Create('Local ICE generation changed');
    Result:=FGroup + #13#10 + FMedia + #13#10'a=mid:' + FMid + #13#10 +
      FUfrag + #13#10 + FPassword + #13#10;
    for I:=0 to Complete.FSeen.Count - 1 do
      if FSeen.IndexOf(Complete.FSeen[I]) < 0 then
        Result:=Result + Complete.FSeen[I] + #13#10;
    Result:=Result + 'a=end-of-candidates'#13#10;
  finally
    Complete.Free;
  end;
end;

function TWebRtcIceGeneration.Apply(const Peer: IWebRtcPeer; const Fragment: string): Integer;
var
  Ignored: string;
begin
  Result:=Parse(Peer, Fragment, False, Ignored);
end;

function TWebRtcIceGeneration.RestartSDP(const Body: string; out Description: string): Integer;
begin
  Result:=Parse(nil, Body, True, Description);
end;

class function TWebRtcIceGeneration.RestartBody(const SDP: string): string;
var
  Ice: TWebRtcIceGeneration;
  I: Integer;
begin
  Ice:=TWebRtcIceGeneration.Create(SDP);
  try
    Result:=Ice.FGroup + #13#10 + Ice.FOptions + Ice.FUfrag + #13#10 + Ice.FPassword + #13#10 +
      Ice.FMedia + #13#10'a=mid:' + Ice.FMid + #13#10;
    for I:=0 to Ice.FSeen.Count - 1 do
      if Ice.FSeen.IndexOf(Ice.FSeen[I]) = I then
        Result:=Result + Ice.FSeen[I] + #13#10;
    Result:=Result + 'a=end-of-candidates'#13#10;
  finally
    Ice.Free;
  end;
end;

function ValidCredential(const Line: string; PrefixLength, Minimum: Integer): Boolean;
var
  I: Integer;
begin
  Result:=False;
  if (Length(Line) < PrefixLength + Minimum) OR (Length(Line) > PrefixLength + 256) then
    Exit;
  for I:=PrefixLength + 1 to Length(Line) do
    if NOT CharInSet(Line[I], ['A'..'Z', 'a'..'z', '0'..'9', '+', '/']) then
      Exit;
  Result:=True;
end;

function TWebRtcIceGeneration.Parse(const Peer: IWebRtcPeer; const Body: string; Restart: Boolean;
  out Description: string): Integer;
var
  Lines, Pending, Words: TStringList;
  I, Candidates: Integer;
  L, Ufrag, Password, Options: string;
  Media, Mid, Finished: Boolean;
begin
  Result:=400;
  Description:='';
  Options:='';
  if Length(Body) > 65535 then
    Exit(413);
  if (Body = '') OR (Pos(#0, Body) > 0) then
    Exit;
  Lines:=TStringList.Create;
  Pending:=TStringList.Create;
  Words:=TStringList.Create;
  try
    Pending.CaseSensitive:=True;
    Words.StrictDelimiter:=True;
    Words.Delimiter:=' ';
    Words.QuoteChar:=#0;
    Lines.Text:=Body;
    if Lines.Count > 80 then
      Exit;
    Ufrag:='';
    Password:='';
    Media:=False;
    Mid:=False;
    Finished:=False;
    Candidates:=0;
    for I:=0 to Lines.Count - 1 do
    begin
      L:=Lines[I];
      if (Length(L) > 2048) OR Finished then
        Exit;
      if Starts(L, 'a=group:BUNDLE ') AND NOT Media then
      begin
        if L <> FGroup then
          Exit;
      end else if Starts(L, 'm=') AND NOT Media then
      begin
        if First(L) <> First(FMedia) then
          Exit;
        Media:=True;
      end else if Starts(L, 'a=mid:') AND Media AND NOT Mid then
      begin
        if L <> 'a=mid:' + FMid then
          Exit;
        Mid:=True;
      end else if Starts(L, 'a=ice-ufrag:') AND (Ufrag = '') then
        Ufrag:=L
      else if Starts(L, 'a=ice-pwd:') AND (Password = '') then
        Password:=L
      else if (Starts(L, 'a=ice-options:') OR Starts(L, 'a=ice-pacing:') OR (L = 'a=ice-lite')) then
        Options:=Options + L + #13#10
      else if (L = 'a=end-of-candidates') AND Mid then
        Finished:=True
      else if Starts(L, 'a=candidate:') AND Mid then
      begin
        Inc(Candidates);
        if Candidates > 64 then
          Exit(413);
        Words.DelimitedText:=L;
        if (Words.Count < 8) OR (Words[6] <> 'typ') OR (Words[4] = '') OR
          (StrToIntDef(Words[5], 0) < 1) OR (StrToIntDef(Words[5], 0) > 65535) then
          Exit;
        if (Words[1] = '1') AND SameText(Words[2], 'udp') AND
          (Restart OR (FSeen.IndexOf(L) < 0)) AND (Pending.IndexOf(L) < 0) then
          Pending.Add(L);
      end else
        Exit;
    end;
    if NOT Mid OR ((Candidates = 0) AND NOT Finished) OR (Ufrag = '') OR (Password = '') then
      Exit;
    if Restart then
    begin
      if (Ufrag = FUfrag) OR (Password = FPassword) OR (Options <> FOptions) then
        Exit(422);
      if NOT ValidCredential(Ufrag, 12, 4) OR NOT ValidCredential(Password, 10, 22) then
        Exit;
      // Preserve every negotiated media attribute. Only the bundle tag gets candidates.
      Lines.Text:=FSDP;
      for I:=Lines.Count - 1 downto 0 do
      begin
        L:=Lines[I];
        if Starts(L, 'a=candidate:') OR (L = 'a=end-of-candidates') then
          Lines.Delete(I)
        else if Starts(L, 'a=ice-ufrag:') then
          Lines[I]:=Ufrag
        else if Starts(L, 'a=ice-pwd:') then
          Lines[I]:=Password;
      end;
      Lines.LineBreak:=#13#10;
      Pending.LineBreak:=#13#10;
      if Finished then
        Pending.Add('a=end-of-candidates');
      I:=Lines.IndexOf('a=mid:' + FMid);
      if I < 0 then
        Exit;
      Lines.Insert(I + 1, TrimRight(Pending.Text));
      Description:=Lines.Text;
      if Length(Description) > 65535 then
        Exit(413);
      Exit(200);
    end;
    if (Ufrag <> FUfrag) OR (Password <> FPassword) OR ((Options <> '') AND (Options <> FOptions)) then
      Exit(422);
    if FSeen.Count + Pending.Count > 64 then
      Exit(413);
    for I:=0 to Pending.Count - 1 do
    begin
      FSeen.Add(Pending[I]);
      try
        Peer.AddCandidate(FMid, Copy(Pending[I], 3, MaxInt));
      except
        on E: EWebRtc do
          Continue;
      end;
    end;
    Result:=204;
  finally
    Words.Free;
    Pending.Free;
    Lines.Free;
  end;
end;

end.
