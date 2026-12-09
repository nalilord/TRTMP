program RtmpClientDrainSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

uses
  {$IFDEF UNIX}
  {$IFDEF FPC}
  cthreads,
  {$ENDIF}
  {$ENDIF}
  SyncObjs,
  SysUtils,
  TRTMP.Core.Bytes,
  TRTMP.Core.Compat,
  TRTMP.RTMP.Client,
  TRTMP.RTMP.Media.Buffer,
  TRTMP.RTMP.Media.Packet,
  TRTMP.RTMP.Protocol.AMF0,
  TRTMP.RTMP.Protocol.Core,
  TRTMP.RTMP.Types,
  TRTMP.Transport;

type
  TTestConnection = class(TInterfacedObject, IRtmpConnection, IRtmpInterruptibleConnection)
  private
    FAborted: TEvent;
    FFirstWrite: TEvent;
    FInput: TBytes;
    FReadOffset: Integer;
    FHandshakeWrites: Integer;
    FFirstWriteDelayMS: Cardinal;
    FFailFirstWrite: Boolean;
    FBuffer: TRtmpCircularBuffer;
    FAppendDuringDrain: Boolean;
    FSent: string;
  public
    constructor Create(ABuffer: TRtmpCircularBuffer);
    destructor Destroy; override;
    procedure Close;
    procedure Interrupt;
    function GetConnected: Boolean;
    function GetLocalEndpoint: TRtmpSocketEndpoint;
    function GetRemoteEndpoint: TRtmpSocketEndpoint;
    function Receive(var ABuffer; ACount, ATimeoutMS: Integer): Integer;
    function Send(const ABuffer; ACount, ATimeoutMS: Integer): Integer;
  end;

  TTestFactory = class(TRtmpNullTransportFactory, IRtmpTransportFactory)
  private
    FConnection: IRtmpConnection;
  public
    constructor Create(const AConnection: IRtmpConnection);
    function CreateClientConnection(const ARemoteEndpoint: TRtmpSocketEndpoint;
      AConnectTimeoutMS: Integer): IRtmpConnection; reintroduce;
  end;

procedure Check(ACondition: Boolean; const AMessage: string);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

procedure PushAudio(ABuffer: TRtmpCircularBuffer; AIndex: Byte;
  AArrivalTick: UInt64 = 0);
var
  Data: TBytes;
begin
  SetLength(Data, 3);
  Data[0]:=$AF;
  Data[1]:=$01;
  Data[2]:=AIndex;
  // Leave numeric sequence gaps on purpose. Insertion order defines the drain.
  ABuffer.Push(TRtmpPacket.Create(mtAudio, 20 * AIndex, 0, 1, 4,
    TRtmpSharedPayload.Create(Data), [pfIsAudio], UInt64(AIndex) * 10, AArrivalTick));
end;

procedure AppendResponse(var AInput: TBytes; const AName: string;
  ATransaction: Double; AValue: TRtmpAmf0Value);
var
  Header: TRtmpChunkMessageHeader;
  Offset: Integer;
  Payload: TBytes;
  Values: TRtmpAmf0ValueList;
  Writer: TRtmpByteWriter;
begin
  Values:=TRtmpAmf0ValueList.Create(True);
  try
    Values.Add(TRtmpAmf0String.Create(AName));
    Values.Add(TRtmpAmf0Number.Create(ATransaction));
    Values.Add(TRtmpAmf0Null.Create);
    Values.Add(AValue);
    Payload:=TRtmpAmf0.EncodeValues(Values);
  finally
    Values.Free;
  end;
  Header:=Default(TRtmpChunkMessageHeader);
  Header.MessageLength:=Length(Payload);
  Header.MessageTypeID:=RtmpMessageTypeID(mtCommandAMF0);
  Writer:=TRtmpByteWriter.Create(128);
  try
    WriteChunkBasicHeader(Writer, hfType0, 3);
    WriteChunkMessageHeader(Writer, Header);
    Writer.WriteBytesRange(Payload, 0, Length(Payload));
    Offset:=Length(AInput);
    SetLength(AInput, Offset + Writer.Size);
    Move(Writer.Data^, AInput[Offset], Writer.Size);
  finally
    Writer.Free;
  end;
end;

constructor TTestConnection.Create(ABuffer: TRtmpCircularBuffer);
var
  C1: TBytes;
begin
  inherited Create;
  FBuffer:=ABuffer;
  FAborted:=TEvent.Create(nil, True, False, '');
  FFirstWrite:=TEvent.Create(nil, True, False, '');
  FFirstWriteDelayMS:=1000;
  SetLength(C1, RTMP_HANDSHAKE_SIZE);
  FInput:=TRtmpHandshake.BuildS0S1S2(C1);
  AppendResponse(FInput, '_result', 1, TRtmpAmf0Null.Create);
  AppendResponse(FInput, '_result', 4, TRtmpAmf0Number.Create(1));
  AppendResponse(FInput, 'onStatus', 0,
    TRtmpAmf0Object.Create.Add('code', TRtmpAmf0String.Create('NetStream.Publish.Start')));
end;

destructor TTestConnection.Destroy;
begin
  FFirstWrite.Free;
  FAborted.Free;
  inherited Destroy;
end;

procedure TTestConnection.Close;
begin
  Interrupt;
end;

procedure TTestConnection.Interrupt;
begin
  FAborted.SetEvent;
end;

function TTestConnection.GetConnected: Boolean;
begin
  Result:=FAborted.WaitFor(0) = wrTimeout;
end;

function TTestConnection.GetLocalEndpoint: TRtmpSocketEndpoint;
begin
  Result:=TRtmpSocketEndpoint.Create('127.0.0.1', 12345);
end;

function TTestConnection.GetRemoteEndpoint: TRtmpSocketEndpoint;
begin
  Result:=TRtmpSocketEndpoint.Create('127.0.0.1', 1935);
end;

function TTestConnection.Receive(var ABuffer; ACount, ATimeoutMS: Integer): Integer;
begin
  Result:=Length(FInput) - FReadOffset;
  if Result > ACount then
    Result:=ACount;
  if Result = 0 then
    FAborted.WaitFor(Cardinal(ATimeoutMS))
  else
  begin
    Move(FInput[FReadOffset], ABuffer, Result);
    Inc(FReadOffset, Result);
  end;
end;

function TTestConnection.Send(const ABuffer; ACount, ATimeoutMS: Integer): Integer;
var
  Data: PByte;
begin
  if NOT GetConnected then
    Exit(0);
  Result:=ACount;
  if FHandshakeWrites < 2 then
  begin
    Inc(FHandshakeWrites);
    Exit;
  end;
  Data:=@ABuffer;
  if (ACount <> 15) OR (Data[0] <> 4) then
    Exit;
  if Data[14] = 1 then
  begin
    FFirstWrite.SetEvent;
    if FAborted.WaitFor(FFirstWriteDelayMS) = wrSignaled then
      Exit(0);
    if FFailFirstWrite then
    begin
      Interrupt;
      Exit(0);
    end;
  end;
  if FAppendDuringDrain AND (ATimeoutMS < 10000) then
  begin
    FAppendDuringDrain:=False;
    PushAudio(FBuffer, 9);
  end;
  FSent:=FSent + Chr(Ord('0') + Data[14]);
end;

constructor TTestFactory.Create(const AConnection: IRtmpConnection);
begin
  inherited Create;
  FConnection:=AConnection;
end;

function TTestFactory.CreateClientConnection(const ARemoteEndpoint: TRtmpSocketEndpoint;
  AConnectTimeoutMS: Integer): IRtmpConnection;
begin
  Result:=FConnection;
end;

procedure RunCase(AExpected: TRtmpDrainResult; AEvict: Boolean = False;
  AAgeOut: Boolean = False; ATimeoutMS: Cardinal = 3000; AImmediateStop: Boolean = False);
var
  Buffer: TRtmpCircularBuffer;
  Client: TRtmpClient;
  Config: TRtmpClientConfig;
  Connection: TTestConnection;
  Transport: IRtmpConnection;
  Started: UInt64;
  Actual: TRtmpDrainResult;
begin
  Buffer:=TRtmpCircularBuffer.Create(2, 1024);
  Client:=TRtmpClient.Create;
  Connection:=TTestConnection.Create(Buffer);
  Transport:=Connection;
  try
    Client.AttachBuffer(Buffer);
    Config:=TRtmpClientConfig.CreateDefault.WithTargetUrl('rtmp://127.0.0.1/live/test');
    Config.ReaderBatchMaxPackets:=1;
    Config.ReaderBatchMaxBytes:=1024;
    if AAgeOut then
      Config.ReaderMaxLagMS:=5000;
    Client.Config:=Config;
    Client.TransportFactory:=TTestFactory.Create(Transport);
    Connection.FFailFirstWrite:=AExpected = drDisconnected;
    Connection.FAppendDuringDrain:=AExpected = drDrained;
    PushAudio(Buffer, 1);
    Client.Start;
    Check(Connection.FFirstWrite.WaitFor(3000) = wrSignaled, 'first write did not begin');
    if AAgeOut then
      PushAudio(Buffer, 2, RtmpGetTickCount64 - 6000)
    else
      PushAudio(Buffer, 2);
    PushAudio(Buffer, 3);
    if AEvict then
      PushAudio(Buffer, 4);

    Started:=RtmpGetTickCount64;
    if AImmediateStop then
    begin
      Client.Stop;
      Check(Client.State = csStopped, 'immediate stop did not stop the client');
      Check(Connection.FSent = '', 'immediate stop drained the buffer');
      Check(RtmpGetTickCount64 - Started < 750, 'immediate stop did not interrupt the blocked write');
      Exit;
    end;
    Actual:=Client.StopAndDrain(ATimeoutMS);
    Check(Actual = AExpected, Format('drain result was %d, expected %d', [Ord(Actual), Ord(AExpected)]));
    Check(Client.State = csStopped, 'drain did not stop client');
    case AExpected of
      drDrained:
        begin
          Check(Connection.FSent = '123', 'drain missed queued packets or sent past the cutoff');
          Check(Client.Stats.FDroppedMediaPackets = 0, 'later arrivals counted as drops');
          Check(Buffer.GetLatestSequenceNo = 90, 'test did not append after the cutoff');
        end;
      drPacketsDropped:
        if AEvict then
          Check(Connection.FSent = '134', 'drain did not send retained packets after eviction')
        else
          Check(Connection.FSent = '13', 'drain did not honor the reader age limit');
      drTimedOut:
        begin
          Check(RtmpGetTickCount64 - Started < 750, 'deadline did not interrupt the blocked write');
          Check(Connection.FSent = '', 'blocked packet reported as sent');
        end;
      drDisconnected:
        Check(Client.Stats.Reconnects = 0, 'drain reconnected after losing the target');
    end;
    Check(Client.StopAndDrain(50) = drDisconnected, 'completed drain left an active session');
  finally
    Client.Free;
    Transport:=nil;
    Buffer.Free;
  end;
end;

var
  Client: TRtmpClient;
begin
  RunCase(drDrained);
  RunCase(drPacketsDropped, True);
  RunCase(drPacketsDropped, False, True);
  RunCase(drTimedOut, False, False, 50);
  RunCase(drTimedOut, False, False, 0);
  RunCase(drDisconnected);
  RunCase(drTimedOut, False, False, 0, True);
  Client:=TRtmpClient.Create;
  try
    Check(Client.StopAndDrain(100) = drDisconnected, 'stopped client has no publish session');
  finally
    Client.Free;
  end;
  WriteLn('RtmpClientDrainSmoke: PASS');
end.
