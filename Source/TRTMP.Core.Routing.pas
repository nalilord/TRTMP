unit TRTMP.Core.Routing;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  Classes, SysUtils, SyncObjs, TRTMP.Core.Media;

type
  TMediaRouteConfig = record
    MaxRoutes, MaxUnits, MaxBytes: Integer;
    MaxAgeMS, MaxStartupMS, KeyframeWaitMS, RequestIntervalMS: Cardinal;
    class function CreateDefault: TMediaRouteConfig; static;
  end;

  TMediaAction = (maPublish, maRead);
  IMediaAuthorizer = interface
    ['{856BDE00-315F-4F86-956F-0EBCE8C678B6}']
    function Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
  end;

  TMediaEventKind = (meStart, meConfig, meUnit, meGap, meEnd, meTimeout);
  TMediaEvent = record
    Kind: TMediaEventKind;
    Generation: UInt64;
    Data: TMediaAccessUnit;
  end;

  TMediaRouteStats = record
    Units, Bytes, PeakUnits, PeakBytes: Integer;
    AgeMS, LongestKeyframeWaitMS: UInt64;
    PublishedUnits, Evicted, Rejected, Gaps, KeyframeRequests: UInt64;
  end;

  IMediaPublisher = interface
    ['{26294557-E445-406C-81D7-206620E21A60}']
    function Generation: UInt64;
    function Configure(const Track: TMediaTrack): Boolean;
    function Publish(const Data: TMediaAccessUnit): Boolean;
    procedure Discontinuity;
    function TakeKeyframeRequest: Boolean;
    function Stats: TMediaRouteStats;
  end;

  // Single consumer per cursor. Read never waits for the next event.
  IMediaSubscription = interface
    ['{FD451FAE-105C-4704-B3A4-78549C074224}']
    function Read(out Event: TMediaEvent): Boolean;
    procedure RequestKeyframe;
  end;

  TMediaRouter = class
  private
    FLock: TCriticalSection;
    FRoutes: TStringList;
    FConfig: TMediaRouteConfig;
    FNextGeneration: UInt64;
    FAuth: IMediaAuthorizer;
    function Allowed(Action: TMediaAction; const Path, Credential: string): Boolean;
  public
    constructor Create(const Config: TMediaRouteConfig; const Auth: IMediaAuthorizer);
    destructor Destroy; override;
    function Reserve(const Path, Credential: string): IMediaPublisher;
    function Subscribe(const Path, Credential: string): IMediaSubscription;
    procedure Release(const Path: string; Generation: UInt64);
  end;

function MediaRoutePath(const Source: string): string;

implementation

uses
  TRTMP.Core.Compat;

type
  TRoute = class(TInterfacedObject, IMediaPublisher)
  private
    FLock: TCriticalSection;
    FLimits: TMediaRouteConfig;
    FTracks: array[TMediaKind] of TMediaTrack;
    FRing: array of TMediaAccessUnit;
    FInserted: array of UInt64;
    FStats: TMediaRouteStats;
    FGeneration, FNext, FKey, FEpoch, FLastRequest: UInt64;
    FClosed, FRequest: Boolean;
    function Slot(Number: UInt64): Integer;
    procedure Drop;
    procedure Reset;
    procedure Expire(NowMS: UInt64);
    procedure RequestLocked(NowMS: UInt64);
    procedure Close;
  public
    constructor Create(const Limits: TMediaRouteConfig; ID: UInt64);
    destructor Destroy; override;
    function Generation: UInt64;
    function Configure(const Track: TMediaTrack): Boolean;
    function Publish(const Data: TMediaAccessUnit): Boolean;
    procedure Discontinuity;
    function TakeKeyframeRequest: Boolean;
    function Stats: TMediaRouteStats;
  end;

  TSubscription = class(TInterfacedObject, IMediaSubscription)
  private
    FRoute: TRoute;
    FOwner: IMediaPublisher;
    FNext, FEpoch, FWaitStart: UInt64;
    FStarted, FEnded, FWaiting: Boolean;
    FSent: set of TMediaKind;
  public
    constructor Create(Route: TRoute);
    function Read(out Event: TMediaEvent): Boolean;
    procedure RequestKeyframe;
  end;

class function TMediaRouteConfig.CreateDefault: TMediaRouteConfig;
begin
  Result.MaxRoutes:=32;
  Result.MaxUnits:=512;
  Result.MaxBytes:=8 * 1024 * 1024;
  Result.MaxAgeMS:=2000;
  Result.MaxStartupMS:=0;
  Result.KeyframeWaitMS:=5000;
  Result.RequestIntervalMS:=500;
end;

function MediaRoutePath(const Source: string): string;
var
  I: Integer;
begin
  Result:=Trim(Source);
  I:=Pos('?', Result);
  if I > 0 then
    SetLength(Result, I - 1);
  if Copy(Result, 1, 1) = '/' then
    Delete(Result, 1, 1);
  if (Length(Result) > 512) OR (Pos('/', Result) < 2) OR
    (Pos('//', Result + '/') > 0) OR (Pos('/../', '/' + Result + '/') > 0) OR
    (Pos('/./', '/' + Result + '/') > 0) then
    Exit('');
  for I:=1 to Length(Result) do
    if NOT CharInSet(Result[I], ['A'..'Z', 'a'..'z', '0'..'9', '/', '.', '-', '_', '~']) then
      Exit('');
end;

constructor TMediaRouter.Create(const Config: TMediaRouteConfig; const Auth: IMediaAuthorizer);
begin
  inherited Create;
  if (Config.MaxRoutes < 1) OR (Config.MaxUnits < 1) OR (Config.MaxBytes < 1) OR
    (Config.MaxAgeMS = 0) OR (Config.KeyframeWaitMS = 0) OR (Config.RequestIntervalMS = 0) then
    raise ERangeError.Create('Media route limits must be positive');
  FConfig:=Config;
  FAuth:=Auth;
  FLock:=TCriticalSection.Create;
  FRoutes:=TStringList.Create;
  FRoutes.CaseSensitive:=True;
  FRoutes.Sorted:=True;
end;

destructor TMediaRouter.Destroy;
begin
  if FRoutes <> nil then
    while FRoutes.Count > 0 do
      Release(FRoutes[0], TRoute(FRoutes.Objects[0]).Generation);
  FRoutes.Free;
  FLock.Free;
  inherited Destroy;
end;

function TMediaRouter.Allowed(Action: TMediaAction; const Path, Credential: string): Boolean;
begin
  try
    Result:=(Path <> '') AND (FAuth <> nil) AND FAuth.Allow(Action, Path, Credential);
  except
    Result:=False;
  end;
end;

function TMediaRouter.Reserve(const Path, Credential: string): IMediaPublisher;
var
  Key: string;
  Route: TRoute;
begin
  Result:=nil;
  Key:=MediaRoutePath(Path);
  if NOT Allowed(maPublish, Key, Credential) then
    Exit;
  FLock.Acquire;
  try
    if (FRoutes.Count >= FConfig.MaxRoutes) OR (FRoutes.IndexOf(Key) >= 0) then
      Exit;
    Inc(FNextGeneration);
    Route:=TRoute.Create(FConfig, FNextGeneration);
    Result:=Route;
    FRoutes.AddObject(Key, Route);
    Route._AddRef; // registry reference released by Release
  finally
    FLock.Release;
  end;
end;

function TMediaRouter.Subscribe(const Path, Credential: string): IMediaSubscription;
var
  Key: string;
  I: Integer;
begin
  Result:=nil;
  Key:=MediaRoutePath(Path);
  if NOT Allowed(maRead, Key, Credential) then
    Exit;
  FLock.Acquire;
  try
    I:=FRoutes.IndexOf(Key);
    if I >= 0 then
      Result:=TSubscription.Create(TRoute(FRoutes.Objects[I]));
  finally
    FLock.Release;
  end;
end;

procedure TMediaRouter.Release(const Path: string; Generation: UInt64);
var
  I: Integer;
  Route: TRoute;
begin
  FLock.Acquire;
  try
    I:=FRoutes.IndexOf(MediaRoutePath(Path));
    if I < 0 then
      Exit;
    Route:=TRoute(FRoutes.Objects[I]);
    if Route.Generation <> Generation then
      Exit;
    FRoutes.Delete(I);
    Route.Close;
    Route._Release;
  finally
    FLock.Release;
  end;
end;

constructor TRoute.Create(const Limits: TMediaRouteConfig; ID: UInt64);
begin
  inherited Create;
  FGeneration:=ID;
  FLimits:=Limits;
  FLock:=TCriticalSection.Create;
  FNext:=1;
  SetLength(FRing, Limits.MaxUnits);
  SetLength(FInserted, Limits.MaxUnits);
end;

destructor TRoute.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

function TRoute.Generation: UInt64;
begin
  Result:=FGeneration;
end;

function TRoute.Slot(Number: UInt64): Integer;
begin
  Result:=Number MOD UInt64(Length(FRing));
end;

procedure TRoute.Drop;
var
  I: Integer;
begin
  if FKey = FNext - UInt64(FStats.Units) then
    FKey:=0;
  I:=Slot(FNext - UInt64(FStats.Units));
  Dec(FStats.Bytes, FRing[I].Payload.Size);
  FRing[I]:=Default(TMediaAccessUnit);
  Dec(FStats.Units);
  Inc(FStats.Evicted);
end;

procedure TRoute.Reset;
begin
  while FStats.Units > 0 do
    Drop;
  Inc(FEpoch);
end;

procedure TRoute.Expire(NowMS: UInt64);
begin
  while (FStats.Units > 0) AND
    (NowMS - FInserted[Slot(FNext - UInt64(FStats.Units))] >= FLimits.MaxAgeMS) do
    Drop;
end;

procedure TRoute.Close;
var
  Kind: TMediaKind;
begin
  FLock.Acquire;
  try
    FClosed:=True;
    Reset;
    for Kind:=Low(TMediaKind) to High(TMediaKind) do
      FTracks[Kind]:=Default(TMediaTrack);
    FStats.Bytes:=0;
    SetLength(FRing, 0);
    SetLength(FInserted, 0);
  finally
    FLock.Release;
  end;
end;

procedure TRoute.Discontinuity;
begin
  FLock.Acquire;
  try
    if NOT FClosed then
      Reset;
  finally
    FLock.Release;
  end;
end;

function TRoute.Configure(const Track: TMediaTrack): Boolean;
var
  Budget: Integer;
  Other: TMediaKind;
begin
  Result:=False;
  if NOT Track.Valid then
    Exit;
  FLock.Acquire;
  try
    if FClosed OR (Track.Revision <= FTracks[Track.Kind].Revision) then
      Exit;
    Other:=mkAudio;
    if Track.Kind = mkAudio then
      Other:=mkVideo;
    Budget:=FLimits.MaxBytes;
    if FTracks[Other].Config <> nil then
      Dec(Budget, FTracks[Other].Config.Size);
    if Track.Config.Size >= Budget then
      Exit;
    Reset;
    FTracks[Track.Kind]:=Track;
    FStats.Bytes:=FLimits.MaxBytes - Budget + Track.Config.Size;
    Result:=True;
  finally
    FLock.Release;
  end;
end;

function TRoute.Publish(const Data: TMediaAccessUnit): Boolean;
var
  I, Size: Integer;
  NowMS: UInt64;
  Track: TMediaTrack;
begin
  Result:=False;
  FLock.Acquire;
  try
    Track:=FTracks[Data.Track.Kind];
    if FClosed OR (Track.Config = nil) OR (Track.Revision <> Data.Track.Revision) OR
      (Track.ID <> Data.Track.ID) OR (Track.Codec <> Data.Track.Codec) OR (Data.Payload = nil) then
    begin
      Inc(FStats.Rejected);
      Exit;
    end;
    NowMS:=RtmpGetTickCount64;
    if Data.Discontinuity then
      Reset;
    Expire(NowMS);
    Size:=Data.Payload.Size;
    while (FStats.Units > 0) AND ((FStats.Units = FLimits.MaxUnits) OR
      (Size > FLimits.MaxBytes - FStats.Bytes)) do
      Drop;
    if Size > FLimits.MaxBytes - FStats.Bytes then
    begin
      Inc(FStats.Rejected);
      Reset;
      Exit;
    end;
    I:=Slot(FNext);
    FRing[I]:=Data;
    FRing[I].Track:=Track;
    FInserted[I]:=NowMS;
    if FRing[I].ArrivalMS = 0 then
      FRing[I].ArrivalMS:=NowMS;
    if (Track.Kind = mkVideo) AND Data.Keyframe then
    begin
      FKey:=FNext;
      FRequest:=False;
    end;
    Inc(FNext);
    Inc(FStats.Units);
    Inc(FStats.Bytes, Size);
    if FStats.Units > FStats.PeakUnits then
      FStats.PeakUnits:=FStats.Units;
    if FStats.Bytes > FStats.PeakBytes then
      FStats.PeakBytes:=FStats.Bytes;
    Inc(FStats.PublishedUnits);
    Result:=True;
  finally
    FLock.Release;
  end;
end;

procedure TRoute.RequestLocked(NowMS: UInt64);
begin
  if NOT FClosed AND NOT FRequest AND ((FStats.KeyframeRequests = 0) OR
    (NowMS - FLastRequest >= FLimits.RequestIntervalMS)) then
  begin
    FRequest:=True;
    FLastRequest:=NowMS;
    Inc(FStats.KeyframeRequests);
  end;
end;

procedure TSubscription.RequestKeyframe;
begin
  FRoute.FLock.Acquire;
  try
    FRoute.RequestLocked(RtmpGetTickCount64);
  finally
    FRoute.FLock.Release;
  end;
end;

function TRoute.TakeKeyframeRequest: Boolean;
begin
  FLock.Acquire;
  try
    Result:=FRequest AND NOT FClosed;
    FRequest:=False;
  finally
    FLock.Release;
  end;
end;

function TRoute.Stats: TMediaRouteStats;
var
  Tick: UInt64;
begin
  FLock.Acquire;
  try
    Tick:=RtmpGetTickCount64;
    Expire(Tick);
    Result:=FStats;
    if Result.Units > 0 then
      Result.AgeMS:=Tick - FInserted[Slot(FNext - UInt64(Result.Units))];
  finally
    FLock.Release;
  end;
end;

constructor TSubscription.Create(Route: TRoute);
begin
  inherited Create;
  FOwner:=Route;
  FRoute:=Route;
end;

function TSubscription.Read(out Event: TMediaEvent): Boolean;
var
  NowMS, First: UInt64;
  Kind: TMediaKind;
begin
  Event:=Default(TMediaEvent);
  if FEnded then
    Exit(False);
  FRoute.FLock.Acquire;
  try
    Result:=True;
    Event.Generation:=FRoute.FGeneration;
    if NOT FStarted then
    begin
      FStarted:=True;
      FEpoch:=FRoute.FEpoch;
      Event.Kind:=meStart;
      Exit;
    end;
    if FRoute.FClosed then
    begin
      Event.Kind:=meEnd;
      FEnded:=True;
      Exit;
    end;
    NowMS:=RtmpGetTickCount64;
    FRoute.Expire(NowMS);
    First:=FRoute.FNext - UInt64(FRoute.FStats.Units);
    if (FEpoch <> FRoute.FEpoch) OR ((FNext > 0) AND (FNext < First)) then
    begin
      FEpoch:=FRoute.FEpoch;
      FNext:=0;
      FSent:=[];
      Inc(FRoute.FStats.Gaps);
      Event.Kind:=meGap;
      Exit;
    end;
    for Kind:=Low(TMediaKind) to High(TMediaKind) do
      if (FRoute.FTracks[Kind].Config <> nil) AND NOT (Kind IN FSent) then
      begin
        Include(FSent, Kind);
        Event.Kind:=meConfig;
        Event.Data.Track:=FRoute.FTracks[Kind];
        Exit;
      end;
    if FWaiting AND (NowMS - FWaitStart > FRoute.FStats.LongestKeyframeWaitMS) then
      FRoute.FStats.LongestKeyframeWaitMS:=NowMS - FWaitStart;
    if FNext = 0 then
    begin
      if FRoute.FTracks[mkVideo].Config = nil then
        FNext:=First
      else
        FNext:=FRoute.FKey;
      if (FNext <> 0) AND (FRoute.FTracks[mkVideo].Config <> nil) AND
        (FRoute.FLimits.MaxStartupMS > 0) AND
        (NowMS - FRoute.FInserted[FRoute.Slot(FNext)] > FRoute.FLimits.MaxStartupMS) then
        FNext:=0;
      if FNext = 0 then
      begin
        if NOT FWaiting then
        begin
          FWaiting:=True;
          FWaitStart:=NowMS;
        end;
        if NowMS - FWaitStart >= FRoute.FLimits.KeyframeWaitMS then
        begin
          Event.Kind:=meTimeout;
          FEnded:=True;
          Exit;
        end;
        FRoute.RequestLocked(NowMS);
        Exit(False);
      end;
      FWaiting:=False;
    end;
    if FNext = FRoute.FNext then
      Exit(False);
    Event.Kind:=meUnit;
    Event.Data:=FRoute.FRing[FRoute.Slot(FNext)];
    Inc(FNext);
  finally
    FRoute.FLock.Release;
  end;
end;

end.
