program WebRtcGatewayConsole;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  {$IFDEF TRTMP_AUDIO_FFMPEG}TRTMP.FFmpeg.Audio,{$ENDIF}
  TRTMP.Core.Audio, TRTMP.RTSP.Client,
  SysUtils, Classes, DateUtils, TRTMP.Core.Routing, TRTMP.Core.Compat,
  TRTMP.Transport, TRTMP.Transport.Native, {$IFDEF TRTMP_WEBRTC_PION}TRTMP.WebRTC.Provider.Pion,{$ELSE}TRTMP.WebRTC.Provider.LibDataChannel,{$ENDIF}
  TRTMP.WebRTC.Endpoints, TRTMP.Core.Media, TRTMP.RTMP.Types,
  TRTMP.RTMP.Server, TRTMP.RTMP.Client, TRTMP.RTMP.Pipeline.Bridge,
  TRTMP.RTMP.Media.Bridge, TRTMP.RTMP.Media.Buffer;

type
  TPolicy = class(TInterfacedObject, IMediaAuthorizer)
    Token: string;
    Camera: Boolean;
    function Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
  end;

  TLoopbackBridge = class
  private
    FRouter: TMediaRouter;
    FToken: string;
    FIngest: TRtmpServer;
    FInput: TRtmpToMediaSink;
    FDirect, FOutput: TRtmpClient;
    FBuffer: TRtmpCircularBuffer;
    FWriter: TMediaToRtmpSink;
    FReader: IMediaSubscription;
    FStarted: Boolean;
    FAudio: IMediaAudioFactory;
  public
    constructor Create(Router: TMediaRouter; const Token: string;
      IngestPort, OutputPort, DirectPort: Word);
    destructor Destroy; override;
    procedure Pump;
  end;

function TPolicy.Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
begin
  Result:=(Credential = Token) AND (Path = 'live/test');
  if Camera AND (Path = 'live/camera') then
    if Action = maRead then
      Result:=Credential = Token
    else
      Result:=Credential = 'camera?token=' + Token;
end;

constructor TLoopbackBridge.Create(Router: TMediaRouter; const Token: string;
  IngestPort, OutputPort, DirectPort: Word);
var
  Config: TRtmpServerConfig;
  Ingress: TRtmpBridgeConfig;
begin
  inherited Create;
  FRouter:=Router;
  FToken:=Token;
  Config:=TRtmpServerConfig.CreateDefault.WithBind('127.0.0.1', IngestPort);
  Config.AllowPlay:=False;
  Config.MaxSessions:=4;
  FIngest:=TRtmpServer.Create(Config);
  Ingress:=TRtmpBridgeConfig.CreateDefault;
  {$IFDEF TRTMP_AUDIO_FFMPEG}
  FAudio:=TFFmpegAudioFactory.Create;
  Ingress.AACToOpus:=FAudio;
  {$ENDIF}
  FInput:=TRtmpToMediaSink.Create(Router, Ingress);
  FIngest.PacketSink:=FInput;
  FIngest.PublishAdmission:=FInput.PublishAdmission;
  FBuffer:=TRtmpCircularBuffer.Create(512, 8388608, 2000);
  FWriter:=TMediaToRtmpSink.Create(FBuffer, False, True, FAudio);
  FOutput:=TRtmpClient.Create(TRtmpClientConfig.CreateDefault.WithTargetUrl(
    'rtmp://127.0.0.1:' + IntToStr(OutputPort) + '/live/browser'));
  FOutput.AttachBuffer(FBuffer);
  FIngest.Start;
  if DirectPort <> 0 then
  begin
    FDirect:=TRtmpClient.Create(TRtmpClientConfig.CreateDefault.WithTargetUrl(
      'rtmp://127.0.0.1:' + IntToStr(DirectPort) + '/live/direct'));
    FDirect.AttachBuffer(FIngest.Buffer);
    FDirect.Start;
  end;
end;

destructor TLoopbackBridge.Destroy;
begin
  FDirect.Free;
  FOutput.Free;
  FIngest.Free;
  FInput.Free;
  FWriter.Free;
  FBuffer.Free;
  inherited Destroy;
end;

procedure TLoopbackBridge.Pump;
var
  Event: TMediaEvent;
  I: Integer;
  Status: TBridgeResult;
begin
  if FReader = nil then
    FReader:=FRouter.Subscribe('live/test', FToken);
  if FReader = nil then
    Exit;
  for I:=1 to 64 do
  begin
    if NOT FReader.Read(Event) then
      Break;
    if (FAudio = nil) AND (Event.Kind IN [meConfig, meUnit]) AND (Event.Data.Track.Kind <> mkVideo) then
      Continue;
    if Event.Kind IN [meEnd, meTimeout] then
    begin
      if FStarted then
        FOutput.Stop;
      FStarted:=False;
      FReader:=nil;
    end;
    Status:=FWriter.Consume(Event);
    if (Status = brPublished) AND NOT FStarted then
    begin
      FOutput.Start;
      FStarted:=True;
    end;
    if FReader = nil then
      Break;
  end;
end;

function LoadText(const Name: string): string;
var
  Lines: TStringList;
begin
  Lines:=TStringList.Create;
  try
    Lines.LoadFromFile(Name);
    Result:=Lines.Text;
  finally
    Lines.Free;
  end;
end;

function ReadRequest(const Socket: IRtmpConnection; const Host: string;
  out Request: TWebRtcHttpRequest): Boolean;
var
  Data: AnsiString;
  B: array[0..4095] of AnsiChar;
  P, I, N, BodySize, BodyOffset: Integer;
  Headers: TStringList;
  Line, Key, Value, ActualHost: string;
  Started: UInt64;
begin
  Result:=False;
  Request:=Default(TWebRtcHttpRequest);
  BodySize:=-1;
  Data:='';
  Started:=RtmpGetTickCount64;
  repeat
    if (Length(Data) > 16384) OR (RtmpGetTickCount64 - Started > 1500) then
      Exit;
    N:=Socket.Receive(B[0], SizeOf(B), 500);
    if N <= 0 then
      Exit;
    P:=Length(Data);
    SetLength(Data, P + N);
    Move(B[0], Data[P + 1], N);
    BodyOffset:=Pos(#13#10#13#10, Data);
  until BodyOffset > 0;
  Headers:=TStringList.Create;
  try
    Headers.Text:=string(Copy(Data, 1, BodyOffset - 1));
    if Headers.Count < 2 then
      Exit;
    Line:=Headers[0];
    P:=Pos(' ', Line);
    if P < 2 then
      Exit;
    Request.Method:=Copy(Line, 1, P - 1);
    Delete(Line, 1, P);
    P:=Pos(' ', Line);
    if (P < 2) OR (Copy(Line, P + 1, MaxInt) <> 'HTTP/1.1') then
      Exit;
    Request.Path:=Copy(Line, 1, P - 1);
    ActualHost:='';
    for I:=1 to Headers.Count - 1 do
    begin
      Line:=Headers[I];
      P:=Pos(':', Line);
      if P < 2 then
        Exit;
      Key:=LowerCase(Copy(Line, 1, P - 1));
      Value:=Trim(Copy(Line, P + 1, MaxInt));
      if Key = 'content-length' then
      begin
        if BodySize >= 0 then
          Exit;
        BodySize:=StrToIntDef(Value, -1);
        if (BodySize < 0) OR (BodySize > 65535) then
          Exit;
      end else if Key = 'transfer-encoding' then
        Exit
      else if Key = 'host' then
        ActualHost:=Value
      else if (Key = 'origin') AND (Value <> 'http://' + Host) then
        Exit
      else if Key = 'content-type' then
        Request.ContentType:=Value
      else if Key = 'if-match' then
        Request.IfMatch:=Value
      else if (Key = 'authorization') AND SameText(Copy(Value, 1, 7), 'Bearer ') then
        Request.Bearer:=Copy(Value, 8, MaxInt);
    end;
    if ActualHost <> Host then
      Exit;
  finally
    Headers.Free;
  end;
  Delete(Data, 1, BodyOffset + 3);
  if BodySize < 0 then
    BodySize:=0;
  while Length(Data) < BodySize do
  begin
    if RtmpGetTickCount64 - Started > 1500 then
      Exit;
    N:=Socket.Receive(B[0], SizeOf(B), 500);
    if N <= 0 then
      Exit;
    P:=Length(Data);
    SetLength(Data, P + N);
    Move(B[0], Data[P + 1], N);
  end;
  Request.Body:=string(Data);
  Result:=Length(Data) = BodySize;
end;

procedure Serve(const Socket: IRtmpConnection; Endpoints: TWebRtcEndpoints;
  const Host, Page, Token: string; var Done: Boolean);
var
  Request: TWebRtcHttpRequest;
  Response: TWebRtcHttpResponse;
  Head, ContentType: string;
  Wire, Body: UTF8String;
  Offset, N: Integer;
begin
  Response:=Default(TWebRtcHttpResponse);
  ContentType:='application/sdp';
  if NOT ReadRequest(Socket, Host, Request) then
    Response.Status:=400
  else if (Request.Method = 'GET') AND ((Request.Path = '/') OR (Request.Path = '/?trickle')) then
  begin
    Response.Status:=200;
    ContentType:='text/html';
    Response.Body:=Page;
  end else if (Request.Method = 'POST') AND (Request.Path = '/shutdown') AND
    (Request.Bearer = Token) then
  begin
    Done:=True;
    Response.Status:=200;
  end else
    Response:=Endpoints.Handle(Request);
  if (Request.Method = 'PATCH') AND (Response.Status = 200) then
    ContentType:='application/trickle-ice-sdpfrag';
  Body:=UTF8String(Response.Body);
  Head:='HTTP/1.1 ' + IntToStr(Response.Status) + ' Response'#13#10 +
    'Connection: close'#13#10'Cache-Control: no-store'#13#10 +
    'Access-Control-Allow-Origin: http://' + Host + #13#10 +
    'Access-Control-Allow-Headers: Authorization, Content-Type, If-Match'#13#10 +
    'Access-Control-Allow-Methods: POST, DELETE, OPTIONS, PATCH'#13#10 +
    'Access-Control-Expose-Headers: Location, ETag, Link'#13#10;
  if Response.Status <> 204 then
    Head:=Head + 'Content-Length: ' + IntToStr(Length(Body)) + #13#10;
  if Response.Location <> '' then
    Head:=Head + 'Location: ' + Response.Location + #13#10;
  if Response.ETag <> '' then
    Head:=Head + 'ETag: ' + Response.ETag + #13#10;
  if Response.Status = 401 then
    Head:=Head + 'WWW-Authenticate: Bearer'#13#10;
  if Length(Body) > 0 then
    Head:=Head + 'Content-Type: ' + ContentType + #13#10;
  Wire:=UTF8String(Head + #13#10) + Body;
  Offset:=1;
  while Offset <= Length(Wire) do
  begin
    N:=Socket.Send(Wire[Offset], Length(Wire) - Offset + 1, 500);
    if N <= 0 then
      Break;
    Inc(Offset, N);
  end;
  WriteLn('HTTP ', Response.Status, ' sessions=', Endpoints.Count, ' failures=', Endpoints.Failures);
  Flush(Output);
end;

function WallTime: UInt64;
var
  Local: TDateTime;
begin
  Local:=Now;
  Result:=(UInt64(DateTimeToUnix(Local, False) + 2208988800) SHL 32) OR
    ((UInt64(MilliSecondOf(Local)) SHL 32) DIV 1000);
end;

procedure Run;
var
  Bridge: TLoopbackBridge;
  Pull, Push: TRtspRouteLink;
  Limits: TMediaRouteConfig;
  NextRequest: UInt64;
  Snapshot: TWebRtcSessionSnapshot;
  SessionIndex: Integer;
  Benchmark: Boolean;
  Probe: IMediaSubscription;
  Rtsp: TRtspClientConfig;
  Router: TMediaRouter;
  Policy: TPolicy;
  Endpoints: TWebRtcEndpoints;
  Config: TWebRtcEndpointConfig;
  Factory: IRtmpTransportFactory;
  Listener: IRtmpListener;
  Socket: IRtmpConnection;
  Host, Page, Token: string;
  Done: Boolean;
  Port, IngestPort, OutputPort, DirectPort, Args: Integer;
begin
  RtmpMaskFloatingPointExceptions;
  Args:=ParamCount;
  Config:=TWebRtcEndpointConfig.CreateDefault;
  Config.WhepCounterOffer:=ParamStr(Args) = '--counter';
  if Config.WhepCounterOffer then
    Dec(Args);
  if NOT (Args IN [4, 6, 7]) then
    raise Exception.Create('Expected library path, token file, HTML page, HTTP port [RTMP input port, RTMP output port, optional relay port] [--counter]');
  Pull:=nil;
  Push:=nil;
  Token:=Trim(LoadText(ParamStr(2)));
  Page:=LoadText(ParamStr(3));
  {$IFDEF TRTMP_AUDIO_FFMPEG}
  Page:=StringReplace(Page, 'const cameraAudio = false', 'const cameraAudio = true', []);
  Page:=StringReplace(Page, 'Watch RTMP video', 'Watch RTMP audio and video', []);
  {$ENDIF}
  Port:=StrToInt(ParamStr(4));
  if (Length(Token) < 16) OR (Port < 1) OR (Port > 65535) then
    raise Exception.Create('Invalid token length or port');
  Host:='127.0.0.1:' + IntToStr(Port);
  Policy:=TPolicy.Create;
  Policy.Token:=Token;
  Policy.Camera:=Args >= 6;
  Bridge:=nil;
  Benchmark:=GetEnvironmentVariable('TRTMP_GATEWAY_BENCHMARK') = '1';
  NextRequest:=0;
  Limits:=TMediaRouteConfig.CreateDefault;
  Limits.MaxStartupMS:=150;
  Router:=TMediaRouter.Create(Limits, Policy);
  try
    if (Args = 6) AND (ParamStr(5) = '--rtsp') then
    begin
      IngestPort:=StrToInt(ParamStr(6));
      if (IngestPort < 1024) OR (IngestPort > 65535) OR (IngestPort = Port) then
        raise Exception.Create('Invalid loopback RTSP port');
      Rtsp:=TRtspClientConfig.CreateDefault;
      Rtsp.Endpoint:=TRtmpSocketEndpoint.Create('127.0.0.1', IngestPort);
      Rtsp.TimeoutMS:=1000;
      Rtsp.RequiredTracks:=[mkAudio, mkVideo];
      Rtsp.Path:='/live/test';
      Pull:=TRtspRouteLink.Create(Router, 'live/camera', 'camera?token=' + Token, Rtsp, False);
      Rtsp.Path:='/live/return';
      Push:=TRtspRouteLink.Create(Router, 'live/test', Token, Rtsp, True);
      Page:=StringReplace(Page, 'const cameraAudio = false', 'const cameraAudio = true', []);
      Page:=StringReplace(Page, 'Watch RTMP', 'Watch RTSP', []);
    end else if Policy.Camera then
    begin
      IngestPort:=StrToInt(ParamStr(5));
      OutputPort:=StrToInt(ParamStr(6));
      DirectPort:=0;
      if Args = 7 then
        DirectPort:=StrToInt(ParamStr(7));
      if (IngestPort < 1) OR (IngestPort > 65535) OR (OutputPort < 1) OR
        (OutputPort > 65535) OR (DirectPort < 0) OR (DirectPort > 65535) OR
        (IngestPort = OutputPort) OR (DirectPort = IngestPort) OR (DirectPort = OutputPort) then
        raise Exception.Create('Invalid loopback RTMP ports');
      Bridge:=TLoopbackBridge.Create(Router, Token, IngestPort, OutputPort, DirectPort);
    end;
    Endpoints:=TWebRtcEndpoints.Create(Router, {$IFDEF TRTMP_WEBRTC_PION}LoadPion{$ELSE}LoadDataChannel{$ENDIF}(ParamStr(1)), Config);
    try
      Factory:=TRtmpNativeTransportFactory.Create;
      Listener:=Factory.CreateListener(TRtmpSocketEndpoint.Create('127.0.0.1', Port), 8);
      WriteLn('Ready http://', Host, '/');
      Flush(Output);
      Done:=False;
      repeat
        Endpoints.Pump(RtmpGetTickCount64, WallTime);
        if Benchmark AND (RtmpGetTickCount64 >= NextRequest) then
        begin
          Probe:=Router.Subscribe('live/test', Token);
          if Probe <> nil then
            Probe.RequestKeyframe;
          Probe:=nil;
          NextRequest:=RtmpGetTickCount64 + 1000;
          for SessionIndex:=0 to Endpoints.Count - 1 do
          begin
            Snapshot:=Endpoints.Snapshot(SessionIndex);
            if Snapshot.Publishing then
              WriteLn('Route units=', Snapshot.Route.Units, ' bytes=', Snapshot.Route.Bytes,
                ' peak=', Snapshot.Route.PeakBytes, ' age=', Snapshot.Route.AgeMS,
                ' gaps=', Snapshot.Route.Gaps)
            else
              WriteLn('Viewer ', SessionIndex, ' rate=', Snapshot.Peer.Bitrate[mkVideo],
                ' rtt=', Snapshot.Peer.RTT[mkVideo], ' sent=', Snapshot.Peer.SentBytes,
                ' resent=', Snapshot.Peer.Retransmitted);
          end;
          Flush(Output);
        end;
        if Bridge <> nil then
          Bridge.Pump;
        if Pull <> nil then
        begin
          Pull.Pump;
          Push.Pump;
        end;
        Socket:=Listener.Accept(1);
        if Socket <> nil then
        begin
          try
            Serve(Socket, Endpoints, Host, Page, Token, Done);
          except
            on E: ERtmpTransportError do
              WriteLn('HTTP connection interrupted');
          end;
          Socket.Close;
          Socket:=nil;
        end;
      until Done;
      Listener.Close;
    finally
      Endpoints.Free;
    end;
  finally
    Push.Free;
    Pull.Free;
    Bridge.Free;
    Router.Free;
  end;
end;

begin
  try
    Run;
  except
    on E: Exception do
    begin
      WriteLn(E.Message);
      ExitCode:=1;
    end;
  end;
end.
