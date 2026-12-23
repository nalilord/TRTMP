program RtspRelayConsole;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  SysUtils, TRTMP.Core.Compat, TRTMP.Core.Routing, TRTMP.Transport,
  TRTMP.Transport.Datagram, TRTMP.RTP.Datagram, TRTMP.RTSP.Client;

type
  TPolicy = class(TInterfacedObject, IMediaAuthorizer, IRtpDestinationPolicy)
    function Allow(Action: TMediaAction; const Path, Credential: string): Boolean; overload;
    function Allow(const Destination: TDatagramEndpoint; Control: Boolean): Boolean; overload;
  end;

function TPolicy.Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
begin
  Result:=Path = 'live/relay';
end;

function TPolicy.Allow(const Destination: TDatagramEndpoint; Control: Boolean): Boolean;
begin
  Result:=(Destination.Address = '127.0.0.1') AND (Destination.Port >= 1024);
end;

procedure Run;
var
  Config: TRtspClientConfig;
  Router: TMediaRouter;
  Source: IMediaPublisher;
  Pull, Push: TRtspClient;
  Started: UInt64;
begin
  if NOT (ParamCount IN [2, 3]) OR ((ParamStr(1) <> 'tcp') AND (ParamStr(1) <> 'udp')) then
    raise Exception.Create('Expected tcp or udp and a loopback RTSP port [trusted CA file]');
  Config:=TRtspClientConfig.CreateDefault;
  Config.Endpoint:=TRtmpSocketEndpoint.Create('127.0.0.1', StrToInt(ParamStr(2)));
  Config.TCP:=ParamStr(1) = 'tcp';
  Config.TLS:=ParamCount = 3;
  Config.CAFile:=ParamStr(3);
  Config.UserName:=GetEnvironmentVariable('TRTMP_RTSP_USER');
  Config.Password:=GetEnvironmentVariable('TRTMP_RTSP_PASSWORD');
  Config.Policy:=TPolicy.Create;
  Router:=TMediaRouter.Create(TMediaRouteConfig.CreateDefault, TPolicy.Create);
  Pull:=nil;
  Push:=nil;
  try
    Source:=Router.Reserve('live/relay', '');
    Config.Path:='/live/test';
    Config.BasePort:=18800;
    Pull:=TRtspClient.Create(Config);
    Pull.Pull(Source);
    Config.Path:='/live/return';
    Config.BasePort:=18804;
    Push:=TRtspClient.Create(Config);
    Push.Push(Router.Subscribe('live/relay', ''));
    WriteLn('Ready');
    Flush(Output);
    Started:=RtmpGetTickCount64;
    repeat
      Pull.Pump;
      Push.Pump;
      Sleep(1);
    until RtmpGetTickCount64 - Started > 6500;
    WriteLn('Received=', Pull.Stream.Units, ' sent=', Push.Stream.Units);
    if (Pull.Stream.Units < 50) OR (Push.Stream.Units < 50) then
      raise Exception.Create('Insufficient RTSP media');
  finally
    Push.Free;
    Pull.Free;
    if Source <> nil then
      Router.Release('live/relay', Source.Generation);
    Router.Free;
  end;
end;

begin
  Run;
end.
