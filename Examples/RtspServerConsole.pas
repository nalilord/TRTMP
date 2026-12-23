program RtspServerConsole;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  SysUtils, TRTMP.Core.Compat, TRTMP.Core.Routing, TRTMP.Transport, TRTMP.Transport.Platform,
  TRTMP.Transport.TLS,
  TRTMP.Transport.Datagram, TRTMP.RTP.Datagram, TRTMP.RTSP.Server;

type
  TPolicy = class(TInterfacedObject, IMediaAuthorizer, IRtpDestinationPolicy)
    function Allow(Action: TMediaAction; const Path, Credential: string): Boolean; overload;
    function Allow(const Destination: TDatagramEndpoint; Control: Boolean): Boolean; overload;
  end;

function TPolicy.Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
begin
  Result:=(Path = 'live/test') OR (Path = 'live/return');
end;

function TPolicy.Allow(const Destination: TDatagramEndpoint; Control: Boolean): Boolean;
begin
  Result:=(Destination.Address = '127.0.0.1') AND (Destination.Port >= 1024);
end;

procedure Run;
var
  Factory: IRtmpTransportFactory;
  TLS: IRtmpTlsTransportFactory;
  Options: TRtmpTlsServerOptions;
  Pending: IRtmpPendingHandshakeListener;
  Endpoint: TRtmpSocketEndpoint;
  Listener: IRtmpListener;
  Router: TMediaRouter;
  Config: TRtspServerConfig;
  Sessions: array[0..15] of TRtspServerSession;
  Socket: IRtmpConnection;
  I, FreeSlot, Port: Integer;
  Deadline: UInt64;
begin
  if NOT (ParamCount IN [2, 4]) then
    raise Exception.Create('Expected control port and run duration in seconds [certificate key]');
  Port:=StrToInt(ParamStr(1));
  if (Port < 1024) OR (Port > 65535) then
    raise Exception.Create('Invalid port');
  Deadline:=RtmpGetTickCount64 + UInt64(StrToInt(ParamStr(2))) * 1000;
  Config:=TRtspServerConfig.CreateDefault;
  if GetEnvironmentVariable('TRTMP_RTSP_SHORT_TIMEOUT') = '1' then
    Config.TimeoutMS:=1000;
  Config.Root:='rtsp://127.0.0.1:' + IntToStr(Port);
  Config.Policy:=TPolicy.Create;
  Factory:=TRtmpPlatformTransportFactory.Create;
  Endpoint:=TRtmpSocketEndpoint.Create('127.0.0.1', Port);
  Config.TLS:=ParamCount = 4;
  if Config.TLS then
  begin
    Config.Root:='rtsps://127.0.0.1:' + IntToStr(Port);
    Options:=TRtmpTlsServerOptions.CreateDefault;
    Options.Enabled:=True;
    Options.CertificateFile:=ParamStr(3);
    if ParamStr(4) <> '-' then
      Options.PrivateKeyFile:=ParamStr(4);
    TLS:=Factory AS IRtmpTlsTransportFactory;
    Listener:=TLS.CreateTlsListener(Endpoint, 16, Options);
    Pending:=Listener AS IRtmpPendingHandshakeListener;
  end else
    Listener:=Factory.CreateListener(Endpoint, 16);
  FillChar(Sessions, SizeOf(Sessions), 0);
  Router:=TMediaRouter.Create(TMediaRouteConfig.CreateDefault, TPolicy.Create);
  try
    WriteLn('Ready');
    Flush(Output);
    repeat
      FreeSlot:=-1;
      for I:=0 to High(Sessions) do
      begin
        if Sessions[I] <> nil then
          try
            if NOT Sessions[I].Pump then
              FreeAndNil(Sessions[I]);
          except
            on E: Exception do
            begin
              WriteLn('Session closed ', E.ClassName);
              Flush(Output);
              FreeAndNil(Sessions[I]);
            end;
          end;
        if Sessions[I] = nil then
          FreeSlot:=I;
      end;
      if Config.TLS then
        Socket:=Pending.AcceptPending(1)
      else
        Socket:=Listener.Accept(1);
      if Socket <> nil then
      begin
        if FreeSlot < 0 then
          Socket.Close
        else
        begin
          if Config.TLS then
          begin
            try
              (Socket AS IRtmpServerHandshake).CompleteHandshake(1500, nil);
            except
              Socket.Close;
              Continue;
            end;
          end else
            Config.BasePort:=18900 + FreeSlot * 4;
          Sessions[FreeSlot]:=TRtspServerSession.Create(Router, Socket, Config);
        end;
        Socket:=nil;
      end;
    until RtmpGetTickCount64 >= Deadline;
  finally
    for I:=0 to High(Sessions) do
      Sessions[I].Free;
    Router.Free;
    Listener.Close;
  end;
end;

begin
  Run;
end.
