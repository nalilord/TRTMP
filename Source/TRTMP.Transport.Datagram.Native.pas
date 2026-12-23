unit TRTMP.Transport.Datagram.Native;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  TRTMP.Transport.Datagram;

type
  TNativeDatagramFactory = class(TInterfacedObject, IDatagramFactory)
    function Bind(const Local: TDatagramEndpoint): IDatagramSocket;
  end;

function NumericAddress(const Address: string; out Canonical: string; out IPv6: Boolean): Boolean;

implementation

uses
  SysUtils, SyncObjs, TRTMP.Core.Compat, TRTMP.Transport,
  {$IFDEF MSWINDOWS}Winapi.Winsock2;{$ELSE}BaseUnix, Sockets;{$ENDIF}

const
  {$IFDEF MSWINDOWS}
  SocketLib = 'ws2_32.dll';
  Family6 = 23;
  Readable = $100;
  {$ELSE}
  SocketLib = 'c';
  Family6 = 10;
  Readable = 1;
  {$ENDIF}

type
  THandleUDP = {$IFDEF MSWINDOWS}NativeInt{$ELSE}Integer{$ENDIF};
  TAddress = packed record
    Family, Port: Word;
    IPv4OrFlow: UInt32;
    IPv6: array[0..15] of Byte;
    Scope: UInt32;
  end;
  TPoll = record
    Handle: THandleUDP;
    Events, Returned: SmallInt;
  end;

  TDatagram = class(TInterfacedObject, IDatagramSocket)
  private
    FLock: TCriticalSection;
    FHandle: THandleUDP;
    FLocal: TDatagramEndpoint;
    FFamily: Word;
    FInterrupted: Boolean;
    {$IFDEF MSWINDOWS}
    FStarted: Boolean;
    {$ENDIF}
    function TryRead(out Source: TDatagramEndpoint; var Data: TBytes; Capacity: Integer;
      out Status: TDatagramStatus): Boolean;
  public
    constructor Create(const Local: TDatagramEndpoint);
    destructor Destroy; override;
    function LocalEndpoint: TDatagramEndpoint;
    procedure SendTo(const Destination: TDatagramEndpoint; const Data: TBytes);
    function ReceiveFrom(out Source: TDatagramEndpoint; out Data: TBytes;
      Capacity: Integer; TimeoutMS: Cardinal): TDatagramStatus;
    procedure Interrupt;
    procedure Close;
  end;

// Windows x64 and Linux x86-64 use distinct address family constants
// but the same sockaddr_in and sockaddr_in6 field offsets.
function ParseIP(Family: Integer; Text: PAnsiChar; Address: Pointer): Integer; cdecl;
  external SocketLib name 'inet_pton';
function FormatIP(Family: Integer; Address: Pointer; Text: PAnsiChar; Size: NativeUInt): PAnsiChar; cdecl;
  external SocketLib name 'inet_ntop';
function BindUDP(S: THandleUDP; var A: TAddress; Size: Integer): Integer; cdecl;
  external SocketLib name 'bind';
function GetAddress(S: THandleUDP; var A: TAddress; var Size: Integer): Integer; cdecl;
  external SocketLib name 'getsockname';
function SendUDP(S: THandleUDP; Buffer: Pointer; Size: NativeInt; Flags: Integer;
  var A: TAddress; AddressSize: Integer): NativeInt; cdecl; external SocketLib name 'sendto';
{$IFDEF MSWINDOWS}
function ReceiveUDP(S: THandleUDP; Buffer: Pointer; Size: Integer; Flags: Integer;
  var A: TAddress; var AddressSize: Integer): Integer; cdecl; external SocketLib name 'recvfrom';
{$ENDIF}
function PollUDP(var P: TPoll; Count: NativeUInt; Timeout: Integer): Integer; cdecl;
  external SocketLib name {$IFDEF MSWINDOWS}'WSAPoll'{$ELSE}'poll'{$ENDIF};

function PortOrder(Value: Word): Word;
begin
  Result:=(Value SHR 8) OR ((Value AND 255) SHL 8);
end;

function AddressOf(const Endpoint: TDatagramEndpoint; out A: TAddress): Integer;
var
  Text: AnsiString;
  I: Integer;
begin
  Result:=0;
  A:=Default(TAddress);
  if (Length(Endpoint.Address) = 0) OR (Length(Endpoint.Address) > 45) then
    Exit;
  for I:=1 to Length(Endpoint.Address) do
    if NOT CharInSet(Endpoint.Address[I], ['0'..'9','a'..'f','A'..'F',':','.']) then
      Exit;
  Text:=AnsiString(Endpoint.Address);
  A.Port:=PortOrder(Endpoint.Port);
  if ParseIP(2, PAnsiChar(Text), @A.IPv4OrFlow) = 1 then
  begin
    A.Family:=2;
    Exit(16);
  end;
  if ParseIP(Family6, PAnsiChar(Text), @A.IPv6[0]) = 1 then
  begin
    A.Family:=Family6;
    Exit(28);
  end;
end;

function EndpointOf(var A: TAddress): TDatagramEndpoint;
var
  Buffer: array[0..63] of AnsiChar;
  Addr: Pointer;
begin
  if A.Family = Family6 then
    Addr:=@A.IPv6[0]
  else
    Addr:=@A.IPv4OrFlow;
  if FormatIP(A.Family, Addr, @Buffer[0], SizeOf(Buffer)) = nil then
    raise ERtmpTransportError.Create('Cannot format UDP address');
  Result.Address:=string(PAnsiChar(@Buffer[0]));
  Result.Port:=PortOrder(A.Port);
end;

function NumericAddress(const Address: string; out Canonical: string; out IPv6: Boolean): Boolean;
var
  A: TAddress;
begin
  Result:=AddressOf(TDatagramEndpoint.Create(Address, 0), A) <> 0;
  IPv6:=A.Family = Family6;
  if Result then
    Canonical:=EndpointOf(A).Address
  else
    Canonical:='';
end;

function TNativeDatagramFactory.Bind(const Local: TDatagramEndpoint): IDatagramSocket;
begin
  Result:=TDatagram.Create(Local);
end;

constructor TDatagram.Create(const Local: TDatagramEndpoint);
var
  A: TAddress;
  Size, One: Integer;
  {$IFDEF MSWINDOWS}
  Startup: TWSAData;
  Mode: u_long;
  {$ENDIF}
begin
  inherited Create;
  FHandle:=-1;
  FLock:=TCriticalSection.Create;
  {$IFDEF MSWINDOWS}
  FStarted:=WSAStartup($0202, Startup) = 0;
  if NOT FStarted then
    raise ERtmpTransportError.Create('WinSock initialization failed');
  {$ENDIF}
  Size:=AddressOf(Local, A);
  if Size = 0 then
    raise ERtmpTransportError.Create('Expected numeric UDP bind address');
  FFamily:=A.Family;
  One:=1;
  {$IFDEF MSWINDOWS}
  FHandle:=THandleUDP(socket(FFamily, SOCK_DGRAM, IPPROTO_UDP));
  Mode:=1;
  if (FHandle = -1) OR (ioctlsocket(FHandle, -2147195266, Mode) <> 0) OR
    (setsockopt(FHandle, SOL_SOCKET, Integer(SO_EXCLUSIVEADDRUSE), @One, SizeOf(One)) <> 0) then
    raise ERtmpTransportError.Create('Cannot open UDP socket');
  {$ELSE}
  FHandle:=fpSocket(FFamily, SOCK_DGRAM, IPPROTO_UDP);
  if (FHandle < 0) OR (fpFcntl(FHandle, F_SETFL, O_NONBLOCK) <> 0) OR
    ((FFamily = Family6) AND (fpSetSockOpt(FHandle, IPPROTO_IPV6, IPV6_V6ONLY, @One, SizeOf(One)) <> 0)) then
    raise ERtmpTransportError.Create('Cannot open UDP socket');
  {$ENDIF}
  if BindUDP(FHandle, A, Size) <> 0 then
    raise ERtmpTransportError.Create('UDP bind failed');
  if GetAddress(FHandle, A, Size) <> 0 then
    raise ERtmpTransportError.Create('UDP endpoint unavailable');
  FLocal:=EndpointOf(A);
end;

destructor TDatagram.Destroy;
begin
  if FLock <> nil then
    Close;
  FLock.Free;
  {$IFDEF MSWINDOWS}
  if FStarted then
    WSACleanup;
  {$ENDIF}
  inherited Destroy;
end;

function TDatagram.LocalEndpoint: TDatagramEndpoint;
begin
  Result:=FLocal;
end;

procedure TDatagram.Interrupt;
begin
  FLock.Acquire;
  try
    FInterrupted:=True;
  finally
    FLock.Release;
  end;
end;

procedure TDatagram.Close;
begin
  FLock.Acquire;
  try
    if FHandle <> -1 then
    begin
      {$IFDEF MSWINDOWS}
      closesocket(FHandle);
      {$ELSE}
      fpClose(FHandle);
      {$ENDIF}
      FHandle:=-1;
    end;
  finally
    FLock.Release;
  end;
end;

procedure TDatagram.SendTo(const Destination: TDatagramEndpoint; const Data: TBytes);
var
  A: TAddress;
  Size: Integer;
begin
  Size:=AddressOf(Destination, A);
  if (Size = 0) OR (Destination.Port = 0) OR (A.Family <> FFamily) OR (Length(Data) > 65507) then
    raise ERtmpTransportError.Create('Invalid UDP destination or size');
  FLock.Acquire;
  try
    if (FHandle = -1) OR (SendUDP(FHandle, Pointer(Data), Length(Data), 0, A, Size) <> Length(Data)) then
      raise ERtmpTransportError.Create('UDP send failed');
  finally
    FLock.Release;
  end;
end;

function TDatagram.TryRead(out Source: TDatagramEndpoint; var Data: TBytes; Capacity: Integer;
  out Status: TDatagramStatus): Boolean;
var
  A: TAddress;
  Size, N, Code: Integer;
begin
  Result:=True;
  if FHandle = -1 then
    Status:=dsClosed
  else if FInterrupted then
  begin
    FInterrupted:=False;
    Status:=dsInterrupted;
  end else
  begin
    Size:=SizeOf(A);
    {$IFDEF MSWINDOWS}
    N:=ReceiveUDP(FHandle, @Data[0], Capacity + 1, 0, A, Size);
    {$ELSE}
    N:=fpRecvFrom(FHandle, @Data[0], Capacity + 1, 0, @A, @Size);
    {$ENDIF}
    if N < 0 then
    begin
      {$IFDEF MSWINDOWS}
      Code:=WSAGetLastError;
      if Code = WSAEWOULDBLOCK then
        Exit(False);
      if Code = WSAECONNRESET then
      begin
        Status:=dsUnreachable;
        Exit;
      end;
      if Code = WSAEMSGSIZE then
        N:=Capacity + 1
      else
        raise ERtmpTransportError.Create('UDP receive failed');
      {$ELSE}
      Code:=SocketError;
      if (Code = ESysEAGAIN) OR (Code = ESysEINTR) then
        Exit(False);
      if Code = ESysECONNREFUSED then
      begin
        Status:=dsUnreachable;
        Exit;
      end;
      raise ERtmpTransportError.Create('UDP receive failed');
      {$ENDIF}
    end;
    Source:=EndpointOf(A);
    if N > Capacity then
      Status:=dsTruncated
    else
    begin
      SetLength(Data, N);
      Status:=dsReceived;
    end;
  end;
end;

function TDatagram.ReceiveFrom(out Source: TDatagramEndpoint; out Data: TBytes;
  Capacity: Integer; TimeoutMS: Cardinal): TDatagramStatus;
var
  Start, Elapsed: UInt64;
  P: TPoll;
  Wait: Integer;
begin
  if (Capacity < 1) OR (Capacity > 65535) then
    raise ERtmpTransportError.Create('Invalid UDP receive capacity');
  Start:=RtmpGetTickCount64;
  Source:=Default(TDatagramEndpoint);
  SetLength(Data, Capacity + 1);
  P.Events:=Readable;
  repeat
    FLock.Acquire;
    try
      if TryRead(Source, Data, Capacity, Result) then
        Break;
      P.Handle:=FHandle;
    finally
      FLock.Release;
    end;
    Elapsed:=RtmpGetTickCount64 - Start;
    if Elapsed >= TimeoutMS then
    begin
      Result:=dsTimeout;
      Break;
    end;
    Wait:=10;
    if TimeoutMS - Elapsed < 10 then
      Wait:=Integer(TimeoutMS - Elapsed);
    // Poll never consumes data. Recheck ownership under lock before reading.
    PollUDP(P, 1, Wait);
  until False;
  if Result <> dsReceived then
    Data:=nil;
end;

end.
