unit TRTMP.RTSP.Server;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Transport, TRTMP.Transport.Datagram, TRTMP.Core.Routing,
  TRTMP.RTP.Datagram, TRTMP.RTSP.Protocol, TRTMP.RTSP.Stream;

type
  TRtspServerConfig = record
    Root, Credential: string;
    TLS: Boolean;
    TimeoutMS: Cardinal;
    Datagrams: IDatagramFactory;
    Policy: IRtpDestinationPolicy;
    BasePort: Word;
    class function CreateDefault: TRtspServerConfig; static;
  end;

  TRtspServerState = (rsInitial, rsDescribed, rsAnnounced, rsReady, rsPlaying,
    rsRecording, rsPaused, rsClosed);

  // The host accepts a socket, assigns a private port range and pumps one
  // session per control connection. The router outlives all sessions.
  TRtspServerSession = class
  private
    FRouter: TMediaRouter;
    FConfig: TRtspServerConfig;
    FConnection: TRtspConnection;
    FStream: TRtspStream;
    FSource: IMediaPublisher;
    FState: TRtspServerState;
    FLastCSeq: Integer;
    FSession, FPath, FBase: string;
    FLastRequest: UInt64;
    function Handle(const M: TRtspMessage): TRtspMessage;
    function Setup(const M: TRtspMessage): TRtspMessage;
    function Present(const M: TRtspMessage; Publish: Boolean): TRtspMessage;
    procedure Release;
  public
    constructor Create(Router: TMediaRouter; const Socket: IRtmpConnection; const Config: TRtspServerConfig);
    destructor Destroy; override;
    function Pump: Boolean;
    property State: TRtspServerState read FState;
  end;

implementation

uses
  TRTMP.Core.Compat, TRTMP.Core.Random, TRTMP.RTP.SDP, TRTMP.Transport.Datagram.Native;

class function TRtspServerConfig.CreateDefault: TRtspServerConfig;
begin
  Result:=Default(TRtspServerConfig);
  Result.TimeoutMS:=60000;
  Result.Datagrams:=TNativeDatagramFactory.Create;
end;

constructor TRtspServerSession.Create(Router: TMediaRouter; const Socket: IRtmpConnection;
  const Config: TRtspServerConfig);
begin
  inherited Create;
  if (Router = nil) OR (Socket = nil) OR (Config.Root = '') OR (Config.TimeoutMS < 1000) OR
    (Config.TLS AND ((Config.BasePort <> 0) OR NOT Supports(Socket, IRtmpServerHandshake))) OR
    ((Config.BasePort <> 0) AND ((Config.BasePort < 1024) OR Odd(Config.BasePort) OR
    (Config.BasePort > 65532))) then
    raise ERtsp.Create('Invalid server configuration');
  FRouter:=Router;
  FConfig:=Config;
  FConnection:=TRtspConnection.Create(Socket);
  FLastCSeq:=-1;
  FLastRequest:=RtmpGetTickCount64;
end;

procedure TRtspServerSession.Release;
begin
  FState:=rsClosed;
  FreeAndNil(FStream);
  if FSource <> nil then
  begin
    FRouter.Release(FPath, FSource.Generation);
    FSource:=nil;
  end;
  FreeAndNil(FConnection);
end;

destructor TRtspServerSession.Destroy;
begin
  Release;
  inherited Destroy;
end;

function TRtspServerSession.Present(const M: TRtspMessage; Publish: Boolean): TRtspMessage;
var
  Tracks: TRtpDescriptions;
  Viewer: IMediaSubscription;
  I: Integer;
begin
  if FState <> rsInitial then
    Exit(TRtspMessage.Response(455, M.CSeq, 'Invalid state'));
  if Copy(M.URI, 1, Length(FConfig.Root) + 1) <> FConfig.Root + '/' then
    Exit(TRtspMessage.Response(404, M.CSeq, 'Not found'));
  FPath:=MediaRoutePath(Copy(M.URI, Length(FConfig.Root) + 2, MaxInt));
  if FPath = '' then
    Exit(TRtspMessage.Response(400, M.CSeq, 'Invalid path'));
  FBase:=FConfig.Root + '/' + FPath + '/';
  Result:=TRtspMessage.Response(200, M.CSeq, 'OK');
  if Publish then
  begin
    if NOT SameText(M.Header('Content-Type'), 'application/sdp') OR
      NOT ParseRtpSDP(M.Body, Tracks, True) then
      Exit(TRtspMessage.Response(415, M.CSeq, 'Unsupported presentation'));
    for I:=0 to High(Tracks) do
    begin
      if Copy(Tracks[I].Control, 1, Length(FBase)) = FBase then
        Delete(Tracks[I].Control, 1, Length(FBase));
      if (Tracks[I].Control = '') OR (Pos('/', Tracks[I].Control) > 0) OR
        (Pos('..', Tracks[I].Control) > 0) OR NOT Tracks[I].Track.Valid OR
        ((I > 0) AND (Tracks[I].Control = Tracks[0].Control)) then
        Exit(TRtspMessage.Response(415, M.CSeq, 'Invalid track'));
    end;
    FSource:=FRouter.Reserve(FPath, FConfig.Credential);
    if FSource = nil then
      Exit(TRtspMessage.Response(403, M.CSeq, 'Publishing denied'));
    FStream:=TRtspStream.Create(FConnection);
    FStream.Ingest(Tracks, FSource);
    FState:=rsAnnounced;
  end else
  begin
    Viewer:=FRouter.Subscribe(FPath, FConfig.Credential);
    if Viewer = nil then
      Exit(TRtspMessage.Response(404, M.CSeq, 'Not found'));
    FStream:=TRtspStream.Create(FConnection);
    try
      FStream.Deliver(Viewer);
      Result.Body:=WriteRtpSDP(FStream.Tracks, True);
    except
      on ERtsp do
      begin
        FreeAndNil(FStream);
        Exit(TRtspMessage.Response(503, M.CSeq, 'Source not ready'));
      end;
    end;
    Result.Add('Content-Type', 'application/sdp');
    Result.Add('Content-Base', FBase);
    FState:=rsDescribed;
  end;
end;

function TRtspServerSession.Setup(const M: TRtspMessage): TRtspMessage;
var
  I, Index, Port: Integer;
  T: TRtspTransport;
  Datagram: TRtpDatagram;
  Peer: string;
begin
  if NOT (FState IN [rsDescribed, rsAnnounced, rsReady]) then
    Exit(TRtspMessage.Response(455, M.CSeq, 'Invalid state'));
  Index:=-1;
  for I:=0 to High(FStream.Tracks) do
    if M.URI = FBase + FStream.Tracks[I].Control then
      Index:=I;
  if (Index < 0) OR FStream.Bound(Index) then
    Exit(TRtspMessage.Response(459, M.CSeq, 'Invalid track'));
  Result:=TRtspMessage.Response(461, M.CSeq, 'Unsupported transport');
  if NOT TRtspTransport.Parse(M.Header('Transport'), T) OR
    (T.RecordMode <> (FSource <> nil)) OR (T.ServerRTP <> 0) then
    Exit;
  Datagram:=nil;
  try
    if NOT T.TCP then
    begin
      if (FConfig.BasePort = 0) OR (FConfig.Datagrams = nil) OR (FConfig.Policy = nil) then
        Exit;
      Peer:=FConnection.Socket.RemoteEndpoint.Address;
      Port:=FConfig.BasePort + Index * 2;
      T.ServerRTP:=Port;
      T.ServerRTCP:=Port + 1;
      Datagram:=TRtpDatagram.Create(FConfig.Datagrams, TRtpEndpoints.Create(
        FConnection.Socket.LocalEndpoint.Address, Port, Port + 1, False));
      Datagram.SetRemote(TRtpEndpoints.Create(Peer, T.ClientRTP, T.ClientRTCP, False), FConfig.Policy);
    end;
    FStream.Bind(Index, T, Datagram);
    Datagram:=nil;
    if FSession = '' then
      for I:=1 to 4 do
        FSession:=FSession + IntToHex(Int64(MediaRandom), 8);
    Result:=TRtspMessage.Response(200, M.CSeq, 'OK');
    Result.Add('Transport', T.Encode);
    Result.Add('Session', FSession + ';timeout=' + IntToStr(FConfig.TimeoutMS DIV 1000));
    FState:=rsReady;
  finally
    Datagram.Free;
  end;
end;

function TRtspServerSession.Handle(const M: TRtspMessage): TRtspMessage;
var
  Range: string;
  I: Integer;
begin
  if (M.Kind <> rtRequest) OR (M.CSeq <= FLastCSeq) then
    Exit(TRtspMessage.Response(400, M.CSeq, 'Invalid sequence'));
  FLastCSeq:=M.CSeq;
  if ((M.Session <> '') AND (M.Session <> FSession)) OR
    ((FSession <> '') AND (M.Session = '') AND (M.Method <> 'OPTIONS')) then
    Exit(TRtspMessage.Response(454, M.CSeq, 'Unknown session'));
  FLastRequest:=RtmpGetTickCount64;
  Result:=TRtspMessage.Response(200, M.CSeq, 'OK');
  if M.Method = 'OPTIONS' then
  begin
    Result.Add('Public', 'OPTIONS, DESCRIBE, ANNOUNCE, SETUP, PLAY, RECORD, GET_PARAMETER, PAUSE, TEARDOWN');
    Exit;
  end;
  if (M.Method = 'DESCRIBE') OR (M.Method = 'ANNOUNCE') then
    Exit(Present(M, M.Method = 'ANNOUNCE'));
  if M.Method = 'SETUP' then
    Exit(Setup(M));
  if FSession = '' then
    Exit(TRtspMessage.Response(455, M.CSeq, 'Invalid state'));
  if (M.URI <> FBase) AND (M.URI + '/' <> FBase) AND (M.URI <> '*') then
    Exit(TRtspMessage.Response(460, M.CSeq, 'Aggregate operation only'));
  Result.Add('Session', FSession);
  if M.Method = 'GET_PARAMETER' then
    Exit;
  if M.Method = 'TEARDOWN' then
  begin
    FState:=rsClosed;
    Exit;
  end;
  if (M.Method = 'PAUSE') AND (FState = rsPlaying) then
  begin
    FState:=rsPaused;
    Exit;
  end;
  if (M.Method = 'PLAY') AND (FState IN [rsReady, rsPaused]) AND (FSource = nil) then
  begin
    Range:=M.Header('Range');
    if (Range <> '') AND (Range <> 'npt=now-') AND (Range <> 'npt=0.000-') AND (Range <> 'npt=0-') then
      Exit(TRtspMessage.Response(457, M.CSeq, 'Invalid Range'));
    if FState = rsPaused then
      FStream.Resume(FRouter.Subscribe(FPath, FConfig.Credential));
    Result.Add('RTP-Info', FStream.RtpInfo(FBase));
    Result.Add('Range', 'npt=now-');
    FState:=rsPlaying;
    Exit;
  end;
  if (M.Method = 'RECORD') AND (FState = rsReady) AND (FSource <> nil) then
  begin
    for I:=0 to High(FStream.Tracks) do
      if NOT FStream.Bound(I) then
        Exit(TRtspMessage.Response(455, M.CSeq, 'Missing track'));
    FState:=rsRecording;
    Exit;
  end;
  Result:=TRtspMessage.Response(455, M.CSeq, 'Invalid state');
end;

function TRtspServerSession.Pump: Boolean;
var
  I: Integer;
  M, Reply: TRtspMessage;
  Tick: UInt64;
begin
  Result:=False;
  if FState = rsClosed then
    Exit;
  try
    for I:=1 to 128 do
    begin
      if NOT FConnection.Read(M, Ord(FConfig.TLS)) then
        Break;
      Tick:=RtmpGetTickCount64;
      if M.Kind = rtInterleaved then
      begin
        if NOT (FState IN [rsPlaying, rsRecording]) then
          raise ERtsp.Create('Interleaved frame outside streaming state');
        FStream.Input(M, Tick, RtspNTP);
      end else
      begin
        Reply:=Handle(M);
        FConnection.Write(Reply);
        if (FState = rsClosed) OR ((M.Method = 'SETUP') AND (Reply.Status <> 200)) then
          Exit;
      end;
    end;
    Tick:=RtmpGetTickCount64;
    if Tick - FLastRequest >= FConfig.TimeoutMS then
      Exit;
    if FState IN [rsPlaying, rsRecording] then
      FStream.Pump(Tick, RtspNTP);
    Result:=True;
  finally
    if NOT Result then
      Release;
  end;
end;

end.
