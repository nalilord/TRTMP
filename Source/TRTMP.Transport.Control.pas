unit TRTMP.Transport.Control;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  TRTMP.Transport;

function ControlFactory: IRtmpTransportFactory;
function ConnectControl(const Factory: IRtmpTransportFactory; const Endpoint: TRtmpSocketEndpoint;
  Secure: Boolean; const CAFile: string; TimeoutMS: Integer;
  const Cancellation: IRtmpConnectCancellation): IRtmpConnection;
function ControlWait(TimeoutMS: Integer; const Cancellation: IRtmpConnectCancellation): Integer;

implementation

uses
  TRTMP.Transport.TLS,
  {$IFDEF MSWINDOWS}
  TRTMP.Transport.TLS.SChannel;
  {$ELSE}
  TRTMP.Transport.Platform;
  {$ENDIF}

function ControlFactory: IRtmpTransportFactory;
begin
  {$IFDEF MSWINDOWS}
  Result:=TRtmpControlSChannelFactory.Create;
  {$ELSE}
  Result:=TRtmpPlatformTransportFactory.Create;
  {$ENDIF}
end;

function ControlWait(TimeoutMS: Integer; const Cancellation: IRtmpConnectCancellation): Integer;
begin
  Result:=TimeoutMS;
  if Cancellation = nil then
    Exit;
  if Cancellation.IsCancelled then
    raise ERtmpTransportError.Create('Control connection cancelled');
  if Result > 50 then
    Result:=50;
end;

function ConnectControl(const Factory: IRtmpTransportFactory; const Endpoint: TRtmpSocketEndpoint;
  Secure: Boolean; const CAFile: string; TimeoutMS: Integer;
  const Cancellation: IRtmpConnectCancellation): IRtmpConnection;
var
  Options: TRtmpTlsClientOptions;
begin
  ControlWait(TimeoutMS, Cancellation);
  if Secure then
  begin
    Options:=TRtmpTlsClientOptions.CreateDefault;
    Options.ServerName:=Endpoint.Address;
    Options.CAFile:=CAFile;
    if Cancellation = nil then
      Result:=(Factory AS IRtmpTlsTransportFactory).CreateTlsClientConnection(Endpoint, Options, TimeoutMS)
    else
      Result:=(Factory AS IRtmpCancelableTlsTransportFactory).CreateTlsClientConnectionCancelable(
        Endpoint, Options, TimeoutMS, Cancellation);
  end else if Cancellation = nil then
    Result:=Factory.CreateClientConnection(Endpoint, TimeoutMS)
  else
    Result:=(Factory AS IRtmpCancelableTransportFactory).CreateClientConnectionCancelable(
      Endpoint, TimeoutMS, Cancellation);
end;

end.
