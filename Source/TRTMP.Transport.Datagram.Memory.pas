unit TRTMP.Transport.Datagram.Memory;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, Classes, SyncObjs, TRTMP.Transport.Datagram;

// Each factory is a private network. Addresses match by exact string.
type
  TMemoryDatagramFactory = class(TInterfacedObject, IDatagramFactory)
  private
    FLock: TCriticalSection;
    FSockets: TList;
    FNext: Integer;
    function Find(const Endpoint: TDatagramEndpoint): Integer;
  public
    constructor Create;
    destructor Destroy; override;
    function Bind(const Local: TDatagramEndpoint): IDatagramSocket;
  end;

implementation

uses
  TRTMP.Transport, TRTMP.Core.Compat;

type
  TPacket = record
    Source: TDatagramEndpoint;
    Data: TBytes;
  end;

  TMemorySocket = class(TInterfacedObject, IDatagramSocket)
  private
    FOwner: IDatagramFactory;
    FNetwork: TMemoryDatagramFactory;
    FLocal: TDatagramEndpoint;
    FReady: TEvent;
    FQueue: array[0..63] of TPacket;
    FHead, FCount: Integer;
    FClosed, FInterrupted: Boolean;
  public
    constructor Create(Network: TMemoryDatagramFactory; const Endpoint: TDatagramEndpoint);
    destructor Destroy; override;
    function LocalEndpoint: TDatagramEndpoint;
    procedure SendTo(const Destination: TDatagramEndpoint; const Data: TBytes);
    function ReceiveFrom(out Source: TDatagramEndpoint; out Data: TBytes;
      Capacity: Integer; TimeoutMS: Cardinal): TDatagramStatus;
    procedure Interrupt;
    procedure Close;
  end;

constructor TMemoryDatagramFactory.Create;
begin
  inherited Create;
  FLock:=TCriticalSection.Create;
  FSockets:=TList.Create;
  FNext:=49152;
end;

destructor TMemoryDatagramFactory.Destroy;
begin
  FSockets.Free;
  FLock.Free;
  inherited Destroy;
end;

function TMemoryDatagramFactory.Find(const Endpoint: TDatagramEndpoint): Integer;
var
  I: Integer;
  S: TMemorySocket;
begin
  for I:=0 to FSockets.Count - 1 do
  begin
    S:=TMemorySocket(FSockets[I]);
    if (S.FLocal.Port = Endpoint.Port) AND (S.FLocal.Address = Endpoint.Address) then
      Exit(I);
  end;
  Result:=-1;
end;

function TMemoryDatagramFactory.Bind(const Local: TDatagramEndpoint): IDatagramSocket;
var
  Endpoint: TDatagramEndpoint;
  S: TMemorySocket;
begin
  FLock.Acquire;
  try
    if FSockets.Count >= 1024 then
      raise ERtmpTransportError.Create('Memory socket limit');
    Endpoint:=Local;
    if Endpoint.Port = 0 then
      repeat
        Endpoint.Port:=FNext;
        Inc(FNext);
        if FNext > 65535 then
          FNext:=49152;
      until Find(Endpoint) < 0
    else if Find(Endpoint) >= 0 then
      raise ERtmpTransportError.Create('Memory endpoint in use');
    S:=TMemorySocket.Create(Self, Endpoint);
    Result:=S;
    FSockets.Add(S);
  finally
    FLock.Release;
  end;
end;

constructor TMemorySocket.Create(Network: TMemoryDatagramFactory; const Endpoint: TDatagramEndpoint);
begin
  inherited Create;
  FOwner:=Network;
  FNetwork:=Network;
  FLocal:=Endpoint;
  FReady:=TEvent.Create(nil, False, False, '');
end;

destructor TMemorySocket.Destroy;
begin
  if FReady <> nil then
    Close;
  FReady.Free;
  inherited Destroy;
end;

function TMemorySocket.LocalEndpoint: TDatagramEndpoint;
begin
  Result:=FLocal;
end;

procedure TMemorySocket.SendTo(const Destination: TDatagramEndpoint; const Data: TBytes);
var
  I: Integer;
  Peer: TMemorySocket;
begin
  FNetwork.FLock.Acquire;
  try
    if FClosed OR (Destination.Port = 0) OR (Length(Data) > 65507) then
      raise ERtmpTransportError.Create('Invalid memory datagram');
    I:=FNetwork.Find(Destination);
    if I < 0 then
      Exit;
    Peer:=TMemorySocket(FNetwork.FSockets[I]);
    if Peer.FCount = Length(Peer.FQueue) then
      Exit;
    I:=(Peer.FHead + Peer.FCount) MOD Length(Peer.FQueue);
    Peer.FQueue[I].Source:=FLocal;
    Peer.FQueue[I].Data:=Copy(Data, 0, Length(Data));
    Inc(Peer.FCount);
    Peer.FReady.SetEvent;
  finally
    FNetwork.FLock.Release;
  end;
end;

function TMemorySocket.ReceiveFrom(out Source: TDatagramEndpoint; out Data: TBytes;
  Capacity: Integer; TimeoutMS: Cardinal): TDatagramStatus;
var
  Start, Elapsed: UInt64;
begin
  if (Capacity < 1) OR (Capacity > 65535) then
    raise ERtmpTransportError.Create('Invalid memory datagram capacity');
  Start:=RtmpGetTickCount64;
  Source:=Default(TDatagramEndpoint);
  Data:=nil;
  repeat
    FNetwork.FLock.Acquire;
    try
      if FClosed then
        Exit(dsClosed);
      if FInterrupted then
      begin
        FInterrupted:=False;
        Exit(dsInterrupted);
      end;
      if FCount <> 0 then
      begin
        Source:=FQueue[FHead].Source;
        Data:=FQueue[FHead].Data;
        FQueue[FHead]:=Default(TPacket);
        FHead:=(FHead + 1) MOD Length(FQueue);
        Dec(FCount);
        if Length(Data) <= Capacity then
          Exit(dsReceived);
        Data:=nil;
        Exit(dsTruncated);
      end;
    finally
      FNetwork.FLock.Release;
    end;
    Elapsed:=RtmpGetTickCount64 - Start;
    if Elapsed >= TimeoutMS then
      Exit(dsTimeout);
    FReady.WaitFor(Cardinal(TimeoutMS - Elapsed));
  until False;
end;

procedure TMemorySocket.Interrupt;
begin
  FNetwork.FLock.Acquire;
  try
    FInterrupted:=True;
    FReady.SetEvent;
  finally
    FNetwork.FLock.Release;
  end;
end;

procedure TMemorySocket.Close;
begin
  FNetwork.FLock.Acquire;
  try
    if FClosed then
      Exit;
    FClosed:=True;
    FNetwork.FSockets.Remove(Self);
    FReady.SetEvent;
  finally
    FNetwork.FLock.Release;
  end;
end;

end.
