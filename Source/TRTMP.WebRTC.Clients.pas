unit TRTMP.WebRTC.Clients;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Routing, TRTMP.WebRTC.Provider, TRTMP.WebRTC.Signaling,
  TRTMP.WebRTC.PeerConnection;

type
  EWebRtcAuthorization = class(EWebRtc);
  TWebRtcReply = record
    Status: Integer;
    ContentType, Location, Body, ETag: string;
  end;

  // One request only. The adapter verifies TLS, enforces the deadline and
  // caps response bodies at 65535 bytes. Disable automatic redirects.
  IWebRtcHttpClient = interface
    ['{EFDF7932-E52D-4C52-A04A-CC569A20E665}']
    function Exchange(const Method, URL, Bearer, ContentType, Body, IfMatch: string;
      TimeoutMS: Cardinal): TWebRtcReply;
  end;

  TWebRtcClientConfig = record
    URL, Bearer: string;
    Audio, Video, RelayOnly, Trickle: Boolean;
    Servers: TWebRtcIceServers;
    GatherMS, RequestMS, DeleteMS: Cardinal;
    class function CreateDefault: TWebRtcClientConfig; static;
  end;

  TWebRtcClient = class
  private
    FProvider: IWebRtcProvider;
    FHttp: IWebRtcHttpClient;
    FConfig: TWebRtcClientConfig;
    FPeer: TWebRtcPeerConnection;
    FLocation, FETag: string;
    FCounter: Boolean;
    procedure Connect(const Source: IMediaPublisher; const Viewer: IMediaSubscription);
  public
    constructor Create(const Provider: IWebRtcProvider; const Http: IWebRtcHttpClient;
      const Config: TWebRtcClientConfig);
    destructor Destroy; override;
    procedure RestartIce;
    procedure Stop;
    function Pump(NowMS, NTP: UInt64): Boolean;
    property Peer: TWebRtcPeerConnection read FPeer;
  end;

  TWhipClient = class(TWebRtcClient)
    procedure Start(const Viewer: IMediaSubscription);
  end;

  TWhepClient = class(TWebRtcClient)
    procedure Start(const Source: IMediaPublisher);
  end;

  // Serial owner. Client and router must outlive the link.
  TWebRtcRouteLink = class
  private
    FRouter: TMediaRouter;
    FPath, FCredential: string;
    FClient: TWebRtcClient;
    FSource: IMediaPublisher;
    FStart, FNext: UInt64;
    FDelay: Cardinal;
    procedure Disconnect;
  public
    constructor Create(Router: TMediaRouter; const Path, Credential: string; Client: TWebRtcClient);
    destructor Destroy; override;
    procedure Reconnect(NowMS: UInt64);
    procedure Pump(NowMS, NTP: UInt64);
    property NextAttemptMS: UInt64 read FNext;
  end;

function WebRtcOrigin(const URL: string): string;

implementation

uses
  TRTMP.Core.Media, TRTMP.Transport, TRTMP.WebRTC.Ice;

class function TWebRtcClientConfig.CreateDefault: TWebRtcClientConfig;
begin
  Result:=Default(TWebRtcClientConfig);
  Result.Audio:=True;
  Result.Video:=True;
  Result.GatherMS:=3000;
  Result.RequestMS:=5000;
  Result.DeleteMS:=1000;
end;

procedure ValidateText(const S: string);
var
  I: Integer;
begin
  if Length(S) > 4096 then
    raise EWebRtc.Create('Signaling field too long');
  for I:=1 to Length(S) do
    if (Ord(S[I]) < 33) OR (Ord(S[I]) > 126) then
      raise EWebRtc.Create('Invalid signaling field');
end;

function WebRtcOrigin(const URL: string): string;
var
  P, I: Integer;
  Authority, Host, Port: string;
begin
  ValidateText(URL);
  if (Pos('\', URL) > 0) OR (Pos('#', URL) > 0) then
    raise EWebRtc.Create('Invalid signaling URL');
  P:=Pos('://', URL);
  Result:=LowerCase(Copy(URL, 1, P - 1));
  if (Result <> 'https') AND (Result <> 'http') then
    raise EWebRtc.Create('Invalid signaling scheme');
  Inc(P, 3);
  I:=P;
  while (I <= Length(URL)) AND NOT CharInSet(URL[I], ['/', '?']) do
    Inc(I);
  Authority:=LowerCase(Copy(URL, P, I - P));
  Host:=Authority;
  P:=Pos(':', Host);
  if P > 0 then
  begin
    Port:=Copy(Host, P + 1, MaxInt);
    SetLength(Host, P - 1);
    for I:=1 to Length(Port) do
      if NOT CharInSet(Port[I], ['0'..'9']) then
        raise EWebRtc.Create('Invalid signaling port');
    if (StrToIntDef(Port, 0) < 1) OR (StrToIntDef(Port, 0) > 65535) then
      raise EWebRtc.Create('Invalid signaling port');
  end;
  if (Host = '') OR ((Result = 'http') AND (Host <> '127.0.0.1')) then
    raise EWebRtc.Create('HTTPS required outside loopback');
  for I:=1 to Length(Host) do
    if NOT CharInSet(Host[I], ['a'..'z', '0'..'9', '.', '-']) then
      raise EWebRtc.Create('Invalid signaling host');
  Result:=Result + '://' + Authority;
end;

function Resolve(const Base, Location: string): string;
var
  Root, Path, Part, Query, Rest: string;
  P: Integer;
begin
  Root:=WebRtcOrigin(Base);
  ValidateText(Location);
  if (Location = '') OR (Copy(Location, 1, 2) = '//') then
    raise EWebRtc.Create('Missing or unsafe session location');
  Path:=Copy(Base, Length(Root) + 1, MaxInt);
  P:=Pos('?', Path);
  if P > 0 then
    SetLength(Path, P - 1);
  if Path = '' then
    Path:='/';
  Rest:=Location;
  Query:='';
  P:=Pos('?', Rest);
  if P > 0 then
  begin
    Query:=Copy(Rest, P, MaxInt);
    SetLength(Rest, P - 1);
  end;
  if Pos('://', Rest) > 0 then
  begin
    if WebRtcOrigin(Rest) <> Root then
      raise EWebRtc.Create('Cross-origin signaling denied');
    Delete(Rest, 1, Length(Root));
    if Rest = '' then
      Rest:='/';
  end;
  if Rest = '' then
    Rest:=Path
  else if Rest[1] <> '/' then
  begin
    if Pos(':', Rest) > 0 then
      raise EWebRtc.Create('Invalid relative location');
    Rest:=Copy(Path, 1, LastDelimiter('/', Path)) + Rest;
  end;
  Path:='/';
  Delete(Rest, 1, 1);
  while Rest <> '' do
  begin
    P:=Pos('/', Rest);
    if P = 0 then
      P:=Length(Rest) + 1;
    Part:=Copy(Rest, 1, P - 1);
    if Part = '..' then
    begin
      if Length(Path) > 1 then
      begin
        SetLength(Path, Length(Path) - 1);
        SetLength(Path, LastDelimiter('/', Path));
      end;
    end else if Part <> '.' then
    begin
      Path:=Path + Part;
      if P <= Length(Rest) then
        Path:=Path + '/';
    end;
    Delete(Rest, 1, P);
  end;
  Result:=Root + Path + Query;
  if WebRtcOrigin(Result) <> Root then
    raise EWebRtc.Create('Unsafe session URL');
end;

constructor TWebRtcClient.Create(const Provider: IWebRtcProvider; const Http: IWebRtcHttpClient;
  const Config: TWebRtcClientConfig);
begin
  inherited Create;
  if (Provider = nil) OR (Http = nil) OR NOT (Config.Video OR Config.Audio) OR
    (Config.GatherMS = 0) OR (Config.RequestMS = 0) OR (Config.DeleteMS = 0) then
    raise EWebRtc.Create('Invalid WebRTC client configuration');
  WebRtcOrigin(Config.URL);
  ValidateText(Config.Bearer);
  FConfig:=Config;
  FHttp:=Http;
  FProvider:=Provider;
end;

destructor TWebRtcClient.Destroy;
begin
  Stop;
  inherited Destroy;
end;

procedure TWebRtcClient.Connect(const Source: IMediaPublisher; const Viewer: IMediaSubscription);
var
  Tracks: TWebRtcBindings;
  URL, SDP: string;
  Reply: TWebRtcReply;
  Attempt: Integer;
  Counter: Boolean;
  Native: IWebRtcPeer;
  Trickle: IWebRtcTricklePeer;
  Ice: TWebRtcIceGeneration;
  Fragment: string;

  function NewPeer: TWebRtcPeerConnection;
  begin
    Native:=FProvider.CreatePeer(FConfig.Servers, FConfig.RelayOnly);
    Result:=TWebRtcPeerConnection.Create(Native, Tracks, Source, Viewer);
  end;

begin
  if FPeer <> nil then
    raise EWebRtc.Create('Session already started');
  Tracks:=Default(TWebRtcBindings);
  Tracks[mkAudio].Enabled:=FConfig.Audio;
  Tracks[mkAudio].Mid:='0';
  Tracks[mkAudio].PT:=111;
  Tracks[mkVideo].Enabled:=FConfig.Video;
  Tracks[mkVideo].Mid:=IntToStr(Ord(FConfig.Audio));
  Tracks[mkVideo].PT:=108;
  Tracks[mkVideo].Profile:='42e01f';
  Tracks[mkVideo].Nack:=True;
  Tracks[mkVideo].Pli:=True;
  try
    FPeer:=NewPeer;
    if FConfig.Trickle then
    begin
      if NOT Supports(Native, IWebRtcTricklePeer, Trickle) then
        raise EWebRtc.Create('Provider does not support trickle ICE');
      SDP:=Trickle.BeginOffer;
    end else
      SDP:=FPeer.LocalOffer(FConfig.GatherMS);
    URL:=FConfig.URL;
    for Attempt:=0 to 3 do
    begin
      Reply:=FHttp.Exchange('POST', URL, FConfig.Bearer, 'application/sdp', SDP, '', FConfig.RequestMS);
      if (Reply.Status <> 307) AND (Reply.Status <> 308) then
        Break;
      if Attempt = 3 then
        raise EWebRtc.Create('Too many signaling redirects');
      URL:=Resolve(URL, Reply.Location);
    end;
    Counter:=(Source <> nil) AND (Reply.Status = 406) AND SameText(Reply.ContentType, 'application/sdp');
    if (Reply.Status = 401) OR (Reply.Status = 403) then
      raise EWebRtcAuthorization.Create('Signaling authorization denied');
    if (Reply.Status <> 201) AND NOT Counter then
      raise EWebRtc.CreateFmt('Signaling POST returned %d', [Reply.Status]);
    FLocation:=Resolve(URL, Reply.Location);
    if NOT SameText(Reply.ContentType, 'application/sdp') OR (Length(Reply.Body) > 65535) then
      raise EWebRtc.Create('Invalid SDP response');
    FCounter:=Counter;
    FETag:=Reply.ETag;
    if Counter then
    begin
      if NOT ParseWebRtcOffer(Reply.Body, True, Tracks) OR
        (Tracks[mkAudio].Enabled <> FConfig.Audio) OR (Tracks[mkVideo].Enabled <> FConfig.Video) then
        raise EWebRtc.Create('Incompatible WHEP counter-offer');
      FreeAndNil(FPeer);
      FPeer:=NewPeer;
      SDP:=FPeer.Answer(Reply.Body, FConfig.GatherMS);
      Reply:=FHttp.Exchange('PATCH', FLocation, FConfig.Bearer, 'application/sdp', SDP, '', FConfig.RequestMS);
      if Reply.Status <> 204 then
        raise EWebRtc.CreateFmt('WHEP answer returned %d', [Reply.Status]);
    end else
    begin
      FPeer.AcceptAnswer(Reply.Body);
      if FConfig.Trickle then
      begin
        ValidateText(Reply.ETag);
        if (Length(Reply.ETag) < 3) OR (Reply.ETag[1] <> '"') OR
          (Reply.ETag[Length(Reply.ETag)] <> '"') then
          raise EWebRtc.Create('Expected strong ICE entity tag');
        Ice:=TWebRtcIceGeneration.Create(SDP);
        try
          Fragment:=Ice.Fragment(Trickle.GatheredDescription(FConfig.GatherMS));
        finally
          Ice.Free;
        end;
        Reply:=FHttp.Exchange('PATCH', FLocation, FConfig.Bearer, IceFragmentType, Fragment,
          Reply.ETag, FConfig.RequestMS);
        if Reply.Status <> 204 then
          raise EWebRtc.CreateFmt('ICE PATCH returned %d', [Reply.Status]);
      end;
    end;
  except
    Stop;
    raise;
  end;
end;

procedure TWebRtcClient.RestartIce;
var
  Body: string;
  Reply: TWebRtcReply;
begin
  if (FPeer = nil) OR FCounter OR NOT FPeer.CanRestart then
    raise EWebRtc.Create('ICE restart unavailable');
  try
    Body:=FPeer.BeginRestart(FConfig.GatherMS);
    Reply:=FHttp.Exchange('PATCH', FLocation, FConfig.Bearer, IceFragmentType, Body, '*', FConfig.RequestMS);
    ValidateText(Reply.ETag);
    if (Reply.Status <> 200) OR NOT SameText(Reply.ContentType, IceFragmentType) OR
      (Reply.ETag = FETag) OR (Length(Reply.ETag) < 3) OR (Reply.ETag[1] <> '"') OR
      (Reply.ETag[Length(Reply.ETag)] <> '"') then
      raise EWebRtc.Create('Invalid ICE restart response');
    FPeer.FinishRestart(Reply.Body);
    FETag:=Reply.ETag;
  except
    Stop;
    raise;
  end;
end;

procedure TWebRtcClient.Stop;
var
  URL: string;
begin
  URL:=FLocation;
  FLocation:='';
  FreeAndNil(FPeer);
  if URL <> '' then
    try
      FHttp.Exchange('DELETE', URL, FConfig.Bearer, '', '', '', FConfig.DeleteMS);
    except
      // Best effort after local teardown. The remote idle timeout is the fallback.
    end;
end;

function TWebRtcClient.Pump(NowMS, NTP: UInt64): Boolean;
begin
  try
    Result:=(FPeer <> nil) AND FPeer.Pump(NowMS, NTP);
    if NOT Result then
      Stop;
  except
    Stop;
    raise;
  end;
end;

procedure TWhipClient.Start(const Viewer: IMediaSubscription);
begin
  Connect(nil, Viewer);
end;

procedure TWhepClient.Start(const Source: IMediaPublisher);
begin
  Connect(Source, nil);
end;

constructor TWebRtcRouteLink.Create(Router: TMediaRouter; const Path, Credential: string; Client: TWebRtcClient);
begin
  inherited Create;
  if (Router = nil) OR (MediaRoutePath(Path) = '') OR
    NOT ((Client IS TWhipClient) OR (Client IS TWhepClient)) OR (Client.Peer <> nil) then
    raise EWebRtc.Create('Expected an inactive client and a route');
  FRouter:=Router;
  FPath:=Path;
  FCredential:=Credential;
  FClient:=Client;
  FDelay:=250;
end;

procedure TWebRtcRouteLink.Disconnect;
begin
  if FClient <> nil then
    FClient.Stop;
  if FSource <> nil then
  begin
    FRouter.Release(FPath, FSource.Generation);
    FSource:=nil;
  end;
end;

destructor TWebRtcRouteLink.Destroy;
begin
  Disconnect;
  inherited Destroy;
end;

procedure TWebRtcRouteLink.Reconnect(NowMS: UInt64);
begin
  Disconnect;
  FNext:=NowMS + FDelay;
  if FDelay < 8000 then
    FDelay:=FDelay * 2;
end;

procedure TWebRtcRouteLink.Pump(NowMS, NTP: UInt64);
var
  Viewer: IMediaSubscription;
  Last: UInt64;
begin
  if NowMS < FNext then
    Exit;
  try
    if FClient.Peer = nil then
    begin
      if FClient IS TWhepClient then
      begin
        FSource:=FRouter.Reserve(FPath, FCredential);
        if FSource = nil then
          raise EWebRtcAuthorization.Create('Publish reservation denied');
        TWhepClient(FClient).Start(FSource);
      end else
      begin
        Viewer:=FRouter.Subscribe(FPath, FCredential);
        if Viewer = nil then
          raise EWebRtc.Create('No live source');
        TWhipClient(FClient).Start(Viewer);
      end;
      FStart:=NowMS;
      FNext:=0;
      Exit;
    end;
    if NOT FClient.Pump(NowMS, NTP) then
    begin
      Reconnect(NowMS);
      Exit;
    end;
    Last:=FClient.Peer.Stats.LastMediaMS;
    if ((Last = 0) AND (NowMS - FStart >= 15000)) OR
      ((Last <> 0) AND (NowMS - Last >= 30000)) then
      Reconnect(NowMS)
    else if (Last <> 0) AND (NowMS - FStart >= 10000) then
      FDelay:=250;
  except
    on E: Exception do
    begin
      if (E IS EWebRtcAuthorization) OR NOT ((E IS EWebRtc) OR (E IS ERtmpTransportError)) then
      begin
        Disconnect;
        FNext:=High(UInt64);
        raise;
      end;
      Reconnect(NowMS);
    end;
  end;
end;

end.
