unit TRTMP.Transport;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils;

type
  ERtmpTransportError = class(Exception);

  TRtmpSocketEndpoint = record
    Address: string;
    Port: Word;
    class function Create(const AAddress: string; APort: Word): TRtmpSocketEndpoint; static;
  end;

  IRtmpConnection = interface(IInterface)
    ['{27D0697A-59B4-4611-95DE-51D71033D2FC}']
    procedure Close;
    function GetConnected: Boolean;
    function GetLocalEndpoint: TRtmpSocketEndpoint;
    function GetRemoteEndpoint: TRtmpSocketEndpoint;
    function Receive(var ABuffer; ACount: Integer; ATimeoutMS: Integer): Integer;
    function Send(const ABuffer; ACount: Integer; ATimeoutMS: Integer): Integer;

    property Connected: Boolean read GetConnected;
    property LocalEndpoint: TRtmpSocketEndpoint read GetLocalEndpoint;
    property RemoteEndpoint: TRtmpSocketEndpoint read GetRemoteEndpoint;
  end;

  IRtmpListener = interface(IInterface)
    ['{C8454E64-3D2E-439B-B1A7-AB893DD8F6E7}']
    function Accept(ATimeoutMS: Integer): IRtmpConnection;
    procedure Close;
    function GetBoundEndpoint: TRtmpSocketEndpoint;
    function GetListening: Boolean;

    property BoundEndpoint: TRtmpSocketEndpoint read GetBoundEndpoint;
    property Listening: Boolean read GetListening;
  end;

  // Wakes in-flight I/O without freeing connection or TLS state.
  IRtmpInterruptibleConnection = interface(IInterface)
    ['{F4DDA236-3F11-463A-BA11-8D6957CEE7C1}']
    procedure Interrupt;
  end;

  IRtmpTransportFactory = interface(IInterface)
    ['{FFCA3299-136E-455E-B25F-E75D6E91495E}']
    function CreateClientConnection(const ARemoteEndpoint: TRtmpSocketEndpoint;
      AConnectTimeoutMS: Integer): IRtmpConnection;
    function CreateListener(const ABindEndpoint: TRtmpSocketEndpoint;
      ABacklog: Integer): IRtmpListener;
    function Description: string;
  end;

  IRtmpConnectCancellation = interface(IInterface)
    ['{9A62EA29-A8F4-4BCE-A884-E978DF3C6432}']
    function IsCancelled: Boolean;
  end;

  IRtmpCancelableTransportFactory = interface(IInterface)
    ['{05603964-5208-4C6C-A6F8-2B3D94E57270}']
    function CreateClientConnectionCancelable(
      const ARemoteEndpoint: TRtmpSocketEndpoint; AConnectTimeoutMS: Integer;
      const ACancellation: IRtmpConnectCancellation): IRtmpConnection;
  end;

  // Implemented by accepted connections whose secure handshake is still pending.
  // ATimeoutMS bounds the whole handshake; a nonpositive value disables the
  // deadline. ACancellation may be nil. Raises after closing the connection if
  // the handshake does not complete.
  IRtmpServerHandshake = interface(IInterface)
    ['{B0D7C5B4-5E0E-4F0C-9C52-6A1B7F7E2D18}']
    procedure CompleteHandshake(ATimeoutMS: Integer;
      const ACancellation: IRtmpConnectCancellation);
  end;

  // Implemented by secure listeners. Unlike Accept, AcceptPending never waits
  // for the peer, so one accept thread can serve every client. The caller must
  // complete IRtmpServerHandshake before using the connection for I/O.
  IRtmpPendingHandshakeListener = interface(IInterface)
    ['{3F0B8F0E-7C0A-4C39-8B5B-0E2F1D6A9C47}']
    function AcceptPending(ATimeoutMS: Integer): IRtmpConnection;
  end;

  TRtmpNullTransportFactory = class(TInterfacedObject, IRtmpTransportFactory)
  public
    function CreateClientConnection(const ARemoteEndpoint: TRtmpSocketEndpoint;
      AConnectTimeoutMS: Integer): IRtmpConnection;
    function CreateListener(const ABindEndpoint: TRtmpSocketEndpoint;
      ABacklog: Integer): IRtmpListener;
    function Description: string;
  end;

implementation

class function TRtmpSocketEndpoint.Create(const AAddress: string;
  APort: Word): TRtmpSocketEndpoint;
begin
  Result.Address:=AAddress;
  Result.Port:=APort;
end;

function TRtmpNullTransportFactory.CreateClientConnection(
  const ARemoteEndpoint: TRtmpSocketEndpoint; AConnectTimeoutMS: Integer): IRtmpConnection;
begin
  Result:=nil;
  raise ERtmpTransportError.CreateFmt(
    'No transport factory implementation is installed for outbound connection to %s:%d',
    [ARemoteEndpoint.Address, ARemoteEndpoint.Port]);
end;

function TRtmpNullTransportFactory.CreateListener(
  const ABindEndpoint: TRtmpSocketEndpoint; ABacklog: Integer): IRtmpListener;
begin
  Result:=nil;
  raise ERtmpTransportError.CreateFmt(
    'No transport factory implementation is installed for listener bind %s:%d',
    [ABindEndpoint.Address, ABindEndpoint.Port]);
end;

function TRtmpNullTransportFactory.Description: string;
begin
  Result:='unassigned transport factory';
end;

end.
