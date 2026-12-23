unit TRTMP.RTSP.Client;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media, TRTMP.Transport, TRTMP.Transport.Datagram, TRTMP.RTP.Datagram,
  TRTMP.Core.Routing, TRTMP.RTSP.Protocol, TRTMP.RTSP.Auth, TRTMP.RTSP.Stream;

type
  TRtspClientConfig = record
    Endpoint: TRtmpSocketEndpoint;
    Path, CAFile, UserName, Password: string;
    TCP, TLS: Boolean;
    RequiredTracks: set of TMediaKind;
    BasePort: Word;
    TimeoutMS: Cardinal;
    Factory: IRtmpTransportFactory;
    Cancellation: IRtmpConnectCancellation;
    Datagrams: IDatagramFactory;
    Policy: IRtpDestinationPolicy;
    class function CreateDefault: TRtspClientConfig; static;
  end;

  // One outstanding request. Use a separate owner per pull or push.
  TRtspClient = class
  private
    FConfig: TRtspClientConfig;
    FConnection: TRtspConnection;
    FStream: TRtspStream;
    FRoot, FURL, FSession: string;
    FAuth: TRtspAuth;
    FSequence: Integer;
    FStarted, FPush, FPaused: Boolean;
    FLastRequest: UInt64;
    function Exchange(Request: TRtspMessage; TimeoutMS: Cardinal): TRtspMessage;
    function Call(const Method, URI: string): TRtspMessage;
    function ControlURL(const Base, Control: string): string;
    procedure Setup(Index: Integer; const Base: string);
    procedure Start(const Source: IMediaPublisher; const Viewer: IMediaSubscription);
  public
    constructor Create(const Config: TRtspClientConfig);
    destructor Destroy; override;
    procedure Pull(const Source: IMediaPublisher);
    procedure Push(const Viewer: IMediaSubscription);
    procedure Pause;
    procedure Resume;
    procedure Pump;
    procedure Stop;
    property Stream: TRtspStream read FStream;
  end;

  // Pump on a dedicated owner. The router must outlive this link.
  TRtspRouteLink = class
  private
    FRouter: TMediaRouter;
    FPath, FCredential: string;
    FSource: IMediaPublisher;
    FClient: TRtspClient;
    FPush, FActive: Boolean;
    FNext, FStarted: UInt64;
    FDelay: Cardinal;
    procedure Disconnect;
  public
    constructor Create(Router: TMediaRouter; const Path, Credential: string;
      const Config: TRtspClientConfig; Push: Boolean);
    destructor Destroy; override;
    procedure Pump;
    property Active: Boolean read FActive;
  end;

implementation

uses
  TRTMP.Core.Compat, TRTMP.RTP.SDP, TRTMP.Transport.Control,
  TRTMP.Transport.Datagram.Native;

class function TRtspClientConfig.CreateDefault: TRtspClientConfig;
begin
  Result:=Default(TRtspClientConfig);
  Result.TCP:=True;
  Result.TimeoutMS:=5000;
  Result.Factory:=ControlFactory;
  Result.Datagrams:=TNativeDatagramFactory.Create;
end;

constructor TRtspClient.Create(const Config: TRtspClientConfig);
var
  Host: string;
begin
  inherited Create;
  Host:=Config.Endpoint.Address;
  if (Config.Factory = nil) OR (Config.TimeoutMS = 0) OR (Config.TimeoutMS > 60000) OR
    (Config.Endpoint.Port = 0) OR (Host = '') OR (Pos('@', Host) <> 0) OR (Pos('/', Host) <> 0) OR
    (Copy(Config.Path, 1, 1) <> '/') OR (Pos('#', Config.Path) > 0) OR
    (NOT Config.TCP AND ((Config.Policy = nil) OR (Config.Datagrams = nil) OR Config.TLS OR
      (Config.BasePort < 1024) OR (Config.BasePort > 65532) OR Odd(Config.BasePort))) then
    raise ERtsp.Create('Invalid RTSP configuration');
  FConfig:=Config;
  if Config.TLS then
    FRoot:='rtsps://'
  else
    FRoot:='rtsp://';
  if Pos(':', Host) > 0 then
    Host:='[' + Host + ']';
  FRoot:=FRoot + Host + ':' + IntToStr(Config.Endpoint.Port);
  FURL:=FRoot + Config.Path;
end;

destructor TRtspClient.Destroy;
begin
  Stop;
  inherited Destroy;
end;

function TRtspClient.ControlURL(const Base, Control: string): string;
var
  Prefix: string;
  P: Integer;
begin
  if (Control = '') OR (Control = '*') OR (Pos('..', Control) > 0) OR (Pos('#', Control) > 0) OR
    (Copy(Control, 1, 2) = '//') OR (Pos('\', Control) > 0) then
    raise ERtsp.Create('Invalid track control');
  Prefix:=Base;
  P:=Pos('?', Prefix);
  if P > 0 then
    SetLength(Prefix, P - 1);
  if Copy(Prefix, Length(Prefix), 1) <> '/' then
    Prefix:=Prefix + '/';
  if Pos('://', Control) > 0 then
    Result:=Control
  else if Control[1] = '/' then
    Result:=FRoot + Control
  else
    Result:=Prefix + Control;
  if Copy(Result, 1, Length(FRoot) + 1) <> FRoot + '/' then
    raise ERtsp.Create('Unapproved track control origin');
end;

function TRtspClient.Exchange(Request: TRtspMessage; TimeoutMS: Cardinal): TRtspMessage;
var
  Tick: UInt64;
  M, Outgoing: TRtspMessage;
  Authorization: string;
  Attempt: Integer;
begin
  if FSession <> '' then
    Request.Add('Session', FSession);
  FLastRequest:=RtmpGetTickCount64;
  for Attempt:=0 to 1 do
  begin
    Inc(FSequence);
    Outgoing:=Request;
    Outgoing.CSeq:=FSequence;
    Authorization:=FAuth.Authorization(FConfig.UserName, FConfig.Password, Request.Method, Request.URI);
    if Authorization <> '' then
      Outgoing.Add('Authorization', Authorization);
    Tick:=RtmpGetTickCount64;
    if Tick - FLastRequest >= TimeoutMS then
      raise ERtsp.Create('RTSP response deadline exceeded');
    ControlWait(TimeoutMS, FConfig.Cancellation);
    FConnection.Write(Outgoing, Cardinal(TimeoutMS - (Tick - FLastRequest)));
    repeat
      Tick:=RtmpGetTickCount64;
      if Tick - FLastRequest >= TimeoutMS then
        raise ERtsp.Create('RTSP response deadline exceeded');
      if NOT FConnection.Read(M, ControlWait(Integer(TimeoutMS - (Tick - FLastRequest)),
        FConfig.Cancellation)) then
        Continue;
      if (M.Kind = rtInterleaved) AND FStarted then
      begin
        if NOT FPaused then
          FStream.Input(M, RtmpGetTickCount64, RtspNTP);
        Continue;
      end;
      if (M.Kind <> rtResponse) OR (M.CSeq <> FSequence) OR
        ((FSession <> '') AND (M.Session <> '') AND (M.Session <> FSession)) then
        raise ERtsp.Create('Unexpected RTSP response');
      if (M.Status = 401) AND (Attempt = 0) AND (FConfig.UserName <> '') then
      begin
        FAuth.Challenge(M.Header('WWW-Authenticate'), FConfig.TLS);
        Break;
      end;
      if M.Status <> 200 then
        raise ERtsp.CreateFmt('RTSP %s failed (%d)', [Request.Method, M.Status]);
      Exit(M);
    until False;
  end;
  raise ERtsp.Create('RTSP authentication failed');
end;

function TRtspClient.Call(const Method, URI: string): TRtspMessage;
begin
  Result:=Exchange(TRtspMessage.Request(Method, URI, 0), FConfig.TimeoutMS);
end;

procedure TRtspClient.Setup(Index: Integer; const Base: string);
var
  Transport, Negotiated: TRtspTransport;
  Datagram: TRtpDatagram;
  Request, Reply: TRtspMessage;
  Address: string;
  V6: Boolean;
begin
  Datagram:=nil;
  try
    Transport:=Default(TRtspTransport);
    Transport.TCP:=FConfig.TCP;
    Transport.RecordMode:=FPush;
    Transport.ClientRTP:=Index * 2;
    if NOT Transport.TCP then
      Inc(Transport.ClientRTP, FConfig.BasePort);
    Transport.ClientRTCP:=Transport.ClientRTP + 1;
    if NOT Transport.TCP then
    begin
      if NOT NumericAddress(FConfig.Endpoint.Address, Address, V6) then
        raise ERtsp.Create('UDP requires numeric RTSP address');
      Datagram:=TRtpDatagram.Create(FConfig.Datagrams, TRtpEndpoints.Create(
        FConnection.Socket.LocalEndpoint.Address, Transport.ClientRTP, Transport.ClientRTCP, False));
    end;
    Request:=TRtspMessage.Request('SETUP', ControlURL(Base, FStream.Tracks[Index].Control), 0);
    Request.Add('Transport', Transport.Encode);
    Reply:=Exchange(Request, FConfig.TimeoutMS);
    if (Reply.Session = '') OR (Length(Reply.Session) > 256) then
      raise ERtsp.Create('Missing RTSP session');
    FSession:=Reply.Session;
    if NOT TRtspTransport.Parse(Reply.Header('Transport'), Negotiated) OR
      (Negotiated.TCP <> Transport.TCP) then
      raise ERtsp.Create('Invalid negotiated RTSP transport');
    if NOT Transport.TCP then
    begin
      if (Negotiated.ClientRTP <> Transport.ClientRTP) OR (Negotiated.ClientRTCP <> Transport.ClientRTCP)
        OR (Negotiated.ServerRTP < 1) then
        raise ERtsp.Create('Unexpected negotiated ports');
      Datagram.SetRemote(TRtpEndpoints.Create(Address, Negotiated.ServerRTP, Negotiated.ServerRTCP,
        False), FConfig.Policy);
    end;
    FStream.Bind(Index, Negotiated, Datagram);
    Datagram:=nil;
  finally
    Datagram.Free;
  end;
end;

procedure TRtspClient.Start(const Source: IMediaPublisher; const Viewer: IMediaSubscription);
var
  Socket: IRtmpConnection;
  Request, Reply: TRtspMessage;
  Base: string;
  Tracks: TRtpDescriptions;
  Missing: set of TMediaKind;
  I: Integer;
begin
  if (FConnection <> nil) OR ((Source = nil) = (Viewer = nil)) then
    raise ERtsp.Create('Invalid RTSP direction or state');
  FPush:=Viewer <> nil;
  try
    Socket:=ConnectControl(FConfig.Factory, FConfig.Endpoint, FConfig.TLS,
      FConfig.CAFile, FConfig.TimeoutMS, FConfig.Cancellation);
    FConnection:=TRtspConnection.Create(Socket);
    FStream:=TRtspStream.Create(FConnection);
    Call('OPTIONS', FURL);
    Base:=FURL;
    if FPush then
    begin
      FStream.Deliver(Viewer);
      Missing:=FConfig.RequiredTracks;
      for I:=0 to High(FStream.Tracks) do
        Exclude(Missing, FStream.Tracks[I].Track.Kind);
      if Missing <> [] then
        raise ERtsp.Create('Missing required RTSP track');
      Request:=TRtspMessage.Request('ANNOUNCE', FURL, 0);
      Request.Add('Content-Type', 'application/sdp');
      Request.Body:=WriteRtpSDP(FStream.Tracks, True);
      Exchange(Request, FConfig.TimeoutMS);
    end else
    begin
      Request:=TRtspMessage.Request('DESCRIBE', FURL, 0);
      Request.Add('Accept', 'application/sdp');
      Reply:=Exchange(Request, FConfig.TimeoutMS);
      if NOT SameText(Reply.Header('Content-Type'), 'application/sdp') OR
        NOT ParseRtpSDP(Reply.Body, Tracks, True) then
        raise ERtsp.Create('Invalid RTSP presentation');
      if Reply.Header('Content-Base') <> '' then
        Base:=Reply.Header('Content-Base');
      Missing:=FConfig.RequiredTracks;
      for I:=0 to High(Tracks) do
        Exclude(Missing, Tracks[I].Track.Kind);
      if Missing <> [] then
        raise ERtsp.Create('Missing required RTSP track');
      FStream.Ingest(Tracks, Source);
    end;
    for I:=0 to High(FStream.Tracks) do
      Setup(I, Base);
    if FPush then
      Call('RECORD', FURL)
    else
      Call('PLAY', FURL);
    FStarted:=True;
  except
    Stop;
    raise;
  end;
end;

procedure TRtspClient.Pull(const Source: IMediaPublisher);
begin
  Start(Source, nil);
end;

procedure TRtspClient.Push(const Viewer: IMediaSubscription);
begin
  Start(nil, Viewer);
end;

procedure TRtspClient.Pause;
begin
  if NOT FStarted OR FPaused OR FPush then
    raise ERtsp.Create('Cannot pause RTSP session');
  Call('PAUSE', FURL);
  FPaused:=True;
end;

procedure TRtspClient.Resume;
begin
  if NOT FPaused then
    raise ERtsp.Create('RTSP session is not paused');
  Call('PLAY', FURL);
  FPaused:=False;
end;

procedure TRtspClient.Pump;
var
  M: TRtspMessage;
  I: Integer;
  Tick: UInt64;
begin
  if NOT FStarted then
    raise ERtsp.Create('RTSP session inactive');
  try
    ControlWait(FConfig.TimeoutMS, FConfig.Cancellation);
    for I:=1 to 128 do
    begin
      if NOT FConnection.Read(M, Ord(FConfig.TLS)) then
        Break;
      if M.Kind <> rtInterleaved then
        raise ERtsp.Create('Unexpected RTSP control');
      if NOT FPaused then
        FStream.Input(M, RtmpGetTickCount64, RtspNTP);
    end;
    Tick:=RtmpGetTickCount64;
    if Tick - FLastRequest >= 15000 then
      Call('OPTIONS', FURL);
    if NOT FPaused then
      FStream.Pump(Tick, RtspNTP);
  except
    Stop;
    raise;
  end;
end;

procedure TRtspClient.Stop;
begin
  if (FConnection <> nil) AND (FSession <> '') then
    try
      Exchange(TRtspMessage.Request('TEARDOWN', FURL, 0), 500);
    except
      // The control connection may already have closed.
    end;
  FAuth:=Default(TRtspAuth);
  FSession:='';
  FStarted:=False;
  FPaused:=False;
  FreeAndNil(FStream);
  FreeAndNil(FConnection);
end;

constructor TRtspRouteLink.Create(Router: TMediaRouter; const Path, Credential: string;
  const Config: TRtspClientConfig; Push: Boolean);
begin
  inherited Create;
  if (Router = nil) OR (MediaRoutePath(Path) = '') then
    raise ERtsp.Create('Invalid route link');
  FRouter:=Router;
  FPath:=Path;
  FCredential:=Credential;
  FPush:=Push;
  FClient:=TRtspClient.Create(Config);
  FDelay:=250;
end;

procedure TRtspRouteLink.Disconnect;
begin
  FActive:=False;
  if FClient <> nil then
    FClient.Stop;
  if FSource <> nil then
  begin
    FRouter.Release(FPath, FSource.Generation);
    FSource:=nil;
  end;
end;

destructor TRtspRouteLink.Destroy;
begin
  Disconnect;
  FClient.Free;
  inherited Destroy;
end;

procedure TRtspRouteLink.Pump;
var
  Viewer: IMediaSubscription;
  Tick: UInt64;
begin
  Tick:=RtmpGetTickCount64;
  if Tick < FNext then
    Exit;
  try
    if NOT FActive then
    begin
      if FPush then
      begin
        Viewer:=FRouter.Subscribe(FPath, FCredential);
        if Viewer = nil then
        begin
          FNext:=Tick + 250;
          Exit;
        end;
        FClient.Push(Viewer);
      end else
      begin
        FSource:=FRouter.Reserve(FPath, FCredential);
        if FSource = nil then
          raise ERtsp.Create('Route unavailable');
        FClient.Pull(FSource);
      end;
      FActive:=True;
      FStarted:=RtmpGetTickCount64;
    end else if Tick - FStarted >= 10000 then
      FDelay:=250;
    FClient.Pump;
  except
    on E: Exception do
    begin
      Disconnect;
      if NOT ((E IS ERtsp) OR (E IS ERtmpTransportError)) then
        raise;
      FNext:=RtmpGetTickCount64 + FDelay;
      if FDelay < 8000 then
        FDelay:=FDelay * 2;
    end;
  end;
end;

end.
