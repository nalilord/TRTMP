unit TRTMP.Transport.Native;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SyncObjs,
  SysUtils,
  TRTMP.Transport;

type
  IRtmpNativeConnectionAccess = interface(IInterface)
    ['{DA76349B-D973-42B9-956F-B8064ACDA3D6}']
    function GetNativeHandle: NativeUInt;

    property NativeHandle: NativeUInt read GetNativeHandle;
  end;

  TRtmpNativeTransportFactory = class(TInterfacedObject,
    IRtmpTransportFactory, IRtmpCancelableTransportFactory)
  private
    FSendBufferBytes: Integer;
    FReceiveBufferBytes: Integer;
  public
    constructor Create; overload;
    // Socket requests in bytes, zero keeps the operating system default.
    constructor Create(ASendBufferBytes, AReceiveBufferBytes: Integer); overload;
    function CreateClientConnection(const ARemoteEndpoint: TRtmpSocketEndpoint;
      AConnectTimeoutMS: Integer): IRtmpConnection;
    function CreateClientConnectionCancelable(
      const ARemoteEndpoint: TRtmpSocketEndpoint; AConnectTimeoutMS: Integer;
      const ACancellation: IRtmpConnectCancellation): IRtmpConnection;
    function CreateListener(const ABindEndpoint: TRtmpSocketEndpoint;
      ABacklog: Integer): IRtmpListener;
    function Description: string;
  end;

implementation

{$IFDEF MSWINDOWS}
uses
  {$IFDEF FPC}
  Windows,
  WinSock2;
  {$ELSE}
  Winapi.Windows,
  Winapi.Winsock2;
  {$ENDIF}
{$ELSE}
uses
  BaseUnix,
  Sockets;
{$ENDIF}

type
  TRtmpSocketHandle =
  {$IFDEF MSWINDOWS}
    TSocket;
  {$ELSE}
    LongInt;
  {$ENDIF}

  TRtmpSockAddrIn =
  {$IFDEF MSWINDOWS}
    sockaddr_in;
  {$ELSE}
    TInetSockAddr;
  {$ENDIF}

  TRtmpSocketLen =
  {$IFDEF MSWINDOWS}
    Integer;
  {$ELSE}
    TSockLen;
  {$ENDIF}

const
  RTMP_INVALID_SOCKET =
  {$IFDEF MSWINDOWS}
    INVALID_SOCKET;
  {$ELSE}
    -1;
  {$ENDIF}

  {$IFDEF MSWINDOWS}
  RTMP_FIONBIO = -2147195266;
  {$ENDIF}

type
  TRtmpNativeConnection = class(TInterfacedObject, IRtmpConnection,
    IRtmpNativeConnectionAccess, IRtmpInterruptibleConnection)
  private
    FConnected: Boolean;
    FLocalEndpoint: TRtmpSocketEndpoint;
    FCloseLock: SyncObjs.TCriticalSection;
    FRemoteEndpoint: TRtmpSocketEndpoint;
    FSocket: TRtmpSocketHandle;
  public
    constructor Create(ASocket: TRtmpSocketHandle;
      const ALocalEndpoint, ARemoteEndpoint: TRtmpSocketEndpoint);
    destructor Destroy; override;

    procedure Close;
    procedure Interrupt;
    function GetConnected: Boolean;
    function GetLocalEndpoint: TRtmpSocketEndpoint;
    function GetNativeHandle: NativeUInt;
    function GetRemoteEndpoint: TRtmpSocketEndpoint;
    function Receive(var ABuffer; ACount: Integer; ATimeoutMS: Integer): Integer;
    function Send(const ABuffer; ACount: Integer; ATimeoutMS: Integer): Integer;
  end;

  TRtmpNativeListener = class(TInterfacedObject, IRtmpListener)
  private
    FBoundEndpoint: TRtmpSocketEndpoint;
    FListening: Boolean;
    FSocket: TRtmpSocketHandle;
  public
    constructor Create(ASocket: TRtmpSocketHandle;
      const ABoundEndpoint: TRtmpSocketEndpoint);
    destructor Destroy; override;

    function Accept(ATimeoutMS: Integer): IRtmpConnection;
    procedure Close;
    function GetBoundEndpoint: TRtmpSocketEndpoint;
    function GetListening: Boolean;
  end;

{$IFDEF MSWINDOWS}
var
  GSocketStartupDone: Boolean = False;
{$ENDIF}

procedure EnsureSocketsInitialized;
{$IFDEF MSWINDOWS}
var
  WsaData: TWSAData;
{$ENDIF}
begin
  {$IFDEF MSWINDOWS}
  if NOT GSocketStartupDone then
  begin
    if WSAStartup($0202, WsaData) <> 0 then
      raise ERtmpTransportError.Create('WSAStartup failed');
    GSocketStartupDone:=True;
  end;
  {$ENDIF}
end;

function LastSocketErrorCode: Integer;
begin
  {$IFDEF MSWINDOWS}
  Result:=WSAGetLastError;
  {$ELSE}
  Result:=SocketError;
  {$ENDIF}
end;

function WouldBlockError(AErrorCode: Integer): Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result:=(AErrorCode = WSAEWOULDBLOCK) OR (AErrorCode = WSAEINPROGRESS) OR
    (AErrorCode = WSAEALREADY);
  {$ELSE}
  Result:=(AErrorCode = ESysEWOULDBLOCK) OR (AErrorCode = ESysEINPROGRESS) OR
    (AErrorCode = ESysEALREADY) OR (AErrorCode = ESysEAGAIN);
  {$ENDIF}
end;

procedure CloseNativeSocket(var ASocket: TRtmpSocketHandle);
begin
  if ASocket = RTMP_INVALID_SOCKET then
    Exit;

  {$IFDEF MSWINDOWS}
  closesocket(ASocket);
  {$ELSE}
  fpclose(ASocket);
  {$ENDIF}
  ASocket:=RTMP_INVALID_SOCKET;
end;

procedure RaiseSocketError(const AOperation: string;
  AErrorCode: Integer = 0); forward;

// Allows a prompt server restart without letting two listeners share a port.
procedure ConfigureListenerAddress(ASocket: TRtmpSocketHandle);
var
  OptValue: LongInt;
begin
  OptValue:=1;
  {$IFDEF MSWINDOWS}
  // SO_REUSEADDR on Windows would let any process bind the active port and
  // receive its clients.
  if setsockopt(ASocket, SOL_SOCKET, Integer(SO_EXCLUSIVEADDRUSE), @OptValue,
    SizeOf(OptValue)) <> 0 then
    RaiseSocketError('set exclusive address use');
  {$ELSE}
  fpsetsockopt(ASocket, SOL_SOCKET, SO_REUSEADDR, @OptValue, SizeOf(OptValue));
  {$ENDIF}
end;

function SetBlockingMode(ASocket: TRtmpSocketHandle; ABlocking: Boolean): Boolean;
{$IFDEF MSWINDOWS}
var
  NonBlocking: u_long;
begin
  if ABlocking then
    NonBlocking:=0
  else
    NonBlocking:=1;
  Result:=ioctlsocket(ASocket, RTMP_FIONBIO, NonBlocking) = 0;
end;
{$ELSE}
var
  Flags: LongInt;
begin
  Flags:=fpfcntl(ASocket, F_GETFL, 0);
  if Flags < 0 then
    Exit(False);

  if ABlocking then
    Flags:=Flags AND NOT O_NONBLOCK
  else
    Flags:=Flags OR O_NONBLOCK;

  Result:=fpfcntl(ASocket, F_SETFL, Flags) = 0;
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
procedure AddSocket(ASocket: TRtmpSocketHandle; var ASet: TFDSet); inline;
begin
  {$IFDEF FPC}
  FD_SET(ASocket, ASet);
  {$ELSE}
  _FD_SET(ASocket, ASet);
  {$ENDIF}
end;
{$ENDIF}

function WaitForSocket(ASocket: TRtmpSocketHandle; ARead, AWrite: Boolean;
  ATimeoutMS: Integer): Boolean;
{$IFDEF MSWINDOWS}
var
  ReadSet: TFDSet;
  WriteSet: TFDSet;
  ExceptSet: TFDSet;
  ReadSetPtr: PFdSet;
  WriteSetPtr: PFdSet;
  ExceptSetPtr: PFdSet;
  TimeValue: timeval;
begin
  FD_ZERO(ReadSet);
  FD_ZERO(WriteSet);
  FD_ZERO(ExceptSet);
  ReadSetPtr:=nil;
  WriteSetPtr:=nil;
  ExceptSetPtr:=nil;

  if ARead then
  begin
    AddSocket(ASocket, ReadSet);
    ReadSetPtr:=@ReadSet;
  end;

  if AWrite then
  begin
    AddSocket(ASocket, WriteSet);
    WriteSetPtr:=@WriteSet;
    // Winsock reports a failed non-blocking connect (e.g. refused) only in the except set;
    // without it a refused connect waits for the full timeout. SO_ERROR then names the error.
    AddSocket(ASocket, ExceptSet);
    ExceptSetPtr:=@ExceptSet;
  end;

  TimeValue.tv_sec:=ATimeoutMS DIV 1000;
  TimeValue.tv_usec:=(ATimeoutMS MOD 1000) * 1000;
  Result:=select(0, ReadSetPtr, WriteSetPtr, ExceptSetPtr, @TimeValue) > 0;
end;
{$ELSE}
var
  ReadSet: TFDSet;
  WriteSet: TFDSet;
  ReadSetPtr: PFDSet;
  WriteSetPtr: PFDSet;
  TimeValue: TTimeVal;
begin
  fpFD_ZERO(ReadSet);
  fpFD_ZERO(WriteSet);
  ReadSetPtr:=nil;
  WriteSetPtr:=nil;

  if ARead then
  begin
    fpFD_SET(ASocket, ReadSet);
    ReadSetPtr:=@ReadSet;
  end;

  if AWrite then
  begin
    fpFD_SET(ASocket, WriteSet);
    WriteSetPtr:=@WriteSet;
  end;

  TimeValue.tv_sec:=ATimeoutMS DIV 1000;
  TimeValue.tv_usec:=(ATimeoutMS MOD 1000) * 1000;
  Result:=fpselect(ASocket + 1, ReadSetPtr, WriteSetPtr, nil, @TimeValue) > 0;
end;
{$ENDIF}

function GetSocketOptionError(ASocket: TRtmpSocketHandle): Integer;
var
  ErrorCode: Integer;
  OptionLen: TRtmpSocketLen;
begin
  ErrorCode:=0;
  OptionLen:=SizeOf(ErrorCode);
  {$IFDEF MSWINDOWS}
  if getsockopt(ASocket, SOL_SOCKET, SO_ERROR, @ErrorCode, OptionLen) <> 0 then
    Result:=LastSocketErrorCode
  else
    Result:=ErrorCode;
  {$ELSE}
  if fpgetsockopt(ASocket, SOL_SOCKET, SO_ERROR, @ErrorCode, @OptionLen) <> 0 then
    Result:=LastSocketErrorCode
  else
    Result:=ErrorCode;
  {$ENDIF}
end;

procedure RaiseSocketError(const AOperation: string; AErrorCode: Integer);
begin
  if AErrorCode = 0 then
    AErrorCode:=LastSocketErrorCode;
  raise ERtmpTransportError.CreateFmt('%s failed with socket error %d',
    [AOperation, AErrorCode]);
end;

function TryParseIPv4(const AAddress: string; out ABytes: array of Byte): Boolean;
var
  Parts: array[0..3] of string;
  PartIndex: Integer;
  I: Integer;
  Current: string;
  Value: Integer;
begin
  Result:=False;
  if Length(ABytes) < 4 then
    Exit;

  if (AAddress = '') OR SameText(AAddress, '0.0.0.0') OR (AAddress = '*') then
  begin
    ABytes[0]:=0;
    ABytes[1]:=0;
    ABytes[2]:=0;
    ABytes[3]:=0;
    Exit(True);
  end;

  if SameText(AAddress, 'localhost') then
  begin
    ABytes[0]:=127;
    ABytes[1]:=0;
    ABytes[2]:=0;
    ABytes[3]:=1;
    Exit(True);
  end;

  PartIndex:=0;
  Current:='';
  for I:=1 to Length(AAddress) do
  begin
    if AAddress[I] = '.' then
    begin
      if PartIndex > 3 then
        Exit(False);
      Parts[PartIndex]:=Current;
      Current:='';
      Inc(PartIndex);
    end
    else
      Current:=Current + AAddress[I];
  end;

  if PartIndex <> 3 then
    Exit(False);
  Parts[3]:=Current;

  for I:=0 to 3 do
  begin
    if NOT TryStrToInt(Parts[I], Value) then
      Exit(False);
    if (Value < 0) OR (Value > 255) then
      Exit(False);
    ABytes[I]:=Byte(Value);
  end;

  Result:=True;
end;

function EndpointToSockAddr(const AEndpoint: TRtmpSocketEndpoint;
  out ASockAddr: TRtmpSockAddrIn): Boolean;
var
  AddressBytes: array[0..3] of Byte;
begin
  FillChar(ASockAddr, SizeOf(ASockAddr), 0);
  Result:=TryParseIPv4(AEndpoint.Address, AddressBytes);
  if NOT Result then
    Exit;

  ASockAddr.sin_family:=AF_INET;
  ASockAddr.sin_port:=htons(AEndpoint.Port);
  Move(AddressBytes[0], ASockAddr.sin_addr, SizeOf(AddressBytes));
end;

function SockAddrToEndpoint(const ASockAddr: TRtmpSockAddrIn): TRtmpSocketEndpoint;
var
  AddressBytes: array[0..3] of Byte;
begin
  Move(ASockAddr.sin_addr, AddressBytes[0], SizeOf(AddressBytes));
  Result.Address:=Format('%d.%d.%d.%d',
    [AddressBytes[0], AddressBytes[1], AddressBytes[2], AddressBytes[3]]);
  Result.Port:=ntohs(ASockAddr.sin_port);
end;

function CreateNativeSocket: TRtmpSocketHandle;
begin
  EnsureSocketsInitialized;
  {$IFDEF MSWINDOWS}
  Result:=socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  {$ELSE}
  Result:=fpsocket(AF_INET, SOCK_STREAM, 0);
  {$ENDIF}
  if Result = RTMP_INVALID_SOCKET then
    RaiseSocketError('socket');
end;

function ConnectSocketWithTimeout(ASocket: TRtmpSocketHandle;
  const ARemoteEndpoint: TRtmpSocketEndpoint; ATimeoutMS: Integer;
  const ACancellation: IRtmpConnectCancellation): Boolean;
var
  SockAddr: TRtmpSockAddrIn;
  {$IFDEF MSWINDOWS}
  SockAddrAny: TSockAddr absolute SockAddr;
  {$ENDIF}
  ErrorCode: Integer;
  DeadlineMS: UInt64;
  RemainingMS: Integer;
begin
  if NOT EndpointToSockAddr(ARemoteEndpoint, SockAddr) then
    raise ERtmpTransportError.CreateFmt(
      'Only numeric IPv4 addresses or localhost are currently supported by the native backend: %s',
      [ARemoteEndpoint.Address]);

  if NOT SetBlockingMode(ASocket, False) then
    RaiseSocketError('set non-blocking connect mode');

  {$IFDEF MSWINDOWS}
  Result:=connect(ASocket, SockAddrAny, SizeOf(SockAddr)) = 0;
  {$ELSE}
  Result:=fpconnect(ASocket, @SockAddr, SizeOf(SockAddr)) = 0;
  {$ENDIF}

  if NOT Result then
  begin
    ErrorCode:=LastSocketErrorCode;
    if NOT WouldBlockError(ErrorCode) then
      RaiseSocketError('connect', ErrorCode);

    if ACancellation = nil then
    begin
      if NOT WaitForSocket(ASocket, False, True, ATimeoutMS) then
        Exit(False);
    end else
    begin
      DeadlineMS:=GetTickCount64 + UInt64(ATimeoutMS);
      repeat
        if ACancellation.IsCancelled then
          raise ERtmpTransportError.Create('Outbound TCP connect was cancelled');
        if GetTickCount64 >= DeadlineMS then
          Exit(False);
        RemainingMS:=Integer(DeadlineMS - GetTickCount64);
        if RemainingMS > 50 then
          RemainingMS:=50;
      until WaitForSocket(ASocket, False, True, RemainingMS);
    end;

    ErrorCode:=GetSocketOptionError(ASocket);
    if ErrorCode <> 0 then
      RaiseSocketError('connect', ErrorCode);

    Result:=True;
  end;

  if NOT SetBlockingMode(ASocket, True) then
    RaiseSocketError('restore blocking mode after connect');
end;

constructor TRtmpNativeConnection.Create(ASocket: TRtmpSocketHandle;
  const ALocalEndpoint, ARemoteEndpoint: TRtmpSocketEndpoint);
begin
  inherited Create;
  FCloseLock:=SyncObjs.TCriticalSection.Create;
  FSocket:=ASocket;
  FLocalEndpoint:=ALocalEndpoint;
  FRemoteEndpoint:=ARemoteEndpoint;
  FConnected:=ASocket <> RTMP_INVALID_SOCKET;
end;

destructor TRtmpNativeConnection.Destroy;
begin
  Close;
  FCloseLock.Free;
  inherited Destroy;
end;

procedure TRtmpNativeConnection.Close;
begin
  if FCloseLock = nil then
    Exit;
  FCloseLock.Acquire;
  try
    if NOT FConnected then
      Exit;
    FConnected:=False;
    CloseNativeSocket(FSocket);
  finally
    FCloseLock.Release;
  end;
end;

function TRtmpNativeConnection.GetConnected: Boolean;
begin
  Result:=FConnected;
end;

procedure TRtmpNativeConnection.Interrupt;
begin
  FCloseLock.Acquire;
  try
    if FSocket = RTMP_INVALID_SOCKET then
      Exit;
    {$IFDEF MSWINDOWS}
    shutdown(FSocket, SD_BOTH);
    {$ELSE}
    fpshutdown(FSocket, 2);
    {$ENDIF}
  finally
    FCloseLock.Release;
  end;
end;

function TRtmpNativeConnection.GetLocalEndpoint: TRtmpSocketEndpoint;
begin
  Result:=FLocalEndpoint;
end;

function TRtmpNativeConnection.GetNativeHandle: NativeUInt;
begin
  Result:=NativeUInt(FSocket);
end;

function TRtmpNativeConnection.GetRemoteEndpoint: TRtmpSocketEndpoint;
begin
  Result:=FRemoteEndpoint;
end;

function TRtmpNativeConnection.Receive(var ABuffer; ACount,
  ATimeoutMS: Integer): Integer;
begin
  if NOT FConnected then
    Exit(0);

  if NOT WaitForSocket(FSocket, True, False, ATimeoutMS) then
    Exit(0);

  {$IFDEF MSWINDOWS}
  Result:=recv(FSocket, ABuffer, ACount, 0);
  {$ELSE}
  Result:=fprecv(FSocket, @ABuffer, ACount, 0);
  {$ENDIF}

  if Result = 0 then
    Close
  else if Result < 0 then
  begin
    if WouldBlockError(LastSocketErrorCode) then
      Exit(0);
    Close;
    RaiseSocketError('recv');
  end;
end;

function TRtmpNativeConnection.Send(const ABuffer; ACount,
  ATimeoutMS: Integer): Integer;
begin
  if NOT FConnected then
    Exit(0);

  if NOT WaitForSocket(FSocket, False, True, ATimeoutMS) then
    Exit(0);

  {$IFDEF MSWINDOWS}
  {$IFDEF FPC}
  Result:=Winsock2.send(FSocket, ABuffer, ACount, 0);
  {$ELSE}
  Result:=Winapi.Winsock2.send(FSocket, ABuffer, ACount, 0);
  {$ENDIF}
  {$ELSE}
  Result:=fpsend(FSocket, @ABuffer, ACount, {$IFDEF LINUX}MSG_NOSIGNAL{$ELSE}0{$ENDIF});
  {$ENDIF}

  if Result < 0 then
  begin
    if WouldBlockError(LastSocketErrorCode) then
      Exit(0);
    Close;
    RaiseSocketError('send');
  end;
end;

constructor TRtmpNativeListener.Create(ASocket: TRtmpSocketHandle;
  const ABoundEndpoint: TRtmpSocketEndpoint);
begin
  inherited Create;
  FSocket:=ASocket;
  FBoundEndpoint:=ABoundEndpoint;
  FListening:=ASocket <> RTMP_INVALID_SOCKET;
end;

destructor TRtmpNativeListener.Destroy;
begin
  Close;
  inherited Destroy;
end;

function TRtmpNativeListener.Accept(ATimeoutMS: Integer): IRtmpConnection;
var
  ClientAddr: TRtmpSockAddrIn;
  ClientLen: TRtmpSocketLen;
  ClientSocket: TRtmpSocketHandle;
begin
  Result:=nil;
  if NOT FListening then
    Exit;

  if NOT WaitForSocket(FSocket, True, False, ATimeoutMS) then
    Exit;

  FillChar(ClientAddr, SizeOf(ClientAddr), 0);
  ClientLen:=SizeOf(ClientAddr);
  {$IFDEF MSWINDOWS}
  {$IFDEF FPC}
  ClientSocket:=Winsock2.accept(FSocket, PSockAddr(@ClientAddr), @ClientLen);
  {$ELSE}
  ClientSocket:=Winapi.Winsock2.accept(FSocket, PSockAddr(@ClientAddr), @ClientLen);
  {$ENDIF}
  {$ELSE}
  ClientSocket:=fpaccept(FSocket, @ClientAddr, @ClientLen);
  {$ENDIF}
  if ClientSocket = RTMP_INVALID_SOCKET then
    RaiseSocketError('accept');

  Result:=TRtmpNativeConnection.Create(ClientSocket, FBoundEndpoint,
    SockAddrToEndpoint(ClientAddr));
end;

procedure TRtmpNativeListener.Close;
begin
  if NOT FListening then
    Exit;

  FListening:=False;
  CloseNativeSocket(FSocket);
end;

function TRtmpNativeListener.GetBoundEndpoint: TRtmpSocketEndpoint;
begin
  Result:=FBoundEndpoint;
end;

function TRtmpNativeListener.GetListening: Boolean;
begin
  Result:=FListening;
end;

constructor TRtmpNativeTransportFactory.Create;
begin
  inherited Create;
end;

constructor TRtmpNativeTransportFactory.Create(ASendBufferBytes, AReceiveBufferBytes: Integer);
begin
  inherited Create;
  if (ASendBufferBytes < 0) OR (AReceiveBufferBytes < 0) then
    raise ERtmpTransportError.Create('Negative socket buffer size');
  FSendBufferBytes:=ASendBufferBytes;
  FReceiveBufferBytes:=AReceiveBufferBytes;
end;

procedure ConfigureSocketBuffers(ASocket: TRtmpSocketHandle; ASendBufferBytes, AReceiveBufferBytes: Integer);

  procedure SetSize(AOption, ASize: Integer; const AName: string);
  begin
    if ASize = 0 then
      Exit;
    {$IFDEF MSWINDOWS}
    if setsockopt(ASocket, SOL_SOCKET, AOption, @ASize, SizeOf(ASize)) <> 0 then
    {$ELSE}
    if fpsetsockopt(ASocket, SOL_SOCKET, AOption, @ASize, SizeOf(ASize)) <> 0 then
    {$ENDIF}
      RaiseSocketError(AName);
  end;

begin
  SetSize(SO_SNDBUF, ASendBufferBytes, 'set TCP send buffer');
  SetSize(SO_RCVBUF, AReceiveBufferBytes, 'set TCP receive buffer');
end;

function TRtmpNativeTransportFactory.CreateClientConnection(
  const ARemoteEndpoint: TRtmpSocketEndpoint; AConnectTimeoutMS: Integer): IRtmpConnection;
begin
  Result:=CreateClientConnectionCancelable(ARemoteEndpoint,
    AConnectTimeoutMS, nil);
end;

function TRtmpNativeTransportFactory.CreateClientConnectionCancelable(
  const ARemoteEndpoint: TRtmpSocketEndpoint; AConnectTimeoutMS: Integer;
  const ACancellation: IRtmpConnectCancellation): IRtmpConnection;
var
  SocketHandle: TRtmpSocketHandle;
begin
  if AConnectTimeoutMS < 1 then
    raise ERtmpTransportError.Create('TCP connect timeout must be positive');
  SocketHandle:=CreateNativeSocket;
  try
    if (ACancellation <> nil) AND ACancellation.IsCancelled then
      raise ERtmpTransportError.Create('Outbound TCP connect was cancelled');
    ConfigureSocketBuffers(SocketHandle, FSendBufferBytes, FReceiveBufferBytes);
    if NOT ConnectSocketWithTimeout(SocketHandle, ARemoteEndpoint,
      AConnectTimeoutMS, ACancellation) then
      raise ERtmpTransportError.CreateFmt('Connect timeout to %s:%d',
        [ARemoteEndpoint.Address, ARemoteEndpoint.Port]);
    if (ACancellation <> nil) AND ACancellation.IsCancelled then
      raise ERtmpTransportError.Create('Outbound TCP connect was cancelled');

    Result:=TRtmpNativeConnection.Create(SocketHandle,
      TRtmpSocketEndpoint.Create('0.0.0.0', 0), ARemoteEndpoint);
    SocketHandle:=RTMP_INVALID_SOCKET;
  finally
    CloseNativeSocket(SocketHandle);
  end;
end;

function TRtmpNativeTransportFactory.CreateListener(
  const ABindEndpoint: TRtmpSocketEndpoint; ABacklog: Integer): IRtmpListener;
var
  SocketHandle: TRtmpSocketHandle;
  SockAddr: TRtmpSockAddrIn;
  {$IFDEF MSWINDOWS}
  SockAddrAny: TSockAddr absolute SockAddr;
  {$ENDIF}
begin
  if NOT EndpointToSockAddr(ABindEndpoint, SockAddr) then
    raise ERtmpTransportError.CreateFmt(
      'Only numeric IPv4 addresses or localhost are currently supported by the native backend: %s',
      [ABindEndpoint.Address]);

  SocketHandle:=CreateNativeSocket;
  try
    ConfigureSocketBuffers(SocketHandle, FSendBufferBytes, FReceiveBufferBytes);
    ConfigureListenerAddress(SocketHandle);

    {$IFDEF MSWINDOWS}
    if bind(SocketHandle, SockAddrAny, SizeOf(SockAddr)) <> 0 then
      RaiseSocketError('bind');
    if listen(SocketHandle, ABacklog) <> 0 then
      RaiseSocketError('listen');
    {$ELSE}
    if fpbind(SocketHandle, @SockAddr, SizeOf(SockAddr)) <> 0 then
      RaiseSocketError('bind');
    if fplisten(SocketHandle, ABacklog) <> 0 then
      RaiseSocketError('listen');
    {$ENDIF}

    Result:=TRtmpNativeListener.Create(SocketHandle, ABindEndpoint);
    SocketHandle:=RTMP_INVALID_SOCKET;
  finally
    CloseNativeSocket(SocketHandle);
  end;
end;

function TRtmpNativeTransportFactory.Description: string;
begin
  {$IFDEF MSWINDOWS}
  Result:='native WinSock transport';
  {$ELSE}
  Result:='native POSIX transport';
  {$ENDIF}
end;

end.
