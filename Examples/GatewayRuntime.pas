unit GatewayRuntime;

interface

uses
  System.Classes, System.SysUtils, System.SyncObjs, TRTMP.WebRTC.Provider;

type
  TGatewayInput = (giBrowser, giObs, giRtsp, giRtp);
  TGatewayOutput = (goBrowser, goRtmp, goRtsp, goRtp);
  TGatewayConfig = record
    Name, Token, InputValue, OutputValue, UserName, Password: string;
    Port: Integer;
    Input: TGatewayInput;
    Output: TGatewayOutput;
    Audio: Boolean;
    function Path: string;
    function Address: string;
    function StreamKey: string;
    procedure Validate;
  end;

  TPeerRow = record
    Role, State, Media, Packets, Loss, RTT, Repairs: string;
  end;

  TGatewaySnapshot = record
    Ready, Live: Boolean;
    Error, Source, Destination, Codecs, SDP: string;
    Viewers, Rate, RTT: Integer;
    Bytes, Frames, Rejected, Gaps, Started, LastMedia: UInt64;
    Peers: TArray<TPeerRow>;
  end;

  // A single owner handles signaling and pumps all sessions on this route.
  TGatewayWorker = class(TThread)
  private
    FLock: TCriticalSection;
    FConfig: TGatewayConfig;
    FPage: string;
    FProvider: IWebRtcProvider;
    FSnapshot: TGatewaySnapshot;
    procedure Publish(const Value: TGatewaySnapshot);
  protected
    procedure Execute; override;
  public
    constructor Create(const Config: TGatewayConfig; const Page: string; const Provider: IWebRtcProvider);
    destructor Destroy; override;
    function Snapshot: TGatewaySnapshot;
  end;

implementation

uses
  System.StrUtils, System.Net.URLClient,
  TRTMP.Core.Compat, TRTMP.Core.Media, TRTMP.Core.Routing, TRTMP.Core.Audio,
  TRTMP.Transport, TRTMP.Transport.Native, TRTMP.Transport.Datagram,
  TRTMP.Transport.Datagram.Native, TRTMP.RTP.Datagram, TRTMP.RTP.SDP,
  TRTMP.RTSP.Client, TRTMP.RTSP.Protocol, TRTMP.RTSP.Stream,
  TRTMP.RTMP.Types, TRTMP.RTMP.Server, TRTMP.RTMP.Client, TRTMP.RTMP.Pipeline.Bridge,
  TRTMP.RTMP.Media.Bridge, TRTMP.RTMP.Media.Buffer, TRTMP.WebRTC.Endpoints,
  {$IFDEF TRTMP_AUDIO_FFMPEG}TRTMP.FFmpeg.Audio,{$ENDIF}
  GatewayHttp;

const
  Loopback = '127.0.0.1';

type
  TPolicy = class(TInterfacedObject, IMediaAuthorizer, IRtpDestinationPolicy)
    Config: TGatewayConfig;
    function Allow(Action: TMediaAction; const Path, Credential: string): Boolean; overload;
    function Allow(const Destination: TDatagramEndpoint; Control: Boolean): Boolean; overload;
  end;

  TStopCheck = class(TInterfacedObject, IRtmpConnectCancellation)
    Worker: TGatewayWorker;
    function IsCancelled: Boolean;
  end;

  TSession = class
  private
    C: TGatewayConfig;
    S: TGatewaySnapshot;
    Host, Page: string;
    Router: TMediaRouter;
    Endpoints: TWebRtcEndpoints;
    Listener: IRtmpListener;
    Monitor, Reader: IMediaSubscription;
    Server: TRtmpServer;
    Ingress: TRtmpToMediaSink;
    Pull, Push: TRtspRouteLink;
    UdpIn, UdpOut: TRtspStream;
    Policy: IRtpDestinationPolicy;
    Client: TRtmpClient;
    Buffer: TRtmpCircularBuffer;
    Writer: TMediaToRtmpSink;
    Sending: Boolean;
    LastRate, LastBytes, NextSample, Retry: UInt64;
    Kinds: set of TMediaKind;
    AudioCodec: TMediaCodec;
    procedure OpenInput(const Cancel: IRtmpConnectCancellation; const Audio: IMediaAudioFactory);
    procedure OpenOutput(const Cancel: IRtmpConnectCancellation; const Audio: IMediaAudioFactory);
    procedure BindUDP(Stream: TRtspStream; Index, Local, Remote: Integer);
    procedure ForwardRTP(Tick, NTP: UInt64);
    procedure ForwardRTMP;
    procedure Observe(Tick: UInt64);
    procedure Measure(Tick: UInt64);
  public
    constructor Create(Worker: TGatewayWorker);
    destructor Destroy; override;
    procedure Run(Worker: TGatewayWorker);
  end;

function TGatewayConfig.Path: string;
begin
  Result:='live/' + Name;
end;

function TGatewayConfig.Address: string;
begin
  Result:='http://' + Loopback + ':' + IntToStr(Port) + '/';
end;

function TGatewayConfig.StreamKey: string;
begin
  Result:=Name + '?token=' + Token;
end;

function RtspConfig(const URL: string; const Cancel: IRtmpConnectCancellation): TRtspClientConfig;
var
  U: TURI;
  Port: Integer;
begin
  U:=TURI.Create(URL);
  if NOT SameText(U.Scheme, 'rtsp') OR (U.Host = '') OR (U.UserName <> '') OR
    (U.Password <> '') OR (U.Path = '') OR (U.Fragment <> '') then
    raise Exception.Create('Enter rtsp://IPv4:port/path without credentials.');
  Port:=U.Port;
  if Port < 0 then
    Port:=554;
  if (Port < 1) OR (Port > 65535) then
    raise Exception.Create('Invalid RTSP port.');
  Result:=TRtspClientConfig.CreateDefault;
  Result.Cancellation:=Cancel;
  Result.TimeoutMS:=1500;
  Result.Endpoint:=TRtmpSocketEndpoint.Create(U.Host, Port);
  Result.Path:=U.Path;
  if U.Query <> '' then
    Result.Path:=Result.Path + '?' + U.Query;
end;

procedure TGatewayConfig.Validate;
var
  Ch: Char;
  N: Integer;
begin
  if (Length(Name) < 1) OR (Length(Name) > 40) then
    raise Exception.Create('Use a route name of 1 to 40 characters.');
  for Ch IN Name do
    if NOT CharInSet(Ch, ['a'..'z', 'A'..'Z', '0'..'9', '-', '_']) then
      raise Exception.Create('Use letters, digits, hyphens or underscores for the route name.');
  if (Port < 1024) OR (Port > 65535) then
    raise Exception.Create('The browser port must be between 1024 and 65535.');
  if Length(Token) < 16 then
    raise Exception.Create('Missing route token.');
  case Input of
    giObs:
      begin
        N:=StrToIntDef(InputValue, 0);
        if (N < 1024) OR (N > 65535) OR (N = Port) then
          raise Exception.Create('Choose a separate OBS port between 1024 and 65535.');
      end;
    giRtsp: RtspConfig(InputValue, nil);
    giRtp:
      if NOT FileExists(InputValue) then
        raise Exception.Create('Select the input SDP file.');
  end;
  case Output of
    goRtmp:
      if NOT StartsText('rtmp://', OutputValue) OR (OutputValue.Contains('@')) then
        raise Exception.Create('Enter rtmp://IPv4:port/app/stream.');
    goRtsp: RtspConfig(OutputValue, nil);
    goRtp:
      begin
        N:=StrToIntDef(OutputValue, 0);
        if (N < 1024) OR (N > 65528) OR Odd(N) then
          raise Exception.Create('Choose an even RTP destination port between 1024 and 65528.');
      end;
  end;
end;

function TPolicy.Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
begin
  Result:=Path = Config.Path;
  if NOT Result then
    Exit;
  if (Action = maRead) OR (Config.Input = giBrowser) then
    Result:=Credential = Config.Token
  else
    Result:=Credential = Config.StreamKey;
end;

function TPolicy.Allow(const Destination: TDatagramEndpoint; Control: Boolean): Boolean;
begin
  Result:=Destination.Address = Loopback;
end;

function TStopCheck.IsCancelled: Boolean;
begin
  Result:=Worker.Terminated;
end;

constructor TGatewayWorker.Create(const Config: TGatewayConfig; const Page: string; const Provider: IWebRtcProvider);
begin
  inherited Create(True);
  FLock:=TCriticalSection.Create;
  FConfig:=Config;
  FProvider:=Provider;
  FPage:=Page;
end;

destructor TGatewayWorker.Destroy;
begin
  inherited Destroy;
  FLock.Free;
end;

procedure TGatewayWorker.Publish(const Value: TGatewaySnapshot);
begin
  FLock.Acquire;
  try
    FSnapshot:=Value;
  finally
    FLock.Release;
  end;
end;

function TGatewayWorker.Snapshot: TGatewaySnapshot;
begin
  FLock.Acquire;
  try
    Result:=FSnapshot;
  finally
    FLock.Release;
  end;
end;

procedure TGatewayWorker.Execute;
var
  Session: TSession;
  Failed: TGatewaySnapshot;
begin
  RtmpMaskFloatingPointExceptions;
  try
    Session:=TSession.Create(Self);
    try
      Session.Run(Self);
    finally
      Session.Free;
    end;
  except
    on E: Exception do
      if NOT Terminated then
      begin
        Failed:=Default(TGatewaySnapshot);
        Failed.Error:=E.ClassName + '  ' + E.Message;
        for var Secret IN TArray<string>.Create(FConfig.Token, FConfig.Password, FConfig.InputValue, FConfig.OutputValue) do
          if Length(Secret) > 2 then
            Failed.Error:=StringReplace(Failed.Error, Secret, '[private]', [rfReplaceAll]);
        Publish(Failed);
      end;
  end;
end;

constructor TSession.Create(Worker: TGatewayWorker);
var
  Auth: TPolicy;
  Stop: TStopCheck;
  Cancel: IRtmpConnectCancellation;
  Limits: TMediaRouteConfig;
  Audio: IMediaAudioFactory;
  Script: string;
  Factory: IRtmpTransportFactory;
begin
  inherited Create;
  C:=Worker.FConfig;
  Auth:=TPolicy.Create;
  Policy:=Auth;
  Auth.Config:=C;
  Stop:=TStopCheck.Create;
  Cancel:=Stop;
  Stop.Worker:=Worker;
  Limits:=TMediaRouteConfig.CreateDefault;
  Limits.MaxStartupMS:=150;
  Router:=TMediaRouter.Create(Limits, Auth);
  Host:=Loopback + ':' + IntToStr(C.Port);
  Script:=Format('{path:"%s",publish:%s,audio:%s}', [C.Path, LowerCase(BoolToStr(C.Input = giBrowser, True)),
    LowerCase(BoolToStr(C.Audio, True))]);
  Page:=StringReplace(Worker.FPage, '/*route-config*/null', Script, []);
  Factory:=TRtmpNativeTransportFactory.Create;
  Listener:=Factory.CreateListener(TRtmpSocketEndpoint.Create(Loopback, C.Port), 8);
  Endpoints:=TWebRtcEndpoints.Create(Router, Worker.FProvider, TWebRtcEndpointConfig.CreateDefault);
  {$IFDEF TRTMP_AUDIO_FFMPEG}
  if C.Audio then
    Audio:=TFFmpegAudioFactory.Create;
  {$ELSE}
  Audio:=nil;
  {$ENDIF}
  OpenInput(Cancel, Audio);
  OpenOutput(Cancel, Audio);
  S.Started:=RtmpGetTickCount64;
  LastRate:=S.Started;
  S.Ready:=True;
end;

destructor TSession.Destroy;
begin
  if Listener <> nil then
    Listener.Close;
  Endpoints.Free;
  Push.Free;
  Pull.Free;
  UdpOut.Free;
  UdpIn.Free;
  Client.Free;
  Writer.Free;
  Buffer.Free;
  Server.Free;
  Ingress.Free;
  Monitor:=nil;
  Reader:=nil;
  Router.Free;
  inherited Destroy;
end;

procedure TSession.BindUDP(Stream: TRtspStream; Index, Local, Remote: Integer);
var
  Socket: TRtpDatagram;
begin
  Socket:=TRtpDatagram.Create(TNativeDatagramFactory.Create,
    TRtpEndpoints.Create(Loopback, Local, Local + 1, False));
  try
    Socket.SetRemote(TRtpEndpoints.Create(Loopback, Remote, Remote + 1, False), Policy);
    Stream.Bind(Index, Default(TRtspTransport), Socket);
    Socket:=nil;
  finally
    Socket.Free;
  end;
end;

procedure TSession.OpenInput(const Cancel: IRtmpConnectCancellation; const Audio: IMediaAudioFactory);
var
  Config: TRtmpServerConfig;
  Bridge: TRtmpBridgeConfig;
  Camera: TRtspClientConfig;
  Tracks: TRtpDescriptions;
  FileStream: TFileStream;
  Text: TStringList;
  I, Port: Integer;
begin
  case C.Input of
    giObs:
      begin
        Config:=TRtmpServerConfig.CreateDefault.WithBind(Loopback, StrToInt(C.InputValue));
        Config.AllowPlay:=False;
        Config.MaxSessions:=4;
        Server:=TRtmpServer.Create(Config);
        Bridge:=TRtmpBridgeConfig.CreateDefault;
        Bridge.AACToOpus:=Audio;
        Ingress:=TRtmpToMediaSink.Create(Router, Bridge);
        Server.PacketSink:=Ingress;
        Server.PublishAdmission:=Ingress.PublishAdmission;
        Server.Start;
      end;
    giRtsp:
      begin
        Camera:=RtspConfig(C.InputValue, Cancel);
        Camera.UserName:=C.UserName;
        Camera.Password:=C.Password;
        Pull:=TRtspRouteLink.Create(Router, C.Path, C.StreamKey, Camera, False);
      end;
    giRtp:
      begin
        FileStream:=TFileStream.Create(C.InputValue, fmOpenRead OR fmShareDenyWrite);
        try
          if FileStream.Size > 65535 then
            raise Exception.Create('SDP exceeds 64 KB.');
          Text:=TStringList.Create;
          try
            Text.LoadFromStream(FileStream);
            if NOT ParseRtpSDP(Text.Text, Tracks) then
              raise Exception.Create('Invalid input SDP.');
          finally
            Text.Free;
          end;
        finally
          FileStream.Free;
        end;
        UdpIn:=TRtspStream.Create(nil);
        UdpIn.Ingest(Tracks, Router.Reserve(C.Path, C.StreamKey));
        for I:=0 to High(Tracks) do
        begin
          Port:=Tracks[I].Endpoints.Media.Port;
          if (Tracks[I].Endpoints.Media.Address <> Loopback) OR (Tracks[I].Endpoints.Control.Address <> Loopback) OR
            (Port < 1024) OR (Port > 65532) OR (Tracks[I].Endpoints.Control.Port <> Port + 1) then
            raise Exception.Create('Use 127.0.0.1 and adjacent RTP/RTCP ports in the SDP.');
          BindUDP(UdpIn, I, Port, Port + 2);
        end;
      end;
  end;
end;

procedure TSession.OpenOutput(const Cancel: IRtmpConnectCancellation; const Audio: IMediaAudioFactory);
begin
  case C.Output of
    goRtmp:
      begin
        Buffer:=TRtmpCircularBuffer.Create(512, 8388608, 2000);
        Writer:=TMediaToRtmpSink.Create(Buffer, False, True, Audio);
        Client:=TRtmpClient.Create(TRtmpClientConfig.CreateDefault.WithTargetUrl(C.OutputValue).WithConnectTimeout(1500));
        Client.AttachBuffer(Buffer);
      end;
    goRtsp:
      Push:=TRtspRouteLink.Create(Router, C.Path, C.Token, RtspConfig(C.OutputValue, Cancel), True);
  end;
end;

procedure TSession.ForwardRTMP;
var
  E: TMediaEvent;
  I: Integer;
  Status: TBridgeResult;
begin
  if Reader = nil then
    Reader:=Router.Subscribe(C.Path, C.Token);
  if Reader = nil then
    Exit;
  for I:=1 to 64 do
  begin
    if NOT Reader.Read(E) then
      Break;
    if (E.Kind IN [meConfig, meUnit]) AND (E.Data.Track.Kind = mkAudio) AND NOT C.Audio then
      Continue;
    if E.Kind IN [meEnd, meTimeout] then
    begin
      if Sending then
        Client.Stop;
      Sending:=False;
      Reader:=nil;
    end;
    Status:=Writer.Consume(E);
    if (Status = brPublished) AND NOT Sending then
    begin
      Client.Start;
      Sending:=True;
    end;
    if Reader = nil then
      Break;
  end;
end;

procedure TSession.ForwardRTP(Tick, NTP: UInt64);
var
  Tracks: TRtpDescriptions;
  I, Port: Integer;
  Viewer: IMediaSubscription;
begin
  if Tick < Retry then
    Exit;
  try
    if UdpOut = nil then
    begin
      if NOT S.Live OR NOT (mkVideo IN Kinds) OR (C.Audio AND NOT (mkAudio IN Kinds)) then
        Exit;
      Viewer:=Router.Subscribe(C.Path, C.Token);
      if Viewer = nil then
        Exit;
      UdpOut:=TRtspStream.Create(nil);
      UdpOut.Deliver(Viewer);
      Tracks:=Copy(UdpOut.Tracks);
      for I:=0 to High(Tracks) do
      begin
        Port:=StrToInt(C.OutputValue) + 4 * I;
        BindUDP(UdpOut, I, Port + 2, Port);
        Tracks[I].Endpoints:=TRtpEndpoints.Create(Loopback, Port, Port + 1, False);
      end;
      S.SDP:=WriteRtpSDP(Tracks);
    end;
    UdpOut.Pump(Tick, NTP);
  except
    on E: ERtsp do
    begin
      FreeAndNil(UdpOut);
      S.SDP:='';
      Retry:=Tick + 500;
    end;
  end;
end;

procedure TSession.Observe(Tick: UInt64);
var
  E: TMediaEvent;
  I: Integer;
begin
  if Monitor = nil then
    Monitor:=Router.Subscribe(C.Path, C.Token);
  if Monitor <> nil then
    for I:=1 to 128 do
    begin
      if NOT Monitor.Read(E) then
        Break;
      case E.Kind of
        meConfig:
          begin
            Include(Kinds, E.Data.Track.Kind);
            if E.Data.Track.Kind = mkAudio then
              AudioCodec:=E.Data.Track.Codec;
          end;
        meUnit:
          begin
            Inc(S.Bytes, E.Data.Payload.Size);
            if E.Data.Track.Kind = mkVideo then
              Inc(S.Frames);
            S.LastMedia:=Tick;
          end;
        meGap: Inc(S.Gaps);
        meEnd, meTimeout:
          begin
            Monitor:=nil;
            S.LastMedia:=0;
            Kinds:=[];
            Break;
          end;
      end;
    end;
  S.Live:=(S.LastMedia <> 0) AND (Tick - S.LastMedia < 2000);
end;

procedure TSession.Measure(Tick: UInt64);
const
  States: array[TWebRtcState] of string = ('New', 'Connecting', 'Connected', 'Disconnected', 'Failed', 'Closed');
  RtmpStates: array[TRtmpClientState] of string = ('Waiting', 'Connecting', 'Handshake', 'Publishing',
    'Streaming', 'Reconnecting', 'Error');
var
  I: Integer;
  Peer: TWebRtcSessionSnapshot;
  Row: TPeerRow;
  K: TMediaKind;
begin
  if Tick - LastRate >= 1000 then
  begin
    S.Rate:=Integer((S.Bytes - LastBytes) * 8 DIV (Tick - LastRate));
    LastRate:=Tick;
    LastBytes:=S.Bytes;
  end;
  S.Codecs:='';
  if mkVideo IN Kinds then
    S.Codecs:='H.264';
  if mkAudio IN Kinds then
  begin
    if S.Codecs <> '' then
      S.Codecs:=S.Codecs + ' + ';
    S.Codecs:=S.Codecs + IfThen(AudioCodec = mcOpus, 'Opus', 'AAC');
  end;
  S.Source:='Waiting for media';
  if (Pull <> nil) AND NOT Pull.Active then
    S.Source:='Connecting to RTSP';
  if S.Live then
    S.Source:='Live';
  S.Destination:='Browser ready';
  if Client <> nil then
    S.Destination:='RTMP  ' + RtmpStates[Client.State]
  else if Push <> nil then
    S.Destination:=IfThen(Push.Active, 'RTSP connected', 'RTSP waiting')
  else if C.Output = goRtp then
    S.Destination:=IfThen(UdpOut <> nil, 'RTP sending', 'RTP waiting');
  S.Viewers:=0;
  S.RTT:=-1;
  S.Rejected:=Endpoints.Stats.PublishersRejected + Endpoints.Stats.ViewersRejected;
  // Do not mutate the array held by a previous UI snapshot.
  S.Peers:=nil;
  SetLength(S.Peers, Endpoints.Count);
  for I:=0 to Endpoints.Count - 1 do
  begin
    Peer:=Endpoints.Snapshot(I);
    Row:=Default(TPeerRow);
    Row.State:=States[Peer.Peer.State];
    Row.Media:=IntToStr(Peer.Peer.Units);
    Row.RTT:='-';
    Row.Repairs:=IntToStr(Peer.Peer.Retransmitted);
    if Peer.Publishing then
    begin
      Row.Role:='WHIP';
      Row.Packets:=IntToStr(Peer.Peer.Received);
      Row.Loss:=IntToStr(Peer.Peer.Incoming[mkVideo].Missing) + ' lost';
    end else
    begin
      Row.Role:='WHEP';
      Row.Packets:=IntToStr(Peer.Peer.Sent);
      if Peer.Peer.State = wsConnected then
        Inc(S.Viewers);
      K:=mkVideo;
      if Peer.Peer.RTT[K] < 0 then
        K:=mkAudio;
      if Peer.Peer.RTT[K] >= 0 then
      begin
        Row.RTT:=IntToStr(Peer.Peer.RTT[K]) + ' ms';
        if Peer.Peer.RTT[K] > S.RTT then
          S.RTT:=Peer.Peer.RTT[K];
      end;
      Row.Loss:='-';
      if Peer.Peer.HaveLossReport[mkVideo] then
        Row.Loss:=Format('%.1f%%', [100.0 * Peer.Peer.FractionLost[mkVideo] / 256]);
      if Peer.Peer.VideoSuspended then
        Row.State:='Video paused';
    end;
    S.Peers[I]:=Row;
  end;
end;

procedure TSession.Run(Worker: TGatewayWorker);
var
  Socket: IRtmpConnection;
  Tick, NTP: UInt64;
  Done: Boolean;
begin
  Done:=False;
  while NOT Done AND NOT Worker.Terminated do
  begin
    Tick:=RtmpGetTickCount64;
    NTP:=RtspNTP;
    if Pull <> nil then
      Pull.Pump;
    if UdpIn <> nil then
      UdpIn.Pump(Tick, NTP);
    Tick:=RtmpGetTickCount64;
    Endpoints.Pump(Tick, NTP);
    Observe(Tick);
    if Client <> nil then
      ForwardRTMP;
    if Push <> nil then
      Push.Pump;
    if C.Output = goRtp then
      ForwardRTP(Tick, NTP);
    if Tick >= NextSample then
    begin
      Measure(Tick);
      Worker.Publish(S);
      NextSample:=Tick + 250;
    end;
    Socket:=Listener.Accept(1);
    if Socket <> nil then
    try
      try
        // Only the automation harness needs HTTP shutdown in the desktop app.
        ServeGateway(Socket, Endpoints, Host, Page, {$IFDEF STREAMDESK_TEST}C.Token{$ELSE}''{$ENDIF}, Done);
      except
        on ERtmpTransportError do
          Continue;
      end;
    finally
      Socket.Close;
      Socket:=nil;
    end;
  end;
end;

end.
