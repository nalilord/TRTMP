program ControlCancellationSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  SysUtils, TRTMP.Core.Compat, TRTMP.Core.Media, TRTMP.Core.Routing, TRTMP.Transport,
  TRTMP.Transport.Control, TRTMP.RTSP.Client, TRTMP.WebRTC.Http, TRTMP.WebRTC.Clients;

type
  TDeadline = class(TInterfacedObject, IRtmpConnectCancellation)
    AtMS: UInt64;
    function IsCancelled: Boolean;
  end;

  TPolicy = class(TInterfacedObject, IMediaAuthorizer)
    function Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
  end;

function TDeadline.IsCancelled: Boolean;
begin
  Result:=RtmpGetTickCount64 >= AtMS;
end;

function TPolicy.Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
begin
  Result:=Path = 'live/probe';
end;

procedure CheckWait(const Endpoint: TRtmpSocketEndpoint; Secure, Http: Boolean);
var
  Deadline: TDeadline;
  Config: TRtspClientConfig;
  Client: TRtspClient;
  Signaling: IWebRtcHttpClient;
  Router: TMediaRouter;
  Source: IMediaPublisher;
  URL: string;
  Start: UInt64;
  Cancelled: Boolean;
begin
  Config:=TRtspClientConfig.CreateDefault;
  Config.Endpoint:=Endpoint;
  Config.Path:='/live/probe';
  Config.TLS:=Secure;
  Deadline:=TDeadline.Create;
  Config.Cancellation:=Deadline;
  Signaling:=TWebRtcHttpClient.Create(Config.Cancellation);
  if Secure then
    URL:='https://'
  else
    URL:='http://';
  URL:=URL + Endpoint.Address + ':' + IntToStr(Endpoint.Port) + '/whip/live/probe';
  Router:=TMediaRouter.Create(TMediaRouteConfig.CreateDefault, TPolicy.Create);
  Client:=TRtspClient.Create(Config);
  try
    Source:=Router.Reserve('live/probe', '');
    Start:=RtmpGetTickCount64;
    Deadline.AtMS:=Start + 200;
    Cancelled:=False;
    try
      if Http then
        Signaling.Exchange('POST', URL, '', 'application/sdp', 'v=0', '', 5000)
      else
        Client.Pull(Source);
    except
      on E: ERtmpTransportError do
      begin
        if Pos('cancel', LowerCase(E.Message)) = 0 then
          raise;
        Cancelled:=True;
      end;
    end;
    if NOT Cancelled OR NOT Deadline.IsCancelled OR (RtmpGetTickCount64 - Start > 2000) then
      raise Exception.Create('Cancellation deadline missed');
  finally
    Client.Free;
    Source:=nil;
    Router.Free;
  end;
end;

procedure Run;
var
  Endpoint: TRtmpSocketEndpoint;
  Listener: IRtmpListener;
  Secure, Http: Boolean;
  Port: Integer;
begin
  RtmpMaskFloatingPointExceptions;
  // A silent listener lets TCP complete and stalls signaling or the TLS handshake.
  for Port:=19876 to 19895 do
  begin
    Endpoint:=TRtmpSocketEndpoint.Create('127.0.0.1', Port);
    try
      Listener:=ControlFactory.CreateListener(Endpoint, 8);
      Break;
    except
      on E: ERtmpTransportError do
        if Port = 19895 then
          raise;
    end;
  end;
  try
    for Secure:=False to True do
      for Http:=False to True do
        CheckWait(Endpoint, Secure, Http);
  finally
    Listener.Close;
  end;
end;

begin
  Run;
  WriteLn('RTSP and HTTP cancellation PASS');
end.
