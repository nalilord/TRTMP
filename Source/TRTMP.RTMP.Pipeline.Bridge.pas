unit TRTMP.RTMP.Pipeline.Bridge;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  Classes, SysUtils, SyncObjs, TRTMP.Core.Media, TRTMP.Core.Audio, TRTMP.Core.Routing, TRTMP.RTMP.Auth,
  TRTMP.RTMP.Pipeline, TRTMP.RTMP.Media.Packet, TRTMP.RTMP.Media.Bridge;

type
  TRtmpBridgeConfig = record
    AACToOpus: IMediaAudioFactory;
    MaxPackets, MaxBytes, AudioID, VideoID: Integer;
    MaxAgeMS: Cardinal;
    class function CreateDefault: TRtmpBridgeConfig; static;
  end;

  TRtmpBridgeStats = record
    Enqueued, Dropped, Errors: UInt64;
    LastResult: TBridgeResult;
  end;

  // Assign both PacketSink and PublishAdmission before starting the server.
  // Stop the server before disposing this sink and its router.
  TRtmpToMediaSink = class(TRtmpPacketSink)
  private
    FAdmission: IRtmpPublishAdmission;
    FRegistry: TObject;
  public
    constructor Create(Router: TMediaRouter; const Config: TRtmpBridgeConfig);
    procedure HandlePacket(const ASourceID: string; APacket: TRtmpPacket); override;
    function GetStats(const Path: string): TRtmpBridgeStats;
    property PublishAdmission: IRtmpPublishAdmission read FAdmission;
  end;

implementation

uses
  TRTMP.Core.Compat, TRTMP.RTMP.Types;

type
  TPending = record
    Packet: TRtmpPacket;
    EnqueuedMS: UInt64;
    Gap: Boolean;
    LostHeaders: set of TMediaKind;
  end;

  // A worker and its queue never transfer to a replacement publisher.
  TIngress = class(TThread)
  private
    FLock: TCriticalSection;
    FReady: TEvent;
    FReader: TRtmpMediaReader;
    FPublisher: IMediaPublisher;
    FConfig: TRtmpBridgeConfig;
    FQueue: array of TPending;
    FHead, FCount, FBytes: Integer;
    FGap: Boolean;
    FLostHeaders: set of TMediaKind;
    FStats: TRtmpBridgeStats;
    function Pop(out Item: TPending): Boolean;
  protected
    procedure Execute; override;
  public
    SessionID: UInt64;
    Path: string;
    constructor Create(const Publisher: IMediaPublisher; const Config: TRtmpBridgeConfig);
    destructor Destroy; override;
    procedure Enqueue(Packet: TRtmpPacket);
    function Stats: TRtmpBridgeStats;
  end;

  TRtmpRouteAdmission = class(TInterfacedObject, IRtmpPublishAdmission)
  private
    FLock: TCriticalSection;
    FWorkers: TStringList;
    FRouter: TMediaRouter;
    FConfig: TRtmpBridgeConfig;
  public
    constructor Create(Router: TMediaRouter; const Config: TRtmpBridgeConfig);
    destructor Destroy; override;
    function AdmitPublish(ASessionID: UInt64;
      const AContext: TRtmpPublishAuthorizationContext): TRtmpAuthorizationDecision;
    procedure ReleasePublish(ASessionID: UInt64);
    procedure Enqueue(const Path: string; Packet: TRtmpPacket);
    function Stats(const Path: string): TRtmpBridgeStats;
  end;

class function TRtmpBridgeConfig.CreateDefault: TRtmpBridgeConfig;
begin
  Result.AACToOpus:=nil;
  Result.MaxPackets:=256;
  Result.MaxBytes:=8 * 1024 * 1024;
  Result.MaxAgeMS:=1000;
  Result.AudioID:=-1;
  Result.VideoID:=-1;
end;

constructor TIngress.Create(const Publisher: IMediaPublisher; const Config: TRtmpBridgeConfig);
begin
  inherited Create(True);
  FPublisher:=Publisher;
  FConfig:=Config;
  FLock:=TCriticalSection.Create;
  FReady:=TEvent.Create(nil, False, False, '');
  SetLength(FQueue, Config.MaxPackets);
  if Config.AACToOpus <> nil then
    FReader:=TRtmpMediaReader.Create(Publisher, Config.AudioID, Config.VideoID,
      RequireAudioConverter(Config.AACToOpus, mcOpus))
  else
    FReader:=TRtmpMediaReader.Create(Publisher, Config.AudioID, Config.VideoID);
end;

destructor TIngress.Destroy;
var
  I: Integer;
begin
  Terminate;
  if FReady <> nil then
    FReady.SetEvent;
  inherited Destroy;
  for I:=0 to High(FQueue) do
    FQueue[I].Packet.Free;
  FReader.Free;
  FReady.Free;
  FLock.Free;
end;

function TIngress.Stats: TRtmpBridgeStats;
begin
  FLock.Acquire;
  try
    Result:=FStats;
  finally
    FLock.Release;
  end;
end;

procedure TIngress.Enqueue(Packet: TRtmpPacket);
var
  Index: Integer;
begin
  FLock.Acquire;
  try
    if (FCount = Length(FQueue)) OR (Packet.PayloadSize > FConfig.MaxBytes - FBytes) then
    begin
      Inc(FStats.Dropped);
      FGap:=True;
      if Packet.HasFlag(pfIsCodecConfig) then
        if Packet.MessageType = mtVideo then
          Include(FLostHeaders, mkVideo)
        else
          Include(FLostHeaders, mkAudio);
      Exit;
    end;
    Index:=(FHead + FCount) MOD Length(FQueue);
    FQueue[Index].Packet:=Packet.CloneShallow;
    FQueue[Index].EnqueuedMS:=RtmpGetTickCount64;
    FQueue[Index].Gap:=FGap;
    FQueue[Index].LostHeaders:=FLostHeaders;
    FLostHeaders:=[];
    FGap:=False;
    Inc(FCount);
    Inc(FBytes, Packet.PayloadSize);
    Inc(FStats.Enqueued);
  finally
    FLock.Release;
  end;
  FReady.SetEvent;
end;

function TIngress.Pop(out Item: TPending): Boolean;
begin
  FLock.Acquire;
  try
    Result:=FCount > 0;
    if Result then
    begin
      Item:=FQueue[FHead];
      FQueue[FHead].Packet:=nil;
      FHead:=(FHead + 1) MOD Length(FQueue);
      Dec(FCount);
      Dec(FBytes, Item.Packet.PayloadSize);
    end;
  finally
    FLock.Release;
  end;
end;

procedure TIngress.Execute;
var
  Item: TPending;
  Status: TBridgeResult;
  Expired: Boolean;
  Kind: TMediaKind;
begin
  while NOT Terminated do
  begin
    if NOT Pop(Item) then
    begin
      FReady.WaitFor(1000);
      Continue;
    end;
    try
      Expired:=RtmpGetTickCount64 - Item.EnqueuedMS >= FConfig.MaxAgeMS;
      try
        if Item.Gap OR Expired then
          FReader.Discontinuity;
        if Expired AND Item.Packet.HasFlag(pfIsCodecConfig) then
          if Item.Packet.MessageType = mtVideo then
            Include(Item.LostHeaders, mkVideo)
          else
            Include(Item.LostHeaders, mkAudio);
        for Kind:=Low(TMediaKind) to High(TMediaKind) do
          if Kind IN Item.LostHeaders then
            FReader.InvalidateConfig(Kind);
        if Expired then
          Status:=brRejected
        else
          Status:=FReader.Consume(Item.Packet);
      except
        Status:=brMalformed;
        FReader.Discontinuity;
      end;
      FLock.Acquire;
      try
        FStats.LastResult:=Status;
        if Expired then
          Inc(FStats.Dropped)
        else if Status IN [brRejected, brMalformed, brUnsupported, brNeedConfig, brMissingTrack] then
          Inc(FStats.Errors);
      finally
        FLock.Release;
      end;
    finally
      Item.Packet.Free;
    end;
  end;
end;

constructor TRtmpRouteAdmission.Create(Router: TMediaRouter; const Config: TRtmpBridgeConfig);
begin
  inherited Create;
  if (Router = nil) OR (Config.MaxPackets < 1) OR (Config.MaxBytes < 1) OR
    (Config.MaxAgeMS = 0) OR (Config.AudioID < -1) OR (Config.AudioID > 255) OR
    (Config.VideoID < -1) OR (Config.VideoID > 255) then
    raise EArgumentException.Create('Invalid RTMP bridge settings');
  FRouter:=Router;
  FConfig:=Config;
  FLock:=TCriticalSection.Create;
  FWorkers:=TStringList.Create;
  FWorkers.CaseSensitive:=True;
  FWorkers.Sorted:=True;
end;

destructor TRtmpRouteAdmission.Destroy;
begin
  if FWorkers <> nil then
    while FWorkers.Count > 0 do
      ReleasePublish(TIngress(FWorkers.Objects[0]).SessionID);
  FWorkers.Free;
  FLock.Free;
  inherited Destroy;
end;

function TRtmpRouteAdmission.AdmitPublish(ASessionID: UInt64;
  const AContext: TRtmpPublishAuthorizationContext): TRtmpAuthorizationDecision;
var
  Key: string;
  Worker: TIngress;
  Publisher: IMediaPublisher;
  I: Integer;
begin
  Result:=TRtmpAuthorizationDecision.Deny('NetStream.Publish.BadName', 'Route unavailable');
  Key:=MediaRoutePath(AContext.App + '/' + AContext.StreamName);
  Publisher:=FRouter.Reserve(Key, AContext.StreamName);
  if Publisher = nil then
    Exit;
  Worker:=nil;
  try
    Worker:=TIngress.Create(Publisher, FConfig);
    Worker.SessionID:=ASessionID;
    Worker.Path:=Key;
    Worker.Start;
    FLock.Acquire;
    try
      for I:=0 to FWorkers.Count - 1 do
        if TIngress(FWorkers.Objects[I]).SessionID = ASessionID then
          Exit;
      FWorkers.AddObject(Key, Worker);
      Result:=TRtmpAuthorizationDecision.Allow;
    finally
      FLock.Release;
    end;
  finally
    if NOT Result.Allowed then
    begin
      Worker.Free;
      FRouter.Release(Key, Publisher.Generation);
    end;
  end;
end;

procedure TRtmpRouteAdmission.ReleasePublish(ASessionID: UInt64);
var
  I: Integer;
  Worker: TIngress;
begin
  Worker:=nil;
  FLock.Acquire;
  try
    for I:=0 to FWorkers.Count - 1 do
      if TIngress(FWorkers.Objects[I]).SessionID = ASessionID then
      begin
        Worker:=TIngress(FWorkers.Objects[I]);
        FWorkers.Delete(I);
        Break;
      end;
  finally
    FLock.Release;
  end;
  if Worker <> nil then
  begin
    FRouter.Release(Worker.Path, Worker.FPublisher.Generation);
    Worker.Free;
  end;
end;

procedure TRtmpRouteAdmission.Enqueue(const Path: string; Packet: TRtmpPacket);
var
  I: Integer;
begin
  FLock.Acquire;
  try
    I:=FWorkers.IndexOf(MediaRoutePath(Path));
    if I >= 0 then
      TIngress(FWorkers.Objects[I]).Enqueue(Packet);
  finally
    FLock.Release;
  end;
end;

function TRtmpRouteAdmission.Stats(const Path: string): TRtmpBridgeStats;
var
  I: Integer;
begin
  Result:=Default(TRtmpBridgeStats);
  FLock.Acquire;
  try
    I:=FWorkers.IndexOf(MediaRoutePath(Path));
    if I >= 0 then
      Result:=TIngress(FWorkers.Objects[I]).Stats;
  finally
    FLock.Release;
  end;
end;

constructor TRtmpToMediaSink.Create(Router: TMediaRouter; const Config: TRtmpBridgeConfig);
begin
  inherited Create;
  FRegistry:=TRtmpRouteAdmission.Create(Router, Config);
  FAdmission:=TRtmpRouteAdmission(FRegistry);
end;

procedure TRtmpToMediaSink.HandlePacket(const ASourceID: string; APacket: TRtmpPacket);
begin
  if (APacket <> nil) AND (APacket.MessageType IN [mtAudio, mtVideo]) then
    TRtmpRouteAdmission(FRegistry).Enqueue(ASourceID, APacket);
end;

function TRtmpToMediaSink.GetStats(const Path: string): TRtmpBridgeStats;
begin
  Result:=TRtmpRouteAdmission(FRegistry).Stats(Path);
end;

end.
