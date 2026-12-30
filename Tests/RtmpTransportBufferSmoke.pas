program RtmpTransportBufferSmoke;

{$IFDEF FPC}{$MODE DELPHI}{$H+}{$ENDIF}
{$IFNDEF FPC}{$APPTYPE CONSOLE}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads, Sockets,{$ENDIF}
  {$IFDEF MSWINDOWS}
    {$IFDEF FPC}Windows, WinSock2,{$ELSE}Winapi.Windows, Winapi.Winsock2,{$ENDIF}
  {$ENDIF}
  SysUtils, TRTMP.Transport, TRTMP.Transport.Native, TRTMP.Transport.Platform;

procedure Check(ACondition: Boolean; const AMessage: string);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function BufferSize(const AConnection: IRtmpConnection; AOption: Integer): Integer;
var
  Access: IRtmpNativeConnectionAccess;
  Size: {$IFDEF MSWINDOWS}Integer{$ELSE}TSockLen{$ENDIF};
begin
  Check(Supports(AConnection, IRtmpNativeConnectionAccess, Access), 'Native handle missing');
  Size:=SizeOf(Result);
  Result:=0;
  {$IFDEF MSWINDOWS}
  Check(getsockopt(TSocket(Access.NativeHandle), SOL_SOCKET, AOption, @Result, Size) = 0, 'getsockopt failed');
  {$ELSE}
  Check(fpgetsockopt(LongInt(Access.NativeHandle), SOL_SOCKET, AOption, @Result, @Size) = 0, 'fpgetsockopt failed');
  {$ENDIF}
  Check((Size = SizeOf(Result)) AND (Result > 0), 'Invalid socket buffer size');
end;

procedure RejectNegative(ASend, AReceive: Integer);
var
  Factory: IRtmpTransportFactory;
begin
  try
    Factory:=TRtmpPlatformTransportFactory.Create(ASend, AReceive);
  except
    on ERtmpTransportError do
      Exit;
  end;
  Check(Factory = nil, 'Negative buffer size accepted');
end;

procedure Run(ASize: Integer; out ASend, AReceive: Integer);
var
  Factory: IRtmpTransportFactory;
  Endpoint: TRtmpSocketEndpoint;
  Listener: IRtmpListener;
  Sender, Peer: IRtmpConnection;
  I: Integer;
begin
  Endpoint:=TRtmpSocketEndpoint.Create('127.0.0.1', StrToIntDef(ParamStr(1), 31971));
  if ASize = 0 then
    Factory:=TRtmpPlatformTransportFactory.Create
  else
    Factory:=TRtmpPlatformTransportFactory.Create(0, ASize);
  Listener:=Factory.CreateListener(Endpoint, 2);
  Factory:=TRtmpPlatformTransportFactory.Create(ASize, 0);
  for I:=1 to 2 do
  begin
    Sender:=Factory.CreateClientConnection(Endpoint, 2000);
    Peer:=Listener.Accept(2000);
    Check(Peer <> nil, 'Client connection missing');
    ASend:=BufferSize(Sender, SO_SNDBUF);
    AReceive:=BufferSize(Peer, SO_RCVBUF);
    if ASize > 0 then
    begin
      Check(ASend >= ASize, 'Small send buffer');
      Check(AReceive >= ASize, 'Small receive buffer');
    end;
    Writeln('requested=', ASize, ' send=', ASend, ' receive=', AReceive);
    Sender.Close;
    Peer.Close;
  end;
  Listener.Close;
end;

var
  SmallSend, SmallReceive, SendSize, ReceiveSize: Integer;
begin
  RejectNegative(-1, 0);
  RejectNegative(0, -1);
  Run(0, SendSize, ReceiveSize);
  Run(16 * 1024, SmallSend, SmallReceive);
  Run(64 * 1024, SendSize, ReceiveSize);
  // Platforms account for buffer space differently. Compare the requests.
  Check(SendSize > SmallSend, 'Outbound buffer request ignored');
  Check(ReceiveSize > SmallReceive, 'Listener buffer request ignored');
  Writeln('RtmpTransportBufferSmoke: PASS');
end.
