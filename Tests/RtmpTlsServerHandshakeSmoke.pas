program RtmpTlsServerHandshakeSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}
{$APPTYPE CONSOLE}

// A peer that is slow to finish its TLS handshake must not delay other
// clients, must be dropped at the handshake deadline, and must not hold up
// Stop. A listening port must not be shared with a second server.

uses
  {$IFDEF UNIX}
  {$IFDEF FPC}
  cthreads,
  {$ENDIF}
  {$ENDIF}
  Classes,
  SysUtils,
  TRTMP.Core.Compat,
  TRTMP.RTMP.Server,
  TRTMP.RTMP.Types,
  TRTMP.Transport,
  TRTMP.Transport.Native,
  TRTMP.Transport.Platform,
  TRTMP.Transport.TLS;

const
  HANDSHAKE_TIMEOUT_MS = 1500;

type
  // Sends an endless-looking ClientHello, one byte every 100 ms.
  TTricklePeer = class(TThread)
  private
    FClosedAfterMS: Integer;
    FConnection: IRtmpConnection;
    FStartedAt: UInt64;
  protected
    procedure Execute; override;
  public
    constructor Create(APort: Word);
    destructor Destroy; override;
    property ClosedAfterMS: Integer read FClosedAfterMS;
  end;

var
  GFailures: Integer = 0;

procedure Check(ACondition: Boolean; const AMessage: string);
begin
  if ACondition then
    WriteLn('  ok   ', AMessage)
  else
  begin
    WriteLn('  FAIL ', AMessage);
    Inc(GFailures);
  end;
end;

constructor TTricklePeer.Create(APort: Word);
var
  Factory: IRtmpTransportFactory;
begin
  inherited Create(True);
  FreeOnTerminate:=False;
  FClosedAfterMS:=-1;
  Factory:=TRtmpNativeTransportFactory.Create;
  FConnection:=Factory.CreateClientConnection(
    TRtmpSocketEndpoint.Create('127.0.0.1', APort), 2000);
  FStartedAt:=RtmpGetTickCount64;
end;

destructor TTricklePeer.Destroy;
begin
  Terminate;
  WaitFor;
  FConnection.Close;
  inherited Destroy;
end;

procedure TTricklePeer.Execute;
const
  // TLS record header (512-byte handshake record) and ClientHello prefix.
  HELLO: array[0..10] of Byte =
    ($16, $03, $01, $02, $00, $01, $00, $01, $FC, $03, $03);
var
  Incoming: array[0..255] of Byte;
  Index: Integer;
  Value: Byte;
begin
  Index:=0;
  try
    while NOT Terminated AND FConnection.Connected do
    begin
      Value:=0;
      if Index <= High(HELLO) then
        Value:=HELLO[Index];
      Inc(Index);
      FConnection.Send(Value, 1, 100);
      FConnection.Receive(Incoming[0], SizeOf(Incoming), 100);
    end;
  except
    // A reset is one of the ways the server may drop this peer.
    on ERtmpTransportError do;
  end;
  if NOT Terminated then
    FClosedAfterMS:=Integer(RtmpGetTickCount64 - FStartedAt);
end;

function ServerConfig(APort: Word; AHandshakeTimeoutMS: Integer): TRtmpServerConfig;
begin
  Result:=DefaultRtmpServerConfig;
  Result.BindAddress:='127.0.0.1';
  Result.Port:=APort;
  Result.MaxSessions:=2;
  Result.HandshakeTimeoutMS:=AHandshakeTimeoutMS;
  Result.Tls.Enabled:=True;
  Result.Tls.CertificateFile:=ParamStr(2);
  if ParamStr(3) <> '-' then
    Result.Tls.PrivateKeyFile:=ParamStr(3);
  Result.Tls.CertificatePassword:=ParamStr(4);
end;

// Connects over TLS and reads the server's reply to the RTMP handshake.
function TryClient(APort: Word; out AConnection: IRtmpConnection;
  out AError: string): Boolean;
var
  Buffer: array[0..3072] of Byte;
  Factory: IRtmpTlsTransportFactory;
  Offset: Integer;
  Options: TRtmpTlsClientOptions;
  Received: Integer;
begin
  Result:=False;
  AError:='';
  AConnection:=nil;
  try
    if NOT Supports(TRtmpPlatformTransportFactory.Create as IRtmpTransportFactory,
      IRtmpTlsTransportFactory, Factory) then
      raise Exception.Create('No TLS transport');
    Options:=TRtmpTlsClientOptions.CreateDefault;
    Options.VerifyPeer:=False;
    Options.ServerName:='127.0.0.1';
    AConnection:=Factory.CreateTlsClientConnection(
      TRtmpSocketEndpoint.Create('127.0.0.1', APort), Options, 1000);
    FillChar(Buffer, SizeOf(Buffer), 0);
    Buffer[0]:=3;
    if AConnection.Send(Buffer[0], 1537, 1000) <> 1537 then
      raise Exception.Create('C0/C1 send failed');
    Offset:=0;
    while Offset < SizeOf(Buffer) do
    begin
      Received:=AConnection.Receive(Buffer[Offset], SizeOf(Buffer) - Offset, 1000);
      if Received <= 0 then
        raise Exception.Create('RTMP handshake reply missing');
      Inc(Offset, Received);
    end;
    Result:=True;
  except
    on E: Exception do
      AError:=E.Message;
  end;
end;

procedure TestSlowPeer(APort: Word);
var
  ErrorText: string;
  First: IRtmpConnection;
  Peer: TTricklePeer;
  Second: IRtmpConnection;
  Server: TRtmpServer;
  Started: UInt64;
begin
  WriteLn('slow handshake peer');
  Server:=TRtmpServer.Create(ServerConfig(APort, HANDSHAKE_TIMEOUT_MS));
  try
    Server.MinLogLevel:=llError;
    Server.Start;
    Peer:=TTricklePeer.Create(APort);
    try
      Peer.Start;
      RtmpSleepMS(300);
      Started:=RtmpGetTickCount64;
      Check(TryClient(APort, First, ErrorText),
        'another client is served meanwhile ' + ErrorText);
      Check(RtmpGetTickCount64 - Started < 1000, 'without waiting for the slow peer');
      Check(Peer.ClosedAfterMS < 0, 'slow peer is given more than one accept poll');
      while (Peer.ClosedAfterMS < 0) AND
        (RtmpGetTickCount64 - Started < 5000) do
        RtmpSleepMS(20);
      Check((Peer.ClosedAfterMS >= HANDSHAKE_TIMEOUT_MS - 100) AND
        (Peer.ClosedAfterMS < HANDSHAKE_TIMEOUT_MS + 1000),
        Format('slow peer is dropped at the deadline (%d ms)', [Peer.ClosedAfterMS]));
    finally
      Peer.Free;
    end;
    // MaxSessions is two and First still holds one slot.
    RtmpSleepMS(200);
    Check(TryClient(APort, Second, ErrorText),
      'its session slot is released ' + ErrorText);
    if First <> nil then
      First.Close;
    if Second <> nil then
      Second.Close;
  finally
    Server.Free;
  end;
end;

procedure TestStopAndRestart(APort: Word);
var
  Client: IRtmpConnection;
  ErrorText: string;
  Peer: TTricklePeer;
  Server: TRtmpServer;
  Started: UInt64;
begin
  WriteLn('stop during a handshake');
  Server:=TRtmpServer.Create(ServerConfig(APort, 10000));
  try
    Server.MinLogLevel:=llError;
    Server.Start;
    Peer:=TTricklePeer.Create(APort);
    try
      Peer.Start;
      RtmpSleepMS(300);
      Check(TryClient(APort, Client, ErrorText), 'client connected ' + ErrorText);
      Started:=RtmpGetTickCount64;
      Server.Stop;
      Check(RtmpGetTickCount64 - Started < 1500, 'Stop does not wait for the handshake');
      // The server closed live connections itself, so the port has lingering
      // TCP state here. That must not prevent an immediate restart.
      ErrorText:='';
      try
        Server.Start;
      except
        on E: Exception do
          ErrorText:=E.Message;
      end;
      Check(ErrorText = '', 'server restarts on the same port ' + ErrorText);
    finally
      Peer.Free;
    end;
  finally
    Server.Free;
  end;
end;

procedure TestExclusivePort(APort: Word);
var
  First: TRtmpServer;
  Refused: Boolean;
  Second: TRtmpServer;
begin
  WriteLn('port ownership');
  First:=TRtmpServer.Create(ServerConfig(APort, 1000));
  Second:=TRtmpServer.Create(ServerConfig(APort, 1000));
  try
    First.MinLogLevel:=llError;
    Second.MinLogLevel:=llError;
    First.Start;
    Refused:=False;
    try
      Second.Start;
    except
      on ERtmpTransportError do
        Refused:=True;
    end;
    Check(Refused, 'a second server cannot bind the active port');
  finally
    Second.Free;
    First.Free;
  end;
end;

var
  Port: Integer;
begin
  try
    if (ParamCount < 3) OR NOT TryStrToInt(ParamStr(1), Port) then
      raise Exception.Create(
        'Usage: RtmpTlsServerHandshakeSmoke <port> <certificate> <private-key|-> [password]');
    TestSlowPeer(Word(Port));
    TestStopAndRestart(Word(Port));
    TestExclusivePort(Word(Port));
    if GFailures > 0 then
      raise Exception.CreateFmt('%d check(s) failed', [GFailures]);
    WriteLn('TLS_SERVER_HANDSHAKE_OK');
  except
    on E: Exception do
    begin
      WriteLn('TLS_SERVER_HANDSHAKE_ERROR ', E.Message);
      Halt(1);
    end;
  end;
end.
