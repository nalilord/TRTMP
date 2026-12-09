unit TRTMP.RTMP.Client;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  Classes,
  SysUtils,
  SyncObjs,
  TRTMP.RTMP.Media.Buffer,
  TRTMP.Core.Compat,
  TRTMP.RTMP.Log,
  TRTMP.RTMP.Media.Packet,
  TRTMP.Transport,
  TRTMP.RTMP.Types;

type
  TRtmpClientEvent = procedure(Sender: TObject) of object;

  TRtmpClient = class
  private
    FLock: TCriticalSection;
    FBuffer: TRtmpCircularBuffer;
    FConfig: TRtmpClientConfig;
    FConnection: IRtmpConnection;
    FLog: TRtmpLogSink;
    FOnConnected: TRtmpClientEvent;
    FOnDisconnected: TRtmpClientEvent;
    FOnReconnect: TRtmpClientEvent;
    FRelayThread: TThread;
    FStopping: Boolean;
    FState: TRtmpClientState;
    FStartedAt: TRtmpTick;
    FStats: TRtmpClientStats;
    FTransactionID: Double;
    FTransportFactory: IRtmpTransportFactory;
    FLastBitrateBytes: UInt64;
    FLastBitrateTick: TRtmpTick;
    FOutChunkSize: UInt32;
    FPeerEnhancedCapabilities: UInt32;
    FDeliveryBaseline: UInt64;
    FDeliveryFinalized: Boolean;
    FDrainRequested: Boolean;
    FDrainFinished: Boolean;
    FDrainDeadline: TRtmpTick;
    FDrainPacketOrdinal: UInt64;
    FDrainMediaOrdinal: UInt64;
    FDrainResult: TRtmpDrainResult;
    FDrainDone: TEvent;
    procedure ChangeState(AState: TRtmpClientState);
    function FinishStop(ARelayThread: TThread): TRtmpDrainResult;
    procedure CompleteDrain(AResult: TRtmpDrainResult);
    function CurrentState: TRtmpClientState;
    function GetState: TRtmpClientState;
    procedure Log(ALevel: TRtmpLogLevel; const ACategory, AMessage: string);
    procedure NoteReconnect;
    procedure NoteReconnectRequest;
    procedure NoteDroppedPackets(ACount: UInt64);
    procedure NoteSentPacket(const APacket: TRtmpPacket);
    procedure AccountUnavailableMedia(AFinal: Boolean);
    procedure RecalculateBitrate;
    procedure Initialize(const AConfig: TRtmpClientConfig);
    procedure ResetStats;
    function GetPeerEnhancedCapabilities: UInt32;
    procedure SetPeerEnhancedCapabilities(AValue: UInt32);
  public
    constructor Create; overload;
    constructor Create(const AConfig: TRtmpClientConfig); overload;
    destructor Destroy; override;

    procedure AttachBuffer(ABuffer: TRtmpCircularBuffer);
    function GetStats: TRtmpClientStats;
    procedure SendPacket(const APacket: TRtmpPacket);
    procedure SetDeliveryBaseline(AOrdinal: UInt64);
    procedure RequestStop;
    procedure Start;
    procedure Stop;
    function StopAndDrain(ATimeoutMS: Cardinal): TRtmpDrainResult;

    property Config: TRtmpClientConfig read FConfig write FConfig;
    property LogSink: TRtmpLogSink read FLog;
    property Stats: TRtmpClientStats read GetStats;
    property TransportFactory: IRtmpTransportFactory read FTransportFactory write FTransportFactory;
    property OnConnected: TRtmpClientEvent read FOnConnected write FOnConnected;
    property OnDisconnected: TRtmpClientEvent read FOnDisconnected write FOnDisconnected;
    property OnReconnect: TRtmpClientEvent read FOnReconnect write FOnReconnect;
    property State: TRtmpClientState read GetState;
    property PeerEnhancedCapabilities: UInt32
      read GetPeerEnhancedCapabilities;
  end;

implementation

uses
  Math,
  TRTMP.RTMP.Protocol.AMF0,
  TRTMP.Core.Bytes,
  TRTMP.RTMP.Protocol.Chunk,
  TRTMP.RTMP.Protocol.Command,
  TRTMP.RTMP.Protocol.Core,
  TRTMP.Transport.TLS,
  TRTMP.Transport.Platform;

type
  TObjectArray = array of TObject;

  TRtmpClientResponseState = record
    ConnectAccepted: Boolean;
    CreateStreamAccepted: Boolean;
    Failed: Boolean;
    FailureCode: string;
    FailureDescription: string;
    FailureStage: string;
    PublishAccepted: Boolean;
    StreamID: UInt32;
  end;

  TRtmpTargetInfo = record
    Endpoint: TRtmpSocketEndpoint;
    AppName: string;
    StreamKey: string;
    TcUrl: string;
    UseTLS: Boolean;
  end;

  TRtmpClientRelayThread = class(TThread)
  private
    FConnection: IRtmpConnection;
    FLastBufferOrdinal: UInt64;
    FDrainSawGap: Boolean;
    FBootstrapHeaderOrdinals: array of UInt64;
    FBytesReceived: UInt64;
    FActiveApp: string;
    FActiveStreamKey: string;
    FActiveTargetURL: string;
    FClient: TRtmpClient;
    FCurrentTarget: TRtmpTargetInfo;
    FFastReconnect: Boolean;
    FIncomingChunkSize: UInt32;
    FInboundAckWindowSize: UInt32;
    FLastOutboundTimestamp: UInt32;
    FLastSentWindowAckSize: UInt32;
    FLastSourceTimestamp: UInt32;
    FMessageStreamID: UInt32;
    FNextAcknowledgementAt: UInt64;
    FNextSequenceNo: UInt64;
    FBootstrapPending: Boolean;
    FReconnectRequestPending: Boolean;
    FReconnectRequestTick: UInt64;
    FReconnectTargetURL: string;
    FSessionEstablished: Boolean;
    FTimestampBaseSource: UInt32;
    FTimestampStateInitialized: Boolean;
    function BuildPublishInfo(out ATarget: TRtmpTargetInfo): Boolean;
    procedure CloseConnection;
    procedure DrainBufferedPackets(AReassembler: TRtmpChunkReassembler);
    function GetDrainRequest(out AThrough: UInt64; out ADeadline: TRtmpTick): Boolean;
    function WasBootstrapHeader(AOrdinal: UInt64): Boolean;
    function HasDrainGap(AThrough: UInt64): Boolean;
    function EstablishPublishSession(out ATarget: TRtmpTargetInfo;
      AReassembler: TRtmpChunkReassembler): Boolean;
    function HandleIncomingCommand(const AMessage: TRtmpChunkMessage;
      var AResponseState: TRtmpClientResponseState): Boolean;
    function HandleIncomingMessage(const AMessage: TRtmpChunkMessage;
      AReassembler: TRtmpChunkReassembler;
      var AResponseState: TRtmpClientResponseState): Boolean;
    function HandleIncomingUserControl(const AMessage: TRtmpChunkMessage): Boolean;
    function IsStreamingFailureCode(const ACode: string): Boolean;
    function MapPacketTimestamp(const APacket: TRtmpPacket): UInt32;
    procedure ApplyReconnectRequest(const ATarget: TRtmpTargetInfo);
    procedure MaybeSendAcknowledgement;
    procedure NoteBytesReceived(ACount: Integer);
    function PerformHandshake: Boolean;
    procedure PumpIncomingMessages(AReassembler: TRtmpChunkReassembler;
      ATimeoutMS: Integer; var AResponseState: TRtmpClientResponseState);
    procedure RaiseResponseFailure(const AResponseState: TRtmpClientResponseState;
      const ADefaultStage: string);
    procedure ResetTimestampState;
    function ShouldReconnectBeforePacket(const APacket: TRtmpPacket): Boolean;
    procedure SetResponseFailure(var AResponseState: TRtmpClientResponseState;
      const AStage, ACode, ADescription: string);
    function RunStreamingSession: Boolean;
    function ReadExact(ACount: Integer; out ABytes: TBytes): Boolean;
    function ReadOneOrMoreBytes(ATimeoutMS: Integer; out ABytes: TBytes): Boolean;
    procedure SendBuffer(ABuffer: Pointer; ACount: Integer);
    procedure SendBytes(const ABytes: TBytes);
    // Consumes each distinct AMF value in AValues.
    procedure SendOwnedCommandMessage(AChunkStreamID, AMessageStreamID: UInt32;
      const AValues: array of TObject);
    procedure SendInitialSnapshot;
    function SendPacketNow(const APacket: TRtmpPacket; AAdvanceReader: Boolean = False;
      ADraining: Boolean = False): Boolean;
    procedure SendProtocolDefaults;
    procedure SendRtmpMessage(AChunkStreamID, AMessageStreamID: UInt32;
      AMessageTypeID: Byte; ATimestamp: UInt32; const APayload: TBytes);
    procedure SendSetChunkSize(AChunkSize: UInt32);
    procedure SendUserControl(AEventType: Word; AValue1: UInt32);
    procedure SendWindowAckSize(AWindowSize: UInt32);
    procedure SendWindowAcknowledgement(ASequence: UInt32);
    function WaitForSessionReady(AReassembler: TRtmpChunkReassembler;
      var AResponseState: TRtmpClientResponseState; ATimeoutMS: Integer): Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(AClient: TRtmpClient);
  end;

function BuildObject(const APairs: array of const): TRtmpAmf0Object;
var
  I: Integer;
  KeyName: string;
begin
  if (Length(APairs) MOD 2) <> 0 then
    raise Exception.Create('BuildObject expects name/value pairs');

  Result:=TRtmpAmf0Object.Create;
  I:=0;
  while I < Length(APairs) do
  begin
    case APairs[I].VType of
      vtAnsiString:
        KeyName:=string(AnsiString(APairs[I].VAnsiString));
      vtPChar:
        KeyName:=string(APairs[I].VPChar);
      vtChar:
        KeyName:=string(APairs[I].VChar);
      vtString:
        KeyName:=string(APairs[I].VString^);
      vtUnicodeString:
        KeyName:=string(UnicodeString(APairs[I].VUnicodeString));
    else
      raise Exception.Create('BuildObject key must be a string');
    end;

    case APairs[I + 1].VType of
      vtAnsiString:
        Result.Add(KeyName, TRtmpAmf0String.Create(string(AnsiString(APairs[I + 1].VAnsiString))));
      vtPChar:
        Result.Add(KeyName, TRtmpAmf0String.Create(string(APairs[I + 1].VPChar)));
      vtChar:
        Result.Add(KeyName, TRtmpAmf0String.Create(string(APairs[I + 1].VChar)));
      vtString:
        Result.Add(KeyName, TRtmpAmf0String.Create(string(APairs[I + 1].VString^)));
      vtUnicodeString:
        Result.Add(KeyName, TRtmpAmf0String.Create(
          string(UnicodeString(APairs[I + 1].VUnicodeString))));
      vtInteger:
        Result.Add(KeyName, TRtmpAmf0Number.Create(APairs[I + 1].VInteger));
      vtInt64:
        Result.Add(KeyName, TRtmpAmf0Number.Create(APairs[I + 1].VInt64^));
      vtExtended:
        Result.Add(KeyName, TRtmpAmf0Number.Create(APairs[I + 1].VExtended^));
      vtBoolean:
        Result.Add(KeyName, TRtmpAmf0Boolean.Create(APairs[I + 1].VBoolean));
      vtObject:
        if TObject(APairs[I + 1].VObject) IS TRtmpAmf0Value then
          Result.Add(KeyName, TRtmpAmf0Value(TObject(APairs[I + 1].VObject)).Clone)
        else
          raise Exception.Create('BuildObject only accepts TRtmpAmf0Value objects');
    else
      raise Exception.Create('Unsupported BuildObject value type');
    end;

    Inc(I, 2);
  end;
end;

function BuildCommandValueArray(const AValues: array of TObject): TObjectArray;
var
  I: Integer;
begin
  Result:=nil;
  SetLength(Result, Length(AValues));
  for I:=0 to High(AValues) do
    Result[I]:=AValues[I];
end;

function BuildEnhancedCodecArray(
  const ACodecs: string): TRtmpAmf0StrictArray;
var
  Codec: string;
  CommaPos: Integer;
  I: Integer;
  Remaining: string;
  Seen: TStringList;
begin
  Result:=TRtmpAmf0StrictArray.Create;
  Seen:=TStringList.Create;
  try
    try
      Seen.CaseSensitive:=True;
      Remaining:=ACodecs;
      while Remaining <> '' do
      begin
        CommaPos:=Pos(',', Remaining);
        if CommaPos > 0 then
        begin
          Codec:=Trim(Copy(Remaining, 1, CommaPos - 1));
          Delete(Remaining, 1, CommaPos);
        end
        else
        begin
          Codec:=Trim(Remaining);
          Remaining:='';
        end;

        if Codec = '' then
          Continue;
        if Length(Codec) <> 4 then
          raise Exception.CreateFmt(
            'Enhanced RTMP codec "%s" must be exactly four ASCII characters',
            [Codec]);
        for I:=1 to 4 do
          if (Ord(Codec[I]) < 32) OR (Ord(Codec[I]) > 126) then
            raise Exception.CreateFmt(
              'Enhanced RTMP codec "%s" contains a non-ASCII character',
              [Codec]);
        if Seen.IndexOf(Codec) >= 0 then
          Continue;
        if Seen.Count >= 64 then
          raise Exception.Create('Enhanced RTMP codec list exceeds 64 entries');
        Seen.Add(Codec);
        Result.Add(TRtmpAmf0String.Create(Codec));
      end;
    except
      Result.Free;
      raise;
    end;
  finally
    Seen.Free;
  end;
end;

function ExtractUrlPath(const AUrl: string): string;
var
  HostStart: Integer;
  PathPos: Integer;
begin
  Result:='';
  HostStart:=Pos('://', AUrl);
  if HostStart > 0 then
    HostStart:=HostStart + 3
  else
    HostStart:=1;

  PathPos:=Pos('/', Copy(AUrl, HostStart, MaxInt));
  if PathPos > 0 then
    Result:=Copy(AUrl, HostStart + PathPos - 1, MaxInt);
end;

function ParseRtmpTarget(const AUrl, AAppOverride, AStreamOverride: string;
  out ATarget: TRtmpTargetInfo): Boolean;
var
  ColonPos: Integer;
  HostPart: string;
  PathPart: string;
  SchemeName: string;
  SchemePos: Integer;
  SlashPos: Integer;
begin
  Result:=False;
  ATarget:=Default(TRtmpTargetInfo);

  if AUrl = '' then
    Exit;

  SchemePos:=Pos('://', AUrl);
  if SchemePos > 0 then
  begin
    SchemeName:=LowerCase(Copy(AUrl, 1, SchemePos - 1));
    if (SchemeName <> 'rtmp') AND (SchemeName <> 'rtmps') then
      raise ERtmpProtocolError.CreateFmt('Unsupported RTMP URL scheme %s',
        [SchemeName]);
    HostPart:=Copy(AUrl, SchemePos + 3, MaxInt)
  end else
  begin
    SchemeName:='rtmp';
    HostPart:=AUrl;
  end;

  ATarget.UseTLS:=SchemeName = 'rtmps';
  if ATarget.UseTLS then
    ATarget.Endpoint.Port:=443
  else
    ATarget.Endpoint.Port:=1935;

  SlashPos:=Pos('/', HostPart);
  if SlashPos > 0 then
  begin
    PathPart:=Copy(HostPart, SlashPos + 1, MaxInt);
    HostPart:=Copy(HostPart, 1, SlashPos - 1);
  end
  else
    PathPart:='';

  ColonPos:=LastDelimiter(':', HostPart);
  if (ColonPos > 0) AND (ColonPos < Length(HostPart)) then
  begin
    ATarget.Endpoint.Address:=Copy(HostPart, 1, ColonPos - 1);
    ATarget.Endpoint.Port:=Word(StrToIntDef(Copy(HostPart, ColonPos + 1, MaxInt),
      ATarget.Endpoint.Port));
  end
  else
    ATarget.Endpoint.Address:=HostPart;

  if ATarget.Endpoint.Address = '' then
    Exit;

  if AAppOverride <> '' then
    ATarget.AppName:=AAppOverride
  else if PathPart <> '' then
  begin
    SlashPos:=LastDelimiter('/', PathPart);
    if SlashPos > 0 then
      ATarget.AppName:=Copy(PathPart, 1, SlashPos - 1)
    else
      ATarget.AppName:=PathPart;
  end;

  if AStreamOverride <> '' then
    ATarget.StreamKey:=AStreamOverride
  else if PathPart <> '' then
  begin
    SlashPos:=LastDelimiter('/', PathPart);
    if SlashPos > 0 then
      ATarget.StreamKey:=Copy(PathPart, SlashPos + 1, MaxInt);
  end;

  ATarget.TcUrl:=Format('%s://%s:%d/%s',
    [SchemeName, ATarget.Endpoint.Address, ATarget.Endpoint.Port,
     ATarget.AppName]);
  Result:=(ATarget.AppName <> '') AND (ATarget.StreamKey <> '');
end;

function ResolveReconnectUrl(const ABaseUrl, AReference: string): string;
var
  AuthorityEnd: Integer;
  BaseDirectory: string;
  BasePath: string;
  Origin: string;
  Reference: string;
  SchemeEnd: Integer;
  SchemeName: string;
  SlashPos: Integer;
begin
  Reference:=Trim(AReference);
  if Reference = '' then
    Exit(ABaseUrl);

  SchemeEnd:=Pos('://', Reference);
  if SchemeEnd > 0 then
  begin
    SchemeName:=LowerCase(Copy(Reference, 1, SchemeEnd - 1));
    if (SchemeName <> 'rtmp') AND (SchemeName <> 'rtmps') then
      raise ERtmpProtocolError.CreateFmt(
        'Reconnect request used unsupported URL scheme %s', [SchemeName]);
    Exit(Reference);
  end;

  SchemeEnd:=Pos('://', ABaseUrl);
  if SchemeEnd <= 0 then
    raise ERtmpProtocolError.Create('Cannot resolve reconnect URL without base scheme');
  SchemeName:=Copy(ABaseUrl, 1, SchemeEnd - 1);
  if Copy(Reference, 1, 2) = '//' then
    Exit(SchemeName + ':' + Reference);

  AuthorityEnd:=Pos('/', Copy(ABaseUrl, SchemeEnd + 3, MaxInt));
  if AuthorityEnd > 0 then
    AuthorityEnd:=SchemeEnd + 2 + AuthorityEnd
  else
    AuthorityEnd:=Length(ABaseUrl) + 1;
  Origin:=Copy(ABaseUrl, 1, AuthorityEnd - 1);

  if Reference[1] = '/' then
    Exit(Origin + Reference);

  if AuthorityEnd <= Length(ABaseUrl) then
    BasePath:=Copy(ABaseUrl, AuthorityEnd, MaxInt)
  else
    BasePath:='/';
  SlashPos:=LastDelimiter('/', BasePath);
  if SlashPos > 0 then
    BaseDirectory:=Copy(BasePath, 1, SlashPos)
  else
    BaseDirectory:='/';
  Result:=Origin + BaseDirectory + Reference;
end;

function UserControlEventName(AEventType: Word): string;
begin
  case AEventType of
    Ord(ucStreamBegin): Result:='StreamBegin';
    Ord(ucStreamEOF): Result:='StreamEOF';
    Ord(ucStreamDry): Result:='StreamDry';
    Ord(ucSetBufferLength): Result:='SetBufferLength';
    Ord(ucStreamIsRecorded): Result:='StreamIsRecorded';
    Ord(ucPingRequest): Result:='PingRequest';
    Ord(ucPingResponse): Result:='PingResponse';
    Ord(ucBufferEmpty): Result:='BufferEmpty';
    Ord(ucBufferReady): Result:='BufferReady';
  else
    Result:='Unknown';
  end;
end;

function PeerBandwidthLimitTypeName(ALimitType: Byte): string;
begin
  case ALimitType of
    0: Result:='Hard';
    1: Result:='Soft';
    2: Result:='Dynamic';
  else
    Result:='Unknown';
  end;
end;

function TimestampModeName(AMode: TRtmpTimestampMode): string;
begin
  case AMode of
    tmPassThrough: Result:='pass-through';
    tmRebased: Result:='rebased';
    tmSmoothed: Result:='smoothed';
  else
    Result:='unknown';
  end;
end;

function IsCodeInList(const ACode: string; const APrefixes: array of string): Boolean;
var
  I: Integer;
begin
  Result:=False;
  for I:=0 to High(APrefixes) do
    if SameText(Copy(ACode, 1, Length(APrefixes[I])), APrefixes[I]) then
      Exit(True);
end;

procedure FreePacketArray(var APackets: TRtmpPacketArray);
var
  I: Integer;
begin
  for I:=0 to High(APackets) do
    APackets[I].Free;
  APackets:=nil;
end;

constructor TRtmpClientRelayThread.Create(AClient: TRtmpClient);
begin
  inherited Create(True);
  FreeOnTerminate:=False;
  FBytesReceived:=0;
  FActiveTargetURL:=AClient.Config.TargetURL;
  FActiveApp:=AClient.Config.App;
  FActiveStreamKey:=AClient.Config.StreamKey;
  FClient:=AClient;
  FCurrentTarget:=Default(TRtmpTargetInfo);
  FFastReconnect:=False;
  FIncomingChunkSize:=128;
  FInboundAckWindowSize:=0;
  FLastOutboundTimestamp:=0;
  FLastSentWindowAckSize:=0;
  FLastSourceTimestamp:=0;
  FMessageStreamID:=1;
  FNextAcknowledgementAt:=0;
  FNextSequenceNo:=0;
  FBootstrapPending:=False;
  FReconnectRequestPending:=False;
  FReconnectRequestTick:=0;
  FReconnectTargetURL:='';
  FSessionEstablished:=False;
  FTimestampBaseSource:=0;
  FTimestampStateInitialized:=False;
end;

function TRtmpClientRelayThread.BuildPublishInfo(out ATarget: TRtmpTargetInfo): Boolean;
begin
  Result:=ParseRtmpTarget(FActiveTargetURL, FActiveApp,
    FActiveStreamKey, ATarget);
end;

procedure TRtmpClientRelayThread.ApplyReconnectRequest(
  const ATarget: TRtmpTargetInfo);
begin
  if FReconnectTargetURL <> '' then
  begin
    FActiveTargetURL:=FReconnectTargetURL;
    FActiveApp:='';
    FActiveStreamKey:=ATarget.StreamKey;
  end;
  FReconnectRequestPending:=False;
  FReconnectRequestTick:=0;
  FReconnectTargetURL:='';
  FFastReconnect:=True;
  FClient.Log(llInfo, 'client',
    'Reconnect boundary reached; switching publish session');
end;

procedure TRtmpClientRelayThread.CloseConnection;
begin
  if Assigned(FClient) then
  begin
    FClient.FLock.Acquire;
    try
      // Serialize session loss with a shutdown request racing the worker.
      if FClient.FDrainRequested then
      begin
        FClient.CompleteDrain(drDisconnected);
        Terminate;
      end;
      FClient.FConnection:=nil;
    finally
      FClient.FLock.Release;
    end;
  end;
  if FConnection <> nil then
    FConnection.Close;
  FConnection:=nil;
end;

function TRtmpClientRelayThread.GetDrainRequest(out AThrough: UInt64;
  out ADeadline: TRtmpTick): Boolean;
begin
  FClient.FLock.Acquire;
  try
    AThrough:=FClient.FDrainPacketOrdinal;
    ADeadline:=FClient.FDrainDeadline;
    Result:=FClient.FDrainRequested;
  finally
    FClient.FLock.Release;
  end;
end;

function TRtmpClientRelayThread.WasBootstrapHeader(AOrdinal: UInt64): Boolean;
var
  I: Integer;
begin
  for I:=0 to High(FBootstrapHeaderOrdinals) do
    if FBootstrapHeaderOrdinals[I] = AOrdinal then
      Exit(True);
  Result:=False;
end;

function TRtmpClientRelayThread.HasDrainGap(AThrough: UInt64): Boolean;
begin
  if AThrough <= FLastBufferOrdinal then
    Exit(False);
  if AThrough - FLastBufferOrdinal > UInt64(Length(FBootstrapHeaderOrdinals)) then
    Exit(True);
  while AThrough > FLastBufferOrdinal do
  begin
    if NOT WasBootstrapHeader(AThrough) then
      Exit(True);
    Dec(AThrough);
  end;
  Result:=False;
end;

procedure TRtmpClientRelayThread.DrainBufferedPackets(AReassembler: TRtmpChunkReassembler);
var
  Deadline: TRtmpTick;
  Through: UInt64;
  I: Integer;
  MaxAgeMS, MaxBytes: UInt64;
  MaxPackets: Integer;
  Packets: TRtmpPacketArray;
  Dropped: Boolean;
  ResponseState: TRtmpClientResponseState;
begin
  if NOT GetDrainRequest(Through, Deadline) then
    Exit;

  MaxPackets:=FClient.Config.ReaderBatchMaxPackets;
  MaxBytes:=FClient.Config.ReaderBatchMaxBytes;
  MaxAgeMS:=FClient.Config.ReaderMaxLagMS;
  if MaxPackets = 0 then
  begin
    MaxPackets:=64;
    MaxBytes:=High(UInt64);
    MaxAgeMS:=0;
  end;

  Dropped:=FDrainSawGap;
  ResponseState:=Default(TRtmpClientResponseState);
  while (FLastBufferOrdinal < Through) AND (NOT Terminated) do
  begin
    if RtmpGetTickCount64 >= Deadline then
    begin
      FClient.CompleteDrain(drTimedOut);
      Exit;
    end;
    if (FConnection = nil) OR (NOT FConnection.Connected) then
      Exit;
    Packets:=FClient.FBuffer.GetDrainSnapshot(FLastBufferOrdinal, Through,
      MaxPackets, MaxBytes, MaxAgeMS, FClient.Config.ReaderBatchMaxPackets > 0);
    try
      if Length(Packets) = 0 then
      begin
        Dropped:=Dropped OR HasDrainGap(Through);
        Break;
      end;
      for I:=0 to High(Packets) do
      begin
        Dropped:=Dropped OR HasDrainGap(Packets[I].BufferOrdinal - 1);
        if WasBootstrapHeader(Packets[I].BufferOrdinal) then
        begin
          FLastBufferOrdinal:=Packets[I].BufferOrdinal;
          Continue;
        end;
        if NOT SendPacketNow(Packets[I], True, True) then
          Exit;
      end;
    finally
      FreePacketArray(Packets);
    end;
    if FLastBufferOrdinal < Through then
      PumpIncomingMessages(AReassembler, 1, ResponseState);
  end;
  if Terminated then
    Exit;
  if Dropped then
    FClient.CompleteDrain(drPacketsDropped)
  else
    FClient.CompleteDrain(drDrained);
end;

function TRtmpClientRelayThread.EstablishPublishSession(
  out ATarget: TRtmpTargetInfo;
  AReassembler: TRtmpChunkReassembler): Boolean;
var
  ConnectInfo: TRtmpAmf0Object;
  ResponseState: TRtmpClientResponseState;
  TlsOptions: TRtmpTlsClientOptions;
  TlsTransportFactory: IRtmpTlsTransportFactory;
  WaitDeadline: UInt64;
begin
  Result:=False;
  FClient.SetPeerEnhancedCapabilities(0);
  if NOT BuildPublishInfo(ATarget) then
    raise Exception.Create('Client target URL, app, or stream key is incomplete');
  FCurrentTarget:=ATarget;

  FBytesReceived:=0;
  FInboundAckWindowSize:=0;
  FLastSentWindowAckSize:=0;
  FNextAcknowledgementAt:=0;
  FClient.ChangeState(csConnecting);
  FClient.Log(llInfo, 'client',
    Format('Connecting to %s:%d app=%s stream=%s tls=%s',
      [ATarget.Endpoint.Address, ATarget.Endpoint.Port, ATarget.AppName,
       ATarget.StreamKey, BoolToStr(ATarget.UseTLS, True)]));

  if ATarget.UseTLS then
  begin
    if NOT Supports(FClient.TransportFactory, IRtmpTlsTransportFactory,
      TlsTransportFactory) then
      raise ERtmpTransportError.CreateFmt(
        'Target %s requires RTMPS, but transport %s has no TLS provider',
        [ATarget.TcUrl, FClient.TransportFactory.Description]);
    TlsOptions:=FClient.Config.Tls;
    if TlsOptions.ServerName = '' then
      TlsOptions.ServerName:=ATarget.Endpoint.Address;
    FConnection:=TlsTransportFactory.CreateTlsClientConnection(
      ATarget.Endpoint, TlsOptions, FClient.Config.ConnectTimeoutMS);
    FClient.Log(llInfo, 'client', Format(
      'TLS transport established via %s verifyPeer=%s serverName=%s minimum=%s',
      [TlsTransportFactory.TlsDescription,
       BoolToStr(TlsOptions.VerifyPeer, True), TlsOptions.ServerName,
       RtmpTlsVersionName(TlsOptions.MinimumVersion)]));
  end else
    FConnection:=FClient.TransportFactory.CreateClientConnection(
      ATarget.Endpoint, FClient.Config.ConnectTimeoutMS);

  FClient.FLock.Acquire;
  try
    if Terminated then
      Exit;
    FClient.FConnection:=FConnection;
  finally
    FClient.FLock.Release;
  end;
  if NOT PerformHandshake then
    Exit;

  FClient.ChangeState(csPublishing);
  SendProtocolDefaults;

  ConnectInfo:=BuildObject([
    'app', ATarget.AppName,
    'flashVer', 'TRTMP/0.1',
    'tcUrl', ATarget.TcUrl,
    'fpad', False,
    'capabilities', 15,
    'audioCodecs', 4071,
    'videoCodecs', 252,
    'videoFunction', 1,
    'objectEncoding', 0
  ]);
  if Trim(FClient.Config.EnhancedCodecs) <> '' then
    ConnectInfo.Add('fourCcLive',
      BuildEnhancedCodecArray(FClient.Config.EnhancedCodecs));
  if FClient.Config.EnhancedCapabilities <> 0 then
    ConnectInfo.Add('capsEx',
      TRtmpAmf0Number.Create(FClient.Config.EnhancedCapabilities));
  SendOwnedCommandMessage(3, 0, BuildCommandValueArray([
    TRtmpAmf0String.Create('connect'),
    TRtmpAmf0Number.Create(1),
    ConnectInfo
  ]));

  ResponseState:=Default(TRtmpClientResponseState);

  SendOwnedCommandMessage(3, 0, BuildCommandValueArray([
    TRtmpAmf0String.Create('releaseStream'),
    TRtmpAmf0Number.Create(2),
    TRtmpAmf0Null.Create,
    TRtmpAmf0String.Create(ATarget.StreamKey)
  ]));

  SendOwnedCommandMessage(3, 0, BuildCommandValueArray([
    TRtmpAmf0String.Create('FCPublish'),
    TRtmpAmf0Number.Create(3),
    TRtmpAmf0Null.Create,
    TRtmpAmf0String.Create(ATarget.StreamKey)
  ]));

  SendOwnedCommandMessage(3, 0, BuildCommandValueArray([
    TRtmpAmf0String.Create('createStream'),
    TRtmpAmf0Number.Create(4),
    TRtmpAmf0Null.Create
  ]));

  WaitDeadline:=RtmpGetTickCount64 + 1500;
  while (NOT Terminated) AND (RtmpGetTickCount64 < WaitDeadline) do
  begin
    PumpIncomingMessages(AReassembler, 100, ResponseState);
    if ResponseState.Failed then
      RaiseResponseFailure(ResponseState, 'session setup');
    if ResponseState.ConnectAccepted AND ResponseState.CreateStreamAccepted then
      Break;
  end;

  if ResponseState.Failed then
    RaiseResponseFailure(ResponseState, 'session setup');
  if NOT (ResponseState.ConnectAccepted AND ResponseState.CreateStreamAccepted) then
    raise Exception.Create('RTMP target did not complete connect/createStream handshake');

  if ResponseState.StreamID <> 0 then
    FMessageStreamID:=ResponseState.StreamID;
  if FMessageStreamID = 0 then
    FMessageStreamID:=1;

  SendOwnedCommandMessage(8, FMessageStreamID, BuildCommandValueArray([
    TRtmpAmf0String.Create('publish'),
    TRtmpAmf0Number.Create(0),
    TRtmpAmf0Null.Create,
    TRtmpAmf0String.Create(ATarget.StreamKey),
    TRtmpAmf0String.Create('live')
  ]));

  WaitDeadline:=RtmpGetTickCount64 + 1500;
  while (NOT Terminated) AND (RtmpGetTickCount64 < WaitDeadline) AND
    (NOT ResponseState.PublishAccepted) do
  begin
    PumpIncomingMessages(AReassembler, 1000, ResponseState);
    if ResponseState.Failed then
      RaiseResponseFailure(ResponseState, 'publish');
  end;

  if ResponseState.Failed then
    RaiseResponseFailure(ResponseState, 'publish');
  if NOT ResponseState.PublishAccepted then
    raise Exception.Create('RTMP target did not confirm publish');

  Result:=True;
end;

function TRtmpClientRelayThread.RunStreamingSession: Boolean;
var
  DrainDeadline: TRtmpTick;
  DrainThrough: UInt64;
  FirstAvailable: UInt64;
  I: Integer;
  NeedRecovery: Boolean;
  NextSequenceNo: UInt64;
  Packets: TRtmpPacketArray;
  Reassembler: TRtmpChunkReassembler;
  ResponseState: TRtmpClientResponseState;
  Target: TRtmpTargetInfo;
begin
  Result:=False;
  FSessionEstablished:=False;
  ResetTimestampState;
  FIncomingChunkSize:=128;
  FMessageStreamID:=1;
  FNextSequenceNo:=0;
  FLastBufferOrdinal:=0;
  FDrainSawGap:=False;
  FBootstrapHeaderOrdinals:=nil;
  if (FClient.Config.RequiredAudioTrackID >= 0) AND
    ((FClient.FBuffer = nil) OR
     (NOT FClient.FBuffer.HasAudioTrackConfig(
       FClient.Config.RequiredAudioTrackID)) OR
     ((FClient.Config.RequiredAudioTrackID > 0) AND
      (NOT FClient.FBuffer.HasAudioTrackConfig(0)))) then
    raise Exception.CreateFmt(
      'Required audio track set 0,%d has incomplete retained codec configuration',
      [FClient.Config.RequiredAudioTrackID]);
  Reassembler:=TRtmpChunkReassembler.Create(FIncomingChunkSize);
  try
    if NOT EstablishPublishSession(Target, Reassembler) then
      Exit(False);
    FCurrentTarget:=Target;
    if FClient.FBuffer <> nil then
      FLastBufferOrdinal:=FClient.FBuffer.GetDrainStart;

    FClient.ChangeState(csStreaming);
    FClient.Log(llInfo, 'client',
      Format('Publish established target=%s app=%s stream=%s tsMode=%s',
        [Target.Endpoint.Address, Target.AppName, Target.StreamKey,
         TimestampModeName(FClient.Config.TimestampMode)]));
    FSessionEstablished:=True;
    if Assigned(FClient.FOnConnected) then
      FClient.FOnConnected(FClient);

    ResponseState:=Default(TRtmpClientResponseState);
    if FReconnectRequestPending AND (NOT GetDrainRequest(DrainThrough, DrainDeadline)) then
    begin
      ApplyReconnectRequest(Target);
      Exit(True);
    end;
    SendInitialSnapshot;
    while NOT Terminated do
    begin
      if FClient.CurrentState <> csStreaming then
        Break;

      if GetDrainRequest(DrainThrough, DrainDeadline) then
      begin
        DrainBufferedPackets(Reassembler);
        Break;
      end;
      PumpIncomingMessages(Reassembler, 20, ResponseState);

      if GetDrainRequest(DrainThrough, DrainDeadline) then
        Continue;

      if FReconnectRequestPending AND
        (FClient.Config.ReconnectBoundaryTimeoutMS = 0) then
      begin
        ApplyReconnectRequest(Target);
        Break;
      end;
      if FReconnectRequestPending AND
        (FClient.Config.ReconnectBoundaryTimeoutMS > 0) AND
        (RtmpGetTickCount64 - FReconnectRequestTick >=
          UInt64(FClient.Config.ReconnectBoundaryTimeoutMS)) then
      begin
        FClient.Log(llWarning, 'client',
          'Reconnect keyframe wait timed out; reconnecting at current live edge');
        ApplyReconnectRequest(Target);
        Break;
      end;

      if FBootstrapPending then
      begin
        if FClient.FBuffer.GetCoherentBootstrapSequenceNo(
          FClient.Config.ReaderMaxLagMS) <> 0 then
          SendInitialSnapshot;
        FClient.AccountUnavailableMedia(False);
        RtmpSleepMS(10);
        Continue;
      end;

      if FClient.FBuffer <> nil then
      begin
        FirstAvailable:=0;
        NextSequenceNo:=FNextSequenceNo;
        NeedRecovery:=False;
        if FClient.Config.ReaderBatchMaxPackets > 0 then
          Packets:=FClient.FBuffer.GetSinceSequenceSnapshotBounded(
            FNextSequenceNo, FClient.Config.ReaderBatchMaxPackets,
            FClient.Config.ReaderBatchMaxBytes,
            FClient.Config.ReaderMaxLagMS, FirstAvailable, NextSequenceNo)
        else
          Packets:=FClient.FBuffer.GetSinceSequenceSnapshot(FNextSequenceNo);
        try
          if (FClient.Config.ReaderBatchMaxPackets > 0) AND
            (FNextSequenceNo > 0) AND (FirstAvailable > FNextSequenceNo) then
          begin
            FClient.NoteDroppedPackets(FirstAvailable - FNextSequenceNo);
            NeedRecovery:=True;
          end else if (Length(Packets) = 0) AND
            (NextSequenceNo > FNextSequenceNo) then
          begin
            FClient.NoteDroppedPackets(NextSequenceNo - FNextSequenceNo);
            FNextSequenceNo:=NextSequenceNo;
          end;
          if NOT NeedRecovery then
            for I:=0 to High(Packets) do
            begin
              if ShouldReconnectBeforePacket(Packets[I]) AND
                (NOT GetDrainRequest(DrainThrough, DrainDeadline)) then
              begin
                ApplyReconnectRequest(Target);
                Break;
              end;
              if NOT SendPacketNow(Packets[I], True) then
                Break;
              FNextSequenceNo:=Packets[I].SequenceNo + 1;
            end;
        finally
          FreePacketArray(Packets);
        end;
        if NeedRecovery then
          SendInitialSnapshot;
      end;

      if FFastReconnect then
        Break;

      if GetDrainRequest(DrainThrough, DrainDeadline) then
        Continue;
      FClient.AccountUnavailableMedia(False);
      RtmpSleepMS(10);
    end;
  finally
    Reassembler.Free;
  end;

  Result:=NOT Terminated;
end;

procedure TRtmpClientRelayThread.Execute;
var
  BackoffMS: Integer;
  DelayRemainingMS: Integer;
  ImmediateReconnect: Boolean;
begin
  BackoffMS:=FClient.Config.ReconnectDelayMS;
  if BackoffMS <= 0 then
    BackoffMS:=1000;

  while NOT Terminated do
  begin
    try
      RunStreamingSession;
    except
      on E: Exception do
      begin
        if NOT Terminated AND (FClient.CurrentState <> csStopped) then
        begin
          FClient.ChangeState(csError);
          FClient.Log(llError, 'client', E.Message);
        end;
      end;
    end;

    if NOT Terminated then
      FClient.AccountUnavailableMedia(False);
    ImmediateReconnect:=FFastReconnect;
    FFastReconnect:=False;
    CloseConnection;

    if Terminated OR (FClient.CurrentState = csStopped) then
    begin
      if FSessionEstablished AND Assigned(FClient.FOnDisconnected) then
        FClient.FOnDisconnected(FClient);
      Break;
    end;

    if FSessionEstablished AND Assigned(FClient.FOnDisconnected) then
      FClient.FOnDisconnected(FClient);
    if FSessionEstablished then
      BackoffMS:=FClient.Config.ReconnectDelayMS;

    FClient.NoteReconnect;
    FClient.ChangeState(csReconnecting);
    if ImmediateReconnect then
      FClient.Log(llInfo, 'client', 'Performing server-requested reconnect')
    else
      FClient.Log(llWarning, 'client',
        Format('Reconnecting in %d ms', [BackoffMS]));
    if Assigned(FClient.FOnReconnect) then
      FClient.FOnReconnect(FClient);

    if ImmediateReconnect then
      DelayRemainingMS:=0
    else
      DelayRemainingMS:=BackoffMS;
    while (DelayRemainingMS > 0) AND (NOT Terminated) AND
      (FClient.CurrentState <> csStopped) do
    begin
      FClient.AccountUnavailableMedia(False);
      if DelayRemainingMS > 100 then
        RtmpSleepMS(100)
      else
        RtmpSleepMS(DelayRemainingMS);
      Dec(DelayRemainingMS, 100);
    end;

    if Terminated OR (FClient.CurrentState = csStopped) then
      Break;

    if (NOT ImmediateReconnect) AND
      (BackoffMS < FClient.Config.MaxReconnectDelayMS) then
    begin
      BackoffMS:=BackoffMS * 2;
      if BackoffMS > FClient.Config.MaxReconnectDelayMS then
        BackoffMS:=FClient.Config.MaxReconnectDelayMS;
    end;
  end;

  CloseConnection;
  FClient.AccountUnavailableMedia(True);
  if FClient.CurrentState <> csStopped then
    FClient.ChangeState(csStopped);
end;

function TRtmpClientRelayThread.HandleIncomingCommand(
  const AMessage: TRtmpChunkMessage; var AResponseState: TRtmpClientResponseState): Boolean;
var
  Code: string;
  Command: TRtmpCommandMessage;
  Description: string;
  LevelName: string;
  ReconnectTcUrl: string;
  StreamIDValue: TRtmpAmf0Value;
  StatusObject: TRtmpAmf0Object;
  EnhancedCapabilities: UInt32;
begin
  Result:=True;
  Command:=TRtmpCommandMessage.Create(AMessage.Payload);
  try
    if Command.IsCommand('_result') then
    begin
      if SameValue(Command.TransactionID, 1.0, 0.001) then
      begin
        if Command.TryGetResultCapsEx(EnhancedCapabilities) then
          FClient.SetPeerEnhancedCapabilities(EnhancedCapabilities)
        else
          FClient.SetPeerEnhancedCapabilities(0);
        AResponseState.ConnectAccepted:=True;
        FClient.Log(llInfo, 'client', Format('connect accepted capsEx=0x%s',
          [IntToHex(FClient.PeerEnhancedCapabilities, 8)]));
      end
      else if SameValue(Command.TransactionID, 4.0, 0.001) then
      begin
        AResponseState.CreateStreamAccepted:=True;
        StreamIDValue:=nil;
        if Command.ArgumentCount > 3 then
          StreamIDValue:=Command[3];
        if StreamIDValue IS TRtmpAmf0Number then
          AResponseState.StreamID:=UInt32(Trunc(TRtmpAmf0Number(StreamIDValue).Value));
        FClient.Log(llInfo, 'client',
          Format('createStream accepted streamId=%d', [AResponseState.StreamID]));
      end;
    end
    else if Command.IsCommand('onStatus') then
    begin
      Code:='';
      Description:='';
      LevelName:='';
      ReconnectTcUrl:='';
      if (Command.ArgumentCount > 3) AND (Command[3] IS TRtmpAmf0Object) then
      begin
        StatusObject:=TRtmpAmf0Object(Command[3]);
        Code:=StatusObject.GetString('code');
        Description:=StatusObject.GetString('description');
        LevelName:=StatusObject.GetString('level');
        ReconnectTcUrl:=StatusObject.GetString('tcUrl');
      end;

      if SameText(Code, 'NetConnection.Connect.ReconnectRequest') then
      begin
        if NOT SameText(LevelName, 'status') then
          FClient.Log(llWarning, 'client',
            'Ignoring reconnect request whose level is not status')
        else if (FClient.Config.EnhancedCapabilities AND
          RTMP_CAPS_EX_RECONNECT) = 0 then
          FClient.Log(llWarning, 'client',
            'Ignoring reconnect request because reconnect support was not advertised')
        else if (FClient.CurrentState <> csStreaming) AND
          (NOT AResponseState.PublishAccepted) then
          FClient.Log(llWarning, 'client',
            'Ignoring reconnect request received before publish was established')
        else
        begin
          if ReconnectTcUrl <> '' then
          begin
            FReconnectTargetURL:=ResolveReconnectUrl(
              FCurrentTarget.TcUrl, ReconnectTcUrl);
            if FCurrentTarget.UseTLS AND
              (Pos('rtmp://', LowerCase(FReconnectTargetURL)) = 1) AND
              (NOT FClient.Config.AllowInsecureRedirect) then
              raise ERtmpProtocolError.Create(
                'RTMPS reconnect request attempted an insecure RTMP downgrade');
          end
          else
            FReconnectTargetURL:='';
          FReconnectRequestPending:=True;
          FReconnectRequestTick:=RtmpGetTickCount64;
          FClient.NoteReconnectRequest;
          FClient.Log(llInfo, 'client', Format(
            'Server requested reconnect tcUrl=%s description=%s',
            [ReconnectTcUrl, Description]));
        end;
      end
      else if SameText(Code, 'NetStream.Publish.Start') then
      begin
        AResponseState.PublishAccepted:=True;
        FClient.Log(llInfo, 'client', 'publish accepted');
      end
      else if SameText(Code, 'NetConnection.Connect.Success') then
      begin
        AResponseState.ConnectAccepted:=True;
        FClient.Log(llInfo, 'client', 'connect accepted');
      end
      else if IsCodeInList(Code, ['NetConnection.Connect.Rejected',
        'NetConnection.Connect.InvalidApp', 'NetConnection.Connect.Failed']) then
        SetResponseFailure(AResponseState, 'connect', Code, Description)
      else if IsCodeInList(Code, ['NetStream.Publish.']) AND
        (NOT SameText(Code, 'NetStream.Publish.Start')) then
        SetResponseFailure(AResponseState, 'publish', Code, Description)
      else if IsCodeInList(Code, ['NetStream.Failed', 'NetStream.Error']) then
      begin
        if FClient.CurrentState = csStreaming then
          raise Exception.CreateFmt('Target stream failure %s: %s', [Code, Description])
        else
          SetResponseFailure(AResponseState, 'publish', Code, Description);
      end
      else if Code <> '' then
        FClient.Log(llInfo, 'client', Format('onStatus code=%s description=%s',
          [Code, Description]));
    end
    else if Command.IsCommand('_error') then
    begin
      Code:='';
      Description:='';
      if (Command.ArgumentCount > 3) AND (Command[3] IS TRtmpAmf0Object) then
      begin
        StatusObject:=TRtmpAmf0Object(Command[3]);
        Code:=StatusObject.GetString('code');
        Description:=StatusObject.GetString('description');
      end;

      if SameValue(Command.TransactionID, 1.0, 0.001) then
        SetResponseFailure(AResponseState, 'connect', Code, Description)
      else if SameValue(Command.TransactionID, 4.0, 0.001) then
        SetResponseFailure(AResponseState, 'createStream', Code, Description)
      else if SameValue(Command.TransactionID, 2.0, 0.001) OR
        SameValue(Command.TransactionID, 3.0, 0.001) then
        FClient.Log(llWarning, 'client', Format(
          'Optional command rejected transaction=%.0f code=%s description=%s',
          [Command.TransactionID, Code, Description]))
      else if FClient.CurrentState = csStreaming then
        raise Exception.CreateFmt('RTMP target returned _error code=%s description=%s',
          [Code, Description])
      else
        SetResponseFailure(AResponseState, 'publish', Code, Description);
    end;
  finally
    Command.Free;
  end;
end;

function TRtmpClientRelayThread.ShouldReconnectBeforePacket(
  const APacket: TRtmpPacket): Boolean;
begin
  Result:=FReconnectRequestPending AND (APacket <> nil) AND
    (APacket.MessageType = mtVideo) AND APacket.HasFlag(pfIsKeyframe) AND
    (NOT APacket.HasFlag(pfIsCodecConfig));
end;

function TRtmpClientRelayThread.HandleIncomingMessage(
  const AMessage: TRtmpChunkMessage; AReassembler: TRtmpChunkReassembler;
  var AResponseState: TRtmpClientResponseState): Boolean;
var
  AbortChunkStreamID: UInt32;
  LimitTypeName: string;
  Reader: TRtmpByteReader;
  WindowSize: UInt32;
begin
  Result:=True;
  case AMessage.MessageType of
    mtAbort:
      begin
        Reader:=TRtmpByteReader.Create(AMessage.Payload);
        try
          if Reader.Remaining >= 4 then
          begin
            AbortChunkStreamID:=Reader.ReadUInt32BE;
            if AReassembler <> nil then
              AReassembler.AbortChunkStream(AbortChunkStreamID);
            FClient.Log(llInfo, 'protocol',
              Format('Server aborted chunk stream %d', [AbortChunkStreamID]));
          end;
        finally
          Reader.Free;
        end;
      end;
    mtSetChunkSize:
      begin
        Reader:=TRtmpByteReader.Create(AMessage.Payload);
        try
          FIncomingChunkSize:=Reader.ReadUInt32BE;
          FClient.Log(llInfo, 'protocol',
            Format('Server inbound chunk size changed to %d', [FIncomingChunkSize]));
        finally
          Reader.Free;
        end;
      end;
    mtWindowAckSize:
      begin
        Reader:=TRtmpByteReader.Create(AMessage.Payload);
        try
          if Reader.Remaining >= 4 then
          begin
            WindowSize:=Reader.ReadUInt32BE;
            FInboundAckWindowSize:=WindowSize;
            if WindowSize = 0 then
              FNextAcknowledgementAt:=0
            else if FNextAcknowledgementAt < FBytesReceived + WindowSize then
              FNextAcknowledgementAt:=FBytesReceived + WindowSize;
            FClient.Log(llInfo, 'protocol',
              Format('Server window acknowledgement size=%d', [WindowSize]));
            MaybeSendAcknowledgement;
          end;
        finally
          Reader.Free;
        end;
      end;
    mtSetPeerBandwidth:
      begin
        Reader:=TRtmpByteReader.Create(AMessage.Payload);
        try
          if Reader.Remaining >= 5 then
          begin
            WindowSize:=Reader.ReadUInt32BE;
            LimitTypeName:=PeerBandwidthLimitTypeName(Reader.ReadUInt8);
            if (WindowSize <> 0) AND (FLastSentWindowAckSize <> WindowSize) then
              SendWindowAckSize(WindowSize);
            if (FInboundAckWindowSize = 0) AND (WindowSize <> 0) then
            begin
              FInboundAckWindowSize:=WindowSize;
              FNextAcknowledgementAt:=FBytesReceived + WindowSize;
            end;
            FClient.Log(llInfo, 'protocol',
              Format('Server peer bandwidth=%d limit=%s', [WindowSize, LimitTypeName]));
          end;
        finally
          Reader.Free;
        end;
      end;
    mtAck:
      ;
    mtUserControl:
      Result:=HandleIncomingUserControl(AMessage);
    mtCommandAMF3:
      raise Exception.Create(
        'RTMP target used unsupported AMF3 command messages; use objectEncoding=0');
    mtCommandAMF0:
      Result:=HandleIncomingCommand(AMessage, AResponseState);
  end;
end;

function TRtmpClientRelayThread.HandleIncomingUserControl(
  const AMessage: TRtmpChunkMessage): Boolean;
var
  EventType: Word;
  Reader: TRtmpByteReader;
  Value1: UInt32;
begin
  Result:=True;
  Reader:=TRtmpByteReader.Create(AMessage.Payload);
  try
    if Reader.Remaining < 2 then
      Exit;

    EventType:=Reader.ReadUInt16BE;
    Value1:=0;
    if Reader.Remaining >= 4 then
      Value1:=Reader.ReadUInt32BE;

    case EventType of
      Ord(ucPingRequest):
        begin
          SendUserControl(Ord(ucPingResponse), Value1);
          FClient.Log(llInfo, 'protocol',
            Format('Responded to server ping timestamp=%d', [Value1]));
        end;
    else
      FClient.Log(llDebug, 'protocol',
        Format('Server UserControl %s(%d)', [UserControlEventName(EventType), EventType]));
    end;
  finally
    Reader.Free;
  end;
end;

function TRtmpClientRelayThread.IsStreamingFailureCode(const ACode: string): Boolean;
begin
  Result:=IsCodeInList(ACode, ['NetStream.Publish.', 'NetStream.Failed',
    'NetStream.Error', 'NetConnection.Connect.Rejected',
    'NetConnection.Connect.InvalidApp', 'NetConnection.Connect.Failed']) AND
    (NOT SameText(ACode, 'NetStream.Publish.Start'));
end;

procedure TRtmpClientRelayThread.MaybeSendAcknowledgement;
begin
  if (FInboundAckWindowSize = 0) OR (FBytesReceived < FNextAcknowledgementAt) then
    Exit;

  SendWindowAcknowledgement(UInt32(FBytesReceived AND High(UInt32)));
  while FNextAcknowledgementAt <= FBytesReceived do
    Inc(FNextAcknowledgementAt, FInboundAckWindowSize);
end;

procedure TRtmpClientRelayThread.NoteBytesReceived(ACount: Integer);
begin
  if ACount <= 0 then
    Exit;

  Inc(FBytesReceived, UInt64(ACount));
  MaybeSendAcknowledgement;
end;

function TRtmpClientRelayThread.MapPacketTimestamp(const APacket: TRtmpPacket): UInt32;
var
  Delta: UInt32;
begin
  if APacket = nil then
    Exit(0);

  case FClient.Config.TimestampMode of
    tmPassThrough:
      Result:=APacket.Timestamp;
    tmRebased:
      begin
        if NOT FTimestampStateInitialized then
        begin
          FTimestampBaseSource:=APacket.Timestamp;
          FLastSourceTimestamp:=APacket.Timestamp;
          FLastOutboundTimestamp:=0;
          FTimestampStateInitialized:=True;
        end;

        if APacket.Timestamp >= FTimestampBaseSource then
          Result:=APacket.Timestamp - FTimestampBaseSource
        else
          Result:=0;

        FLastSourceTimestamp:=APacket.Timestamp;
        FLastOutboundTimestamp:=Result;
      end;
    tmSmoothed:
      begin
        if NOT FTimestampStateInitialized then
        begin
          FTimestampBaseSource:=APacket.Timestamp;
          FLastSourceTimestamp:=APacket.Timestamp;
          FLastOutboundTimestamp:=0;
          FTimestampStateInitialized:=True;
          Exit(0);
        end;

        if APacket.Timestamp >= FLastSourceTimestamp then
          Delta:=APacket.Timestamp - FLastSourceTimestamp
        else
          Delta:=0;

        Result:=FLastOutboundTimestamp + Delta;
        FLastSourceTimestamp:=APacket.Timestamp;
        FLastOutboundTimestamp:=Result;
      end;
  else
    Result:=APacket.Timestamp;
  end;
end;

function TRtmpClientRelayThread.PerformHandshake: Boolean;
var
  C0C1: TBytes;
  C2: TBytes;
  S0: TBytes;
  S1: TBytes;
  S2: TBytes;
begin
  Result:=False;
  C0C1:=TRtmpHandshake.BuildC0C1;
  SendBytes(C0C1);

  if NOT ReadExact(1, S0) then
    Exit;
  if S0[0] <> RTMP_VERSION then
    raise ERtmpProtocolError.CreateFmt('Unsupported RTMP version %d', [S0[0]]);

  if NOT ReadExact(RTMP_HANDSHAKE_SIZE, S1) then
    Exit;
  C2:=TRtmpHandshake.BuildC2(S1);
  SendBytes(C2);

  if NOT ReadExact(RTMP_HANDSHAKE_SIZE, S2) then
    Exit;

  FClient.Log(llInfo, 'client', 'Outbound RTMP handshake completed');
  Result:=True;
end;

procedure TRtmpClientRelayThread.ResetTimestampState;
begin
  FTimestampBaseSource:=0;
  FLastSourceTimestamp:=0;
  FLastOutboundTimestamp:=0;
  FTimestampStateInitialized:=False;
end;

procedure TRtmpClientRelayThread.RaiseResponseFailure(
  const AResponseState: TRtmpClientResponseState; const ADefaultStage: string);
var
  FailureStage: string;
begin
  if NOT AResponseState.Failed then
    Exit;

  FailureStage:=AResponseState.FailureStage;
  if FailureStage = '' then
    FailureStage:=ADefaultStage;

  raise Exception.CreateFmt('RTMP target rejected %s code=%s description=%s',
    [FailureStage, AResponseState.FailureCode, AResponseState.FailureDescription]);
end;

procedure TRtmpClientRelayThread.SetResponseFailure(
  var AResponseState: TRtmpClientResponseState; const AStage, ACode,
  ADescription: string);
begin
  if AResponseState.Failed then
    Exit;

  AResponseState.Failed:=True;
  AResponseState.FailureStage:=AStage;
  AResponseState.FailureCode:=ACode;
  AResponseState.FailureDescription:=ADescription;
  FClient.Log(llWarning, 'client', Format(
    'Target rejected %s code=%s description=%s', [AStage, ACode, ADescription]));

  if (FClient.CurrentState = csStreaming) AND IsStreamingFailureCode(ACode) then
    RaiseResponseFailure(AResponseState, AStage);
end;

procedure TRtmpClientRelayThread.PumpIncomingMessages(
  AReassembler: TRtmpChunkReassembler; ATimeoutMS: Integer;
  var AResponseState: TRtmpClientResponseState);
var
  Buffer: TBytes;
  MessageOut: TRtmpChunkMessage;
begin
  if NOT Assigned(AReassembler) then
    Exit;

  if ReadOneOrMoreBytes(ATimeoutMS, Buffer) then
  begin
    AReassembler.InChunkSize:=FIncomingChunkSize;
    AReassembler.AppendBytes(Buffer);
    while AReassembler.TryReadMessage(MessageOut) do
    begin
      HandleIncomingMessage(MessageOut, AReassembler, AResponseState);
      AReassembler.InChunkSize:=FIncomingChunkSize;
    end;
  end;
end;

function TRtmpClientRelayThread.ReadExact(ACount: Integer; out ABytes: TBytes): Boolean;
var
  Offset: Integer;
  Received: Integer;
begin
  Result:=False;
  Offset:=0;
  SetLength(ABytes, ACount);
  while Offset < ACount do
  begin
    if Terminated then
      Exit;
    try
      Received:=FConnection.Receive(ABytes[Offset], ACount - Offset,
        FClient.Config.ConnectTimeoutMS);
    except
      if Terminated OR (FClient.CurrentState = csStopped) then
        Exit(False);
      raise;
    end;
    if Received <= 0 then
    begin
      if NOT FConnection.Connected then
        Exit(False);
      Continue;
    end;
    Inc(Offset, Received);
  end;
  Result:=True;
end;

function TRtmpClientRelayThread.ReadOneOrMoreBytes(ATimeoutMS: Integer;
  out ABytes: TBytes): Boolean;
var
  Buffer: array[0..8191] of Byte;
  Received: Integer;
begin
  Result:=False;
  ABytes:=nil;
  if NOT Assigned(FConnection) then
    Exit;

  try
    Received:=FConnection.Receive(Buffer, SizeOf(Buffer), ATimeoutMS);
  except
    if Terminated OR (FClient.CurrentState = csStopped) then
      Exit(False);
    raise;
  end;
  if Received <= 0 then
  begin
    if (NOT Terminated) AND (NOT FConnection.Connected) then
      raise ERtmpTransportError.Create('Outbound socket closed by peer');
    Exit;
  end;

  SetLength(ABytes, Received);
  Move(Buffer[0], ABytes[0], Received);
  NoteBytesReceived(Received);
  Result:=True;
end;

procedure TRtmpClientRelayThread.SendBytes(const ABytes: TBytes);
begin
  if Length(ABytes) = 0 then
    Exit;
  SendBuffer(@ABytes[0], Length(ABytes));
end;

procedure TRtmpClientRelayThread.SendBuffer(ABuffer: Pointer; ACount: Integer);
var
  Cursor: PByte;
  Deadline, NowTick: TRtmpTick;
  Through: UInt64;
  Offset: Integer;
  Sent: Integer;
  SendTimeout, Timeout: Integer;
begin
  if ACount <= 0 then
    Exit;

  if ABuffer = nil then
    raise ERtmpTransportError.Create('Cannot send nil buffer');

  SendTimeout:=FClient.Config.SendTimeoutMS;
  if SendTimeout <= 0 then
    SendTimeout:=10000;
  Cursor:=PByte(ABuffer);
  Offset:=0;
  while Offset < ACount do
  begin
    if Terminated then
      raise ERtmpTransportError.Create('Outbound socket send cancelled');
    Timeout:=SendTimeout;
    if GetDrainRequest(Through, Deadline) then
    begin
      NowTick:=RtmpGetTickCount64;
      if NowTick >= Deadline then
        raise ERtmpTransportError.Create('Drain deadline expired');
      if Deadline - NowTick < UInt64(Timeout) then
        Timeout:=Integer(Deadline - NowTick);
    end;
    Sent:=FConnection.Send(Cursor^, ACount - Offset, Timeout);
    if Sent <= 0 then
      raise ERtmpTransportError.Create('Outbound socket send timed out or failed');
    Inc(Cursor, Sent);
    Inc(Offset, Sent);
  end;
end;

procedure TRtmpClientRelayThread.SendOwnedCommandMessage(AChunkStreamID,
  AMessageStreamID: UInt32; const AValues: array of TObject);
var
  I: Integer;
  Payload: TBytes;
  Values: TRtmpAmf0ValueList;
begin
  Values:=nil;
  try
    Values:=TRtmpAmf0ValueList.Create(False);
    for I:=0 to High(AValues) do
    begin
      if AValues[I] IS TRtmpAmf0Value then
        Values.AddValue(TRtmpAmf0Value(AValues[I]))
      else
        raise Exception.Create('SendOwnedCommandMessage only accepts TRtmpAmf0Value objects');
    end;
    Payload:=TRtmpAmf0.EncodeValues(Values);
  finally
    Values.Free;
    for I:=0 to High(AValues) do
      AValues[I].Free;
  end;

  SendRtmpMessage(AChunkStreamID, AMessageStreamID,
    RtmpMessageTypeID(mtCommandAMF0), 0, Payload);
end;

procedure TRtmpClientRelayThread.SendInitialSnapshot;
var
  FirstAvailable: UInt64;
  Headers: TRtmpPacketArray;
  HeadersTruncated: Boolean;
  I: Integer;
  NextSequenceNo: UInt64;
  Packets: TRtmpPacketArray;
begin
  if (FClient = nil) OR (FClient.FBuffer = nil) then
    Exit;
  FBootstrapPending:=False;

  HeadersTruncated:=False;
  if FClient.Config.ReaderBatchMaxPackets > 0 then
    Headers:=FClient.FBuffer.GetCodecHeadersSnapshotBounded(
      FClient.Config.ReaderBatchMaxPackets,
      FClient.Config.ReaderBatchMaxBytes, HeadersTruncated)
  else
    Headers:=FClient.FBuffer.GetCodecHeadersSnapshot;
  try
    if HeadersTruncated then
      raise Exception.Create('Codec header snapshot exceeds reader limits');
    SetLength(FBootstrapHeaderOrdinals, Length(Headers));
    for I:=0 to High(Headers) do
    begin
      if NOT SendPacketNow(Headers[I]) then
        Exit;
      FBootstrapHeaderOrdinals[I]:=Headers[I].BufferOrdinal;
      if Headers[I].SequenceNo >= FNextSequenceNo then
        FNextSequenceNo:=Headers[I].SequenceNo + 1;
    end;
  finally
    FreePacketArray(Headers);
  end;

  if (FClient.Config.ReaderBatchMaxPackets > 0) AND
    FClient.FBuffer.GetStats.HasVideoConfig then
  begin
    FNextSequenceNo:=FClient.FBuffer.GetCoherentBootstrapSequenceNo(
      FClient.Config.ReaderMaxLagMS);
    if FNextSequenceNo = 0 then
    begin
      FBootstrapPending:=True;
      Exit;
    end;
    FBootstrapPending:=False;
  end else
    FNextSequenceNo:=FClient.FBuffer.GetBootstrapSequenceNo(FNextSequenceNo);
  FirstAvailable:=0;
  NextSequenceNo:=FNextSequenceNo;
  if FClient.Config.ReaderBatchMaxPackets > 0 then
    Packets:=FClient.FBuffer.GetSinceSequenceSnapshotBounded(
      FNextSequenceNo, FClient.Config.ReaderBatchMaxPackets,
      FClient.Config.ReaderBatchMaxBytes,
      FClient.Config.ReaderMaxLagMS, FirstAvailable, NextSequenceNo)
  else
    Packets:=FClient.FBuffer.GetSinceSequenceSnapshot(FNextSequenceNo);
  try
    for I:=0 to High(Packets) do
    begin
      if Packets[I].SequenceNo < FNextSequenceNo then
        Continue;
      if NOT SendPacketNow(Packets[I], True) then
        Exit;
      FNextSequenceNo:=Packets[I].SequenceNo + 1;
    end;
  finally
    FreePacketArray(Packets);
  end;
  if (FClient.Config.ReaderBatchMaxPackets > 0) AND
    (Length(Packets) = 0) AND (NextSequenceNo > FNextSequenceNo) then
  begin
    FClient.NoteDroppedPackets(NextSequenceNo - FNextSequenceNo);
    FNextSequenceNo:=NextSequenceNo;
  end;
end;

function TRtmpClientRelayThread.SendPacketNow(const APacket: TRtmpPacket;
  AAdvanceReader: Boolean; ADraining: Boolean): Boolean;
var
  ChunkStreamID: UInt32;
  Deadline: TRtmpTick;
  Through: UInt64;
  OutTimestamp: UInt32;
begin
  Result:=False;
  if Terminated OR (APacket = nil) then
    Exit;
  if GetDrainRequest(Through, Deadline) then
  begin
    if APacket.BufferOrdinal > Through then
      Exit;
    if AAdvanceReader AND (NOT ADraining) then
      Exit;
  end;

  case APacket.MessageType of
    mtAudio:
      ChunkStreamID:=4;
    mtVideo:
      ChunkStreamID:=6;
    mtDataAMF0, mtDataAMF3:
      ChunkStreamID:=5;
  else
    ChunkStreamID:=0;
  end;

  OutTimestamp:=0;
  if ChunkStreamID <> 0 then
  begin
    OutTimestamp:=MapPacketTimestamp(APacket);
    SendRtmpMessage(ChunkStreamID, FMessageStreamID,
      RtmpMessageTypeID(APacket.MessageType), OutTimestamp,
      APacket.Payload.Bytes);
    FClient.NoteSentPacket(APacket);
  end;
  if AAdvanceReader AND (APacket.BufferOrdinal > FLastBufferOrdinal) then
  begin
    // A normal batch can already be in flight when the caller captures the cutoff.
    if (NOT ADraining) AND (APacket.BufferOrdinal > FLastBufferOrdinal + 1) AND
      GetDrainRequest(Through, Deadline) then
      FDrainSawGap:=FDrainSawGap OR HasDrainGap(APacket.BufferOrdinal - 1);
    FLastBufferOrdinal:=APacket.BufferOrdinal;
  end;
  Result:=True;

  if (ChunkStreamID <> 0) AND (APacket.HasFlag(pfIsCodecConfig) OR APacket.HasFlag(pfIsKeyframe)) then
    FClient.Log(llInfo, 'client',
      Format('Relay packet seq=%d type=%d inTs=%d outTs=%d size=%d keyframe=%s config=%s',
        [APacket.SequenceNo, Ord(APacket.MessageType), APacket.Timestamp,
         OutTimestamp, APacket.PayloadSize,
         BoolToStr(APacket.HasFlag(pfIsKeyframe), True),
         BoolToStr(APacket.HasFlag(pfIsCodecConfig), True)]));
end;

procedure TRtmpClientRelayThread.SendProtocolDefaults;
begin
  SendSetChunkSize(FClient.FOutChunkSize);
end;

procedure TRtmpClientRelayThread.SendRtmpMessage(AChunkStreamID,
  AMessageStreamID: UInt32; AMessageTypeID: Byte; ATimestamp: UInt32;
  const APayload: TBytes);
var
  ChunkDataSize: Integer;
  ChunkOffset: Integer;
  Header: TRtmpChunkMessageHeader;
  Writer: TRtmpByteWriter;
begin
  Header:=Default(TRtmpChunkMessageHeader);
  Header.HeaderFormat:=hfType0;
  Header.Timestamp:=ATimestamp;
  Header.MessageLength:=Length(APayload);
  Header.MessageTypeID:=AMessageTypeID;
  Header.MessageStreamID:=AMessageStreamID;
  Header.HasExtendedTimestamp:=ATimestamp >= RTMP_TIMESTAMP_EXTENDED;

  Writer:=TRtmpByteWriter.Create(Integer(FClient.FOutChunkSize) + 32);
  try
    ChunkOffset:=0;
    while ChunkOffset < Length(APayload) do
    begin
      Writer.Clear;
      if ChunkOffset = 0 then
      begin
        WriteChunkBasicHeader(Writer, hfType0, AChunkStreamID);
        WriteChunkMessageHeader(Writer, Header);
      end
      else
      begin
        WriteChunkBasicHeader(Writer, hfType3, AChunkStreamID);
        if Header.HasExtendedTimestamp then
          Writer.WriteUInt32BE(ATimestamp);
      end;

      ChunkDataSize:=Length(APayload) - ChunkOffset;
      if ChunkDataSize > Integer(FClient.FOutChunkSize) then
        ChunkDataSize:=FClient.FOutChunkSize;

      Writer.WriteBytesRange(APayload, ChunkOffset, ChunkDataSize);
      SendBuffer(Writer.Data, Writer.Size);
      Inc(ChunkOffset, ChunkDataSize);
    end;

    if Length(APayload) = 0 then
    begin
      Writer.Clear;
      WriteChunkBasicHeader(Writer, hfType0, AChunkStreamID);
      WriteChunkMessageHeader(Writer, Header);
      SendBuffer(Writer.Data, Writer.Size);
    end;
  finally
    Writer.Free;
  end;
end;

procedure TRtmpClientRelayThread.SendSetChunkSize(AChunkSize: UInt32);
var
  Writer: TRtmpByteWriter;
begin
  Writer:=TRtmpByteWriter.Create;
  try
    Writer.WriteUInt32BE(AChunkSize);
    SendRtmpMessage(2, 0, RtmpMessageTypeID(mtSetChunkSize), 0, Writer.ToBytes);
  finally
    Writer.Free;
  end;
end;

procedure TRtmpClientRelayThread.SendUserControl(AEventType: Word;
  AValue1: UInt32);
var
  Writer: TRtmpByteWriter;
begin
  Writer:=TRtmpByteWriter.Create;
  try
    Writer.WriteUInt16BE(AEventType);
    Writer.WriteUInt32BE(AValue1);
    SendRtmpMessage(2, 0, RtmpMessageTypeID(mtUserControl), 0, Writer.ToBytes);
  finally
    Writer.Free;
  end;
end;

procedure TRtmpClientRelayThread.SendWindowAckSize(AWindowSize: UInt32);
var
  Writer: TRtmpByteWriter;
begin
  Writer:=TRtmpByteWriter.Create;
  try
    Writer.WriteUInt32BE(AWindowSize);
    SendRtmpMessage(2, 0, RtmpMessageTypeID(mtWindowAckSize), 0, Writer.ToBytes);
    FLastSentWindowAckSize:=AWindowSize;
  finally
    Writer.Free;
  end;
end;

procedure TRtmpClientRelayThread.SendWindowAcknowledgement(ASequence: UInt32);
var
  Writer: TRtmpByteWriter;
begin
  Writer:=TRtmpByteWriter.Create;
  try
    Writer.WriteUInt32BE(ASequence);
    SendRtmpMessage(2, 0, RtmpMessageTypeID(mtAck), 0, Writer.ToBytes);
  finally
    Writer.Free;
  end;
end;

function TRtmpClientRelayThread.WaitForSessionReady(
  AReassembler: TRtmpChunkReassembler;
  var AResponseState: TRtmpClientResponseState; ATimeoutMS: Integer): Boolean;
var
  Deadline: UInt64;
begin
  Result:=False;
  Deadline:=RtmpGetTickCount64 + UInt64(ATimeoutMS);
  while NOT Terminated do
  begin
    PumpIncomingMessages(AReassembler, 250, AResponseState);
    if AResponseState.ConnectAccepted AND AResponseState.CreateStreamAccepted then
      Exit(True);
    if RtmpGetTickCount64 >= Deadline then
      Exit(False);
  end;
end;

constructor TRtmpClient.Create;
begin
  inherited Create;
  Initialize(DefaultRtmpClientConfig);
end;

constructor TRtmpClient.Create(const AConfig: TRtmpClientConfig);
begin
  inherited Create;
  Initialize(AConfig);
end;

procedure TRtmpClient.Initialize(const AConfig: TRtmpClientConfig);
begin
  FLock:=TCriticalSection.Create;
  FConfig:=AConfig;
  FPeerEnhancedCapabilities:=0;
  FLog:=TRtmpLogSink.Create;
  FState:=csStopped;
  FTransactionID:=1.0;
  FTransportFactory:=TRtmpPlatformTransportFactory.Create;
  FRelayThread:=nil;
  FOutChunkSize:=UInt32(FConfig.OutChunkSize);
  ResetStats;
end;

function TRtmpClient.GetPeerEnhancedCapabilities: UInt32;
begin
  FLock.Acquire;
  try
    Result:=FPeerEnhancedCapabilities;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpClient.SetPeerEnhancedCapabilities(AValue: UInt32);
begin
  FLock.Acquire;
  try
    FPeerEnhancedCapabilities:=AValue;
  finally
    FLock.Release;
  end;
end;

destructor TRtmpClient.Destroy;
begin
  if FLog <> nil then
    Stop;
  FDrainDone.Free;
  FLock.Free;
  FLog.Free;
  inherited Destroy;
end;

procedure TRtmpClient.AttachBuffer(ABuffer: TRtmpCircularBuffer);
var
  FirstOrdinal, LastOrdinal: UInt64;
begin
  FBuffer:=ABuffer;
  FDeliveryFinalized:=False;
  FDeliveryBaseline:=0;
  if ABuffer <> nil then
  begin
    ABuffer.GetMediaPacketRange(0, FirstOrdinal, LastOrdinal);
    FDeliveryBaseline:=LastOrdinal;
  end;
  FStats.FAccountedMediaOrdinal:=FDeliveryBaseline;
end;

procedure TRtmpClient.ChangeState(AState: TRtmpClientState);
begin
  FLock.Acquire;
  try
    FState:=AState;
  finally
    FLock.Release;
  end;
end;

function TRtmpClient.CurrentState: TRtmpClientState;
begin
  FLock.Acquire;
  try
    Result:=FState;
  finally
    FLock.Release;
  end;
end;

function TRtmpClient.GetState: TRtmpClientState;
begin
  Result:=CurrentState;
end;

function TRtmpClient.GetStats: TRtmpClientStats;
begin
  FLock.Acquire;
  try
    RecalculateBitrate;
    Result:=FStats;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpClient.Log(ALevel: TRtmpLogLevel; const ACategory,
  AMessage: string);
begin
  FLog.Log(Self, ALevel, ACategory, AMessage);
end;

procedure TRtmpClient.NoteReconnect;
begin
  FLock.Acquire;
  try
    Inc(FStats.Reconnects);
  finally
    FLock.Release;
  end;
end;

procedure TRtmpClient.NoteReconnectRequest;
begin
  FLock.Acquire;
  try
    Inc(FStats.ReconnectRequests);
  finally
    FLock.Release;
  end;
end;

procedure TRtmpClient.NoteDroppedPackets(ACount: UInt64);
begin
  if ACount = 0 then
    Exit;
  FLock.Acquire;
  try
    Inc(FStats.DroppedPackets, ACount);
  finally
    FLock.Release;
  end;
end;

procedure TRtmpClient.AccountUnavailableMedia(AFinal: Boolean);
var
  FirstOrdinal, LastOrdinal, ThroughOrdinal: UInt64;
  MaxAgeMS: UInt64;
begin
  if FBuffer = nil then
    Exit;
  MaxAgeMS:=0;
  if FConfig.ReaderBatchMaxPackets > 0 then
    MaxAgeMS:=FConfig.ReaderMaxLagMS;
  // The worker calls this between sends; Stop also calls it after joining.
  // An in-flight write must finish or fail before finalizing its loss.
  FBuffer.GetMediaPacketRange(MaxAgeMS, FirstOrdinal, LastOrdinal, FConfig.ReaderBatchMaxPackets > 0);
  ThroughOrdinal:=FirstOrdinal - 1;
  if AFinal then
    ThroughOrdinal:=LastOrdinal;
  FLock.Acquire;
  try
    if FDrainRequested AND (ThroughOrdinal > FDrainMediaOrdinal) then
      ThroughOrdinal:=FDrainMediaOrdinal;
    if ThroughOrdinal > FStats.FAccountedMediaOrdinal then
    begin
      Inc(FStats.FDroppedMediaPackets, ThroughOrdinal - FStats.FAccountedMediaOrdinal);
      FStats.FAccountedMediaOrdinal:=ThroughOrdinal;
    end;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpClient.SetDeliveryBaseline(AOrdinal: UInt64);
begin
  FLock.Acquire;
  try
    if FRelayThread <> nil then
      raise EInvalidOpException.Create('Delivery baseline requires a stopped client');
    FDeliveryBaseline:=AOrdinal;
    FStats.FAccountedMediaOrdinal:=AOrdinal;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpClient.NoteSentPacket(const APacket: TRtmpPacket);
begin
  if APacket = nil then
    Exit;

  FLock.Acquire;
  try
    if APacket.MediaOrdinal > FStats.FAccountedMediaOrdinal then
    begin
      Inc(FStats.FDroppedMediaPackets, APacket.MediaOrdinal - FStats.FAccountedMediaOrdinal - 1);
      Inc(FStats.FForwardedMediaPackets);
      FStats.FAccountedMediaOrdinal:=APacket.MediaOrdinal;
    end;
    Inc(FStats.PacketsSent);
    Inc(FStats.BytesSent, UInt64(APacket.PayloadSize));
    if APacket.SequenceNo > FStats.LastPacketSequence then
      FStats.LastPacketSequence:=APacket.SequenceNo;
    FStats.LastSendTick:=RtmpGetTickCount64;
    RecalculateBitrate;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpClient.RecalculateBitrate;
var
  DeltaBytes: UInt64;
  DeltaMS: UInt64;
  NowTick: TRtmpTick;
  UptimeMS: UInt64;
begin
  NowTick:=RtmpGetTickCount64;
  UptimeMS:=NowTick - FStartedAt;
  if UptimeMS > 0 then
    FStats.AverageBitrate:=(FStats.BytesSent * 8.0 * 1000.0) / UptimeMS
  else
    FStats.AverageBitrate:=0.0;

  DeltaMS:=NowTick - FLastBitrateTick;
  if DeltaMS > 0 then
  begin
    DeltaBytes:=FStats.BytesSent - FLastBitrateBytes;
    FStats.CurrentBitrate:=(DeltaBytes * 8.0 * 1000.0) / DeltaMS;
    FLastBitrateTick:=NowTick;
    FLastBitrateBytes:=FStats.BytesSent;
  end
  else
    FStats.CurrentBitrate:=0.0;
end;

procedure TRtmpClient.ResetStats;
begin
  FLock.Acquire;
  try
    FillChar(FStats, SizeOf(FStats), 0);
    FStartedAt:=RtmpGetTickCount64;
    FLastBitrateTick:=FStartedAt;
    FLastBitrateBytes:=0;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpClient.SendPacket(const APacket: TRtmpPacket);
begin
  if APacket = nil then
    Exit;

  NoteSentPacket(APacket);
end;

procedure TRtmpClient.RequestStop;
var
  Connection: IRtmpConnection;
  Interruptible: IRtmpInterruptibleConnection;
begin
  FLock.Acquire;
  try
    FState:=csStopped;
    if FRelayThread <> nil then
      FRelayThread.Terminate;
    if FDrainRequested AND (NOT FDrainFinished) then
    begin
      FDrainResult:=drDisconnected;
      FDrainFinished:=True;
      FDrainDone.SetEvent;
    end;
    Connection:=FConnection;
    if Connection <> nil then
    begin
      if Supports(Connection, IRtmpInterruptibleConnection, Interruptible) then
        Interruptible.Interrupt;
    end;
  finally
    FLock.Release;
  end;
  if (Connection <> nil) AND (Interruptible = nil) then
    Connection.Close;
end;

procedure TRtmpClient.CompleteDrain(AResult: TRtmpDrainResult);
begin
  FLock.Acquire;
  try
    if FDrainRequested AND (NOT FDrainFinished) then
    begin
      if (AResult <> drTimedOut) AND (RtmpGetTickCount64 >= FDrainDeadline) then
        AResult:=drTimedOut;
      FDrainResult:=AResult;
      FDrainFinished:=True;
      FDrainDone.SetEvent;
    end;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpClient.Start;
var
  EnhancedCodecArray: TRtmpAmf0StrictArray;
begin
  if Trim(FConfig.EnhancedCodecs) <> '' then
  begin
    EnhancedCodecArray:=BuildEnhancedCodecArray(FConfig.EnhancedCodecs);
    EnhancedCodecArray.Free;
  end;

  if (FConfig.RequiredAudioTrackID < -1) OR
    (FConfig.RequiredAudioTrackID > 255) then
    raise ERangeError.CreateFmt('Required audio track ID %d is outside -1..255',
      [FConfig.RequiredAudioTrackID]);
  if FConfig.ReconnectBoundaryTimeoutMS < 0 then
    raise ERangeError.CreateFmt(
      'Reconnect boundary timeout %d ms must not be negative',
      [FConfig.ReconnectBoundaryTimeoutMS]);
  if (FConfig.ReaderBatchMaxPackets < 0) OR
    ((FConfig.ReaderBatchMaxPackets = 0) <> (FConfig.ReaderBatchMaxBytes = 0)) then
    raise ERangeError.Create('Reader batch limits must both be enabled or disabled');

  FLock.Acquire;
  try
    if FStopping OR (FRelayThread <> nil) OR (FState <> csStopped) then
      Exit;
    FillChar(FStats, SizeOf(FStats), 0);
    FStats.FAccountedMediaOrdinal:=FDeliveryBaseline;
    FDeliveryFinalized:=False;
    FDrainRequested:=False;
    FStartedAt:=RtmpGetTickCount64;
    FLastBitrateTick:=FStartedAt;
    FLastBitrateBytes:=0;
    FOutChunkSize:=UInt32(FConfig.OutChunkSize);
    if FOutChunkSize = 0 then
      FOutChunkSize:=4096;
    FRelayThread:=TRtmpClientRelayThread.Create(Self);
    try
      FRelayThread.Start;
    except
      FreeAndNil(FRelayThread);
      raise;
    end;
  finally
    FLock.Release;
  end;
end;

procedure TRtmpClient.Stop;
var
  RelayThread: TThread;
begin
  FLock.Acquire;
  try
    if FStopping then
      Exit;
    RelayThread:=FRelayThread;
    if (RelayThread <> nil) AND (RelayThread.ThreadID = TThread.CurrentThread.ThreadID) then
    begin
      RequestStop;
      Exit;
    end;
    FStopping:=True;
  finally
    FLock.Release;
  end;
  FinishStop(RelayThread);
end;

function TRtmpClient.StopAndDrain(ATimeoutMS: Cardinal): TRtmpDrainResult;
var
  CanDrain: Boolean;
  Deadline, NowTick: TRtmpTick;
  RelayThread: TThread;
  WaitMS: Cardinal;
  WaitResult: TWaitResult;
begin
  Deadline:=RtmpGetTickCount64 + ATimeoutMS;
  FLock.Acquire;
  try
    RelayThread:=FRelayThread;
    if (RelayThread <> nil) AND (RelayThread.ThreadID = TThread.CurrentThread.ThreadID) then
      raise EInvalidOpException.Create('StopAndDrain must be called outside the relay thread');
    if FStopping then
      Exit(drDisconnected);
    if FDeliveryFinalized then
      Exit(drDisconnected);

    FDrainPacketOrdinal:=0;
    FDrainMediaOrdinal:=0;
    if FBuffer <> nil then
      FBuffer.GetDrainPoint(FDrainPacketOrdinal, FDrainMediaOrdinal);
    FDrainDeadline:=Deadline;
    CanDrain:=(FState = csStreaming) AND (FConnection <> nil) AND (RelayThread <> nil);
    if CanDrain then
    begin
      if FDrainDone = nil then
        FDrainDone:=TEvent.Create(nil, True, False, '')
      else
        FDrainDone.ResetEvent;
    end;
    FDrainResult:=drDisconnected;
    FDrainFinished:=NOT CanDrain;
    FDrainRequested:=True;
    FStopping:=True;
  finally
    FLock.Release;
  end;

  try
    if CanDrain then
    begin
      repeat
        NowTick:=RtmpGetTickCount64;
        if NowTick >= Deadline then
        begin
          CompleteDrain(drTimedOut);
          Break;
        end;
        WaitMS:=Cardinal(Deadline - NowTick);
        if WaitMS > Cardinal(High(Integer)) then
          WaitMS:=High(Integer);
        WaitResult:=FDrainDone.WaitFor(WaitMS);
        if WaitResult = wrError then
          CompleteDrain(drDisconnected);
      until WaitResult <> wrTimeout;
    end;
  finally
    Result:=FinishStop(RelayThread);
  end;
end;

function TRtmpClient.FinishStop(ARelayThread: TThread): TRtmpDrainResult;
var
  DrainFinishedByWorker: Boolean;
begin
  try
    FLock.Acquire;
    try
      DrainFinishedByWorker:=FDrainRequested AND FDrainFinished AND
        (FDrainResult IN [drDrained, drPacketsDropped]);
    finally
      FLock.Release;
    end;
    if NOT DrainFinishedByWorker then
      RequestStop;
    if ARelayThread <> nil then
      ARelayThread.WaitFor;
    if NOT FDeliveryFinalized then
    begin
      AccountUnavailableMedia(True);
      FDeliveryFinalized:=True;
    end;
  finally
    FLock.Acquire;
    try
      FreeAndNil(FRelayThread);
      Result:=FDrainResult;
      FDrainRequested:=False;
      FState:=csStopped;
      FStopping:=False;
    finally
      FLock.Release;
    end;
  end;

  Log(llInfo, 'client', 'Client relay stopped');
end;

end.
