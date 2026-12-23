unit TRTMP.RTSP.Auth;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

type
  TRtspAuth = record
  private
    FRealm, FNonce, FOpaque, FCNonce: string;
    FCount: Integer;
    FBasic: Boolean;
  public
    procedure Challenge(const Value: string; VerifiedTLS: Boolean);
    function Authorization(const UserName, Password, Method, URI: string): string;
  end;

implementation

uses
  {$IFDEF FPC}Dynlibs, Base64,{$ELSE}System.Hash, System.NetEncoding,{$ENDIF}
  SysUtils, TRTMP.Core.Random, TRTMP.RTSP.Protocol;

procedure Require(OK: Boolean);
begin
  if NOT OK then
    raise ERtsp.Create('Unsupported RTSP authentication');
end;

function Quoted(const Text: string): string;
var
  I: Integer;
begin
  for I:=1 to Length(Text) do
    Require((Ord(Text[I]) >= 32) AND (Ord(Text[I]) <= 126) AND NOT CharInSet(Text[I], ['"', '\']));
  Result:='"' + Text + '"';
end;

function Hash(const S: string): string;
{$IFDEF FPC}
type
  TSHA256 = function(Data: Pointer; Size: NativeUInt; Digest: Pointer): Pointer; cdecl;
var
  Handle: TLibHandle;
  SHA: TSHA256;
  Digest: array[0..31] of Byte;
  I: Integer;
begin
  Handle:=LoadLibrary('libcrypto.so.3');
  Require(Handle <> NilHandle);
  try
    SHA:=TSHA256(GetProcedureAddress(Handle, 'SHA256'));
    Require(Assigned(SHA));
    Require(SHA(PAnsiChar(S), Length(S), @Digest[0]) <> nil);
    Result:='';
    for I:=0 to High(Digest) do
      Result:=Result + IntToHex(Digest[I], 2);
    Result:=LowerCase(Result);
  finally
    UnloadLibrary(Handle);
  end;
{$ELSE}
begin
  Result:=LowerCase(THashSHA2.GetHashString(S));
{$ENDIF}
end;

procedure TRtspAuth.Challenge(const Value: string; VerifiedTLS: Boolean);
var
  S, Name, V, Algorithm, Qop, Scheme: string;
  Seen: TRtspMessage;
  P, I: Integer;
begin
  Self:=Default(TRtspAuth);
  S:=Trim(Value);
  Scheme:=RtspTake(S, ' ');
  if SameText(Scheme, 'Basic') then
  begin
    Require(VerifiedTLS);
    FBasic:=True;
    Exit;
  end;
  Require(SameText(Scheme, 'Digest'));
  Seen:=Default(TRtspMessage);
  while S <> '' do
  begin
    Name:=LowerCase(RtspTake(S, '='));
    Require(S <> '');
    if S[1] = '"' then
    begin
      Delete(S, 1, 1);
      P:=Pos('"', S);
      Require(P > 0);
      V:=Copy(S, 1, P - 1);
      Delete(S, 1, P);
      S:=TrimLeft(S);
      Require((S = '') OR (S[1] = ','));
      Delete(S, 1, 1);
      S:=TrimLeft(S);
    end else
      V:=RtspTake(S, ',');
    Seen.Add(Name, V);
  end;
  Algorithm:=Seen.Header('algorithm');
  Qop:=Seen.Header('qop');
  FRealm:=Seen.Header('realm');
  FNonce:=Seen.Header('nonce');
  FOpaque:=Seen.Header('opaque');
  Require(SameText(Algorithm, 'SHA-256') AND SameText(Qop, 'auth') AND
    (FNonce <> '') AND (FRealm <> '') AND (Seen.Header('userhash') = ''));
  for I:=1 to 4 do
    FCNonce:=FCNonce + IntToHex(Int64(MediaRandom), 8);
end;

function TRtspAuth.Authorization(const UserName, Password, Method, URI: string): string;
var
  Credentials, NC, Response: string;
begin
  Result:='';
  if NOT FBasic AND (FNonce = '') then
    Exit;
  Require((UserName <> '') AND (Pos(':', UserName) = 0));
  Credentials:=UserName + ':' + Password;
  Require(Length(Credentials) <= 1024);
  Quoted(Credentials);
  if FBasic then
  begin
    {$IFDEF FPC}
    Result:='Basic ' + EncodeStringBase64(Credentials);
    {$ELSE}
    Result:='Basic ' + TNetEncoding.Base64.EncodeBytesToString(TEncoding.ASCII.GetBytes(Credentials));
    Result:=StringReplace(Result, #13#10, '', [rfReplaceAll]);
    {$ENDIF}
    Exit;
  end;
  Require(FCount < MaxInt);
  Inc(FCount);
  NC:=LowerCase(IntToHex(FCount, 8));
  Response:=Hash(Hash(UserName + ':' + FRealm + ':' + Password) + ':' + FNonce + ':' +
    NC + ':' + FCNonce + ':auth:' + Hash(Method + ':' + URI));
  Result:='Digest username=' + Quoted(UserName) + ', realm=' + Quoted(FRealm) +
    ', nonce=' + Quoted(FNonce) + ', uri=' + Quoted(URI) + ', algorithm=SHA-256, qop=auth, nc=' +
    NC + ', cnonce=' + Quoted(FCNonce) + ', response=' + Quoted(Response);
  if FOpaque <> '' then
    Result:=Result + ', opaque=' + Quoted(FOpaque);
end;

end.
