unit TRTMP.WebRTC.Endpoints;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, Classes, TRTMP.Core.Routing, TRTMP.WebRTC.Provider, TRTMP.WebRTC.PeerConnection;

type
  TWebRtcHttpRequest = record
    Method, Path, Bearer, ContentType, Body, IfMatch: string;
  end;

  TWebRtcHttpResponse = record
    Status: Integer;
    Location, Body, ETag: string;
  end;

  TWebRtcEndpointConfig = record
    GatherMS, FirstMediaMS, IdleMS: Cardinal;
    MaxPeers: Integer;
    Servers: TWebRtcIceServers;
    RelayOnly, WhepCounterOffer: Boolean;
    class function CreateDefault: TWebRtcEndpointConfig; static;
  end;

  TWebRtcSessionSnapshot = record
    Path: string;
    Publishing, AwaitingAnswer: Boolean;
    CreatedMS: UInt64;
    Peer: TWebRtcPeerStats;
    Route: TMediaRouteStats;
  end;

  TWebRtcCloseReason = (wcDeleted, wcUnanswered, wcNegotiationFailed, wcFirstMediaTimeout,
    wcIdleTimeout, wcPeerEnded, wcPumpFailed);

  TWebRtcEndpointStats = record
    PublishersAccepted, PublishersRejected, ViewersAccepted, ViewersRejected: UInt64;
    Closed: array[TWebRtcCloseReason] of UInt64;
    LastReason: TWebRtcCloseReason;
    LastPeer: TWebRtcPeerStats;
  end;

  // Serialize Handle and Pump on the gateway owner thread.
  TWebRtcEndpoints = class
  private
    FRouter: TMediaRouter;
    FProvider: IWebRtcProvider;
    FConfig: TWebRtcEndpointConfig;
    FSessions: TList;
    FFailures: UInt64;
    FStats: TWebRtcEndpointStats;
    procedure Remove(Index: Integer; Reason: TWebRtcCloseReason);
    function CreateSession(const Request: TWebRtcHttpRequest; var Response: TWebRtcHttpResponse): Integer;
    function GetCount: Integer;
  public
    constructor Create(Router: TMediaRouter; const Provider: IWebRtcProvider;
      const Config: TWebRtcEndpointConfig);
    destructor Destroy; override;
    function Handle(const Request: TWebRtcHttpRequest): TWebRtcHttpResponse;
    procedure Pump(NowMS, NTP: UInt64);
    function Snapshot(Index: Integer): TWebRtcSessionSnapshot;
    property Count: Integer read GetCount;
    property Stats: TWebRtcEndpointStats read FStats;
    property Failures: UInt64 read FFailures;
  end;

implementation

uses
  TRTMP.WebRTC.Signaling, TRTMP.WebRTC.Ice, TRTMP.Core.Compat;

type
  TSession = class
    Router: TMediaRouter;
    Location, Bearer, Path, ETag: string;
    Source: IMediaPublisher;
    Peer: TWebRtcPeerConnection;
    CreatedMS: UInt64;
    AwaitingAnswer: Boolean;
    destructor Destroy; override;
  end;

destructor TSession.Destroy;
begin
  Peer.Free;
  if Source <> nil then
    Router.Release(Path, Source.Generation);
  inherited Destroy;
end;

class function TWebRtcEndpointConfig.CreateDefault: TWebRtcEndpointConfig;
begin
  Result:=Default(TWebRtcEndpointConfig);
  Result.GatherMS:=3000;
  Result.FirstMediaMS:=15000;
  Result.IdleMS:=30000;
  Result.MaxPeers:=32;
end;

constructor TWebRtcEndpoints.Create(Router: TMediaRouter; const Provider: IWebRtcProvider;
  const Config: TWebRtcEndpointConfig);
begin
  inherited Create;
  if (Router = nil) OR (Provider = nil) OR (Config.MaxPeers < 1) OR
    (Config.GatherMS = 0) OR (Config.FirstMediaMS = 0) OR (Config.IdleMS = 0) then
    raise EWebRtc.Create('Invalid endpoint configuration');
  FRouter:=Router;
  FProvider:=Provider;
  FConfig:=Config;
  FSessions:=TList.Create;
end;

destructor TWebRtcEndpoints.Destroy;
var
  I: Integer;
begin
  if FSessions <> nil then
    for I:=0 to FSessions.Count - 1 do
      TSession(FSessions[I]).Free;
  FSessions.Free;
  inherited Destroy;
end;

procedure TWebRtcEndpoints.Remove(Index: Integer; Reason: TWebRtcCloseReason);
var
  S: TSession;
begin
  S:=TSession(FSessions[Index]);
  FSessions.Delete(Index);
  Inc(FStats.Closed[Reason]);
  FStats.LastReason:=Reason;
  FStats.LastPeer:=S.Peer.Stats;
  S.Free;
end;

function TWebRtcEndpoints.GetCount: Integer;
begin
  Result:=FSessions.Count;
end;

function TWebRtcEndpoints.Snapshot(Index: Integer): TWebRtcSessionSnapshot;
var
  S: TSession;
begin
  Result:=Default(TWebRtcSessionSnapshot);
  S:=TSession(FSessions[Index]);
  Result.Path:=S.Path;
  Result.Publishing:=S.Source <> nil;
  Result.AwaitingAnswer:=S.AwaitingAnswer;
  Result.CreatedMS:=S.CreatedMS;
  Result.Peer:=S.Peer.Snapshot;
  if S.Source <> nil then
    Result.Route:=S.Source.Stats;
end;

function TWebRtcEndpoints.CreateSession(const Request: TWebRtcHttpRequest;
  var Response: TWebRtcHttpResponse): Integer;
var
  Publish: Boolean;
  S: TSession;
  Viewer: IMediaSubscription;
  Tracks: TWebRtcBindings;
  Answer: string;
begin
  Publish:=Copy(Request.Path, 1, 6) = '/whip/';
  if NOT Publish AND (Copy(Request.Path, 1, 6) <> '/whep/') then
    Exit(404);
  if NOT SameText(Request.ContentType, 'application/sdp') then
    Exit(415);
  if Length(Request.Body) > 65535 then
    Exit(413);
  if Count >= FConfig.MaxPeers then
    Exit(503);
  if NOT ParseWebRtcOffer(Request.Body, Publish, Tracks) then
    Exit(422);
  S:=TSession.Create;
  try
    S.Router:=FRouter;
    S.Path:=MediaRoutePath(Copy(Request.Path, 7, MaxInt));
    if S.Path = '' then
      Exit(400);
    S.Bearer:=Request.Bearer;
    if Publish then
    begin
      S.Source:=FRouter.Reserve(S.Path, S.Bearer);
      if S.Source = nil then
        Exit(403);
    end else
    begin
      Viewer:=FRouter.Subscribe(S.Path, S.Bearer);
      if Viewer = nil then
        Exit(404);
    end;
    S.Location:='/session/' + WebRtcToken;
    S.ETag:='"' + WebRtcToken + '"';
    S.Peer:=TWebRtcPeerConnection.Create(FProvider.CreatePeer(FConfig.Servers, FConfig.RelayOnly),
      Tracks, S.Source, Viewer);
    S.AwaitingAnswer:=FConfig.WhepCounterOffer AND NOT Publish;
    if S.AwaitingAnswer then
      Answer:=S.Peer.LocalOffer(FConfig.GatherMS)
    else
      Answer:=S.Peer.Answer(Request.Body, FConfig.GatherMS);
    S.CreatedMS:=RtmpGetTickCount64;
    Response.Location:=S.Location;
    Response.ETag:=S.ETag;
    Response.Body:=Answer;
    FSessions.Add(S);
    if S.AwaitingAnswer then
      Result:=406
    else
      Result:=201;
    S:=nil;
  finally
    S.Free;
  end;
end;

function TWebRtcEndpoints.Handle(const Request: TWebRtcHttpRequest): TWebRtcHttpResponse;
var
  I: Integer;
  S: TSession;
begin
  Result:=Default(TWebRtcHttpResponse);
  if Request.Method = 'OPTIONS' then
    Result.Status:=200
  else if (Request.Bearer = '') OR (Length(Request.Bearer) > 4096) then
    Result.Status:=401
  else if Request.Method = 'POST' then
  begin
    try
      Result.Status:=CreateSession(Request, Result);
    except
      on E: EWebRtc do
        Result.Status:=422;
      on E: Exception do
        Result.Status:=500;
    end;
  end else
  begin
    Result.Status:=404;
    for I:=0 to FSessions.Count - 1 do
    begin
      S:=TSession(FSessions[I]);
      if S.Location <> Request.Path then
        Continue;
      if S.Bearer <> Request.Bearer then
        Result.Status:=403
      else if S.AwaitingAnswer AND (RtmpGetTickCount64 - S.CreatedMS >= 30000) then
      begin
        Remove(I, wcUnanswered);
        Result.Status:=404;
      end
      else if Request.Method = 'PATCH' then
      begin
        if SameText(Request.ContentType, IceFragmentType) then
        begin
          if S.AwaitingAnswer OR ((Request.IfMatch = '*') AND FConfig.WhepCounterOffer AND (S.Source = nil)) then
            Result.Status:=422
          else if Request.IfMatch = '*' then
          begin
            try
              Result.Status:=S.Peer.AnswerRestart(Request.Body, FConfig.GatherMS, Result.Body);
              if Result.Status = 200 then
              begin
                S.ETag:='"' + WebRtcToken + '"';
                Result.ETag:=S.ETag;
              end;
            except
              // A native negotiation failure may leave a pending offer.
              Remove(I, wcNegotiationFailed);
              Result.Body:='';
              Result.Status:=500;
            end;
          end
          else if Request.IfMatch = '' then
            Result.Status:=428
          else if Request.IfMatch <> S.ETag then
            Result.Status:=412
          else
            Result.Status:=S.Peer.AddCandidates(Request.Body);
        end else if NOT SameText(Request.ContentType, 'application/sdp') then
          Result.Status:=415
        else if NOT S.AwaitingAnswer then
          Result.Status:=422
        else if Length(Request.Body) > 65535 then
          Result.Status:=413
        else
        try
          S.Peer.AcceptAnswer(Request.Body);
          S.AwaitingAnswer:=False;
          S.CreatedMS:=RtmpGetTickCount64;
          Result.Status:=204;
        except
          Remove(I, wcNegotiationFailed);
          Result.Status:=422;
        end;
      end
      else if Request.Method = 'DELETE' then
      begin
        Remove(I, wcDeleted);
        Result.Status:=200;
      end else
        Result.Status:=405;
      Break;
    end;
  end;
  if Request.Method = 'POST' then
    if Copy(Request.Path, 1, 6) = '/whip/' then
    begin
      if Result.Status = 201 then
        Inc(FStats.PublishersAccepted)
      else
        Inc(FStats.PublishersRejected);
    end else if Copy(Request.Path, 1, 6) = '/whep/' then
    begin
      if (Result.Status = 201) OR ((Result.Status = 406) AND (Result.Location <> '')) then
        Inc(FStats.ViewersAccepted)
      else
        Inc(FStats.ViewersRejected);
    end;
end;

procedure TWebRtcEndpoints.Pump(NowMS, NTP: UInt64);
var
  I: Integer;
  S: TSession;
  Last: UInt64;
  Keep: Boolean;
  Reason: TWebRtcCloseReason;
begin
  for I:=FSessions.Count - 1 downto 0 do
  begin
    S:=TSession(FSessions[I]);
    Reason:=wcUnanswered;
    try
      if S.AwaitingAnswer then
        Keep:=NowMS - S.CreatedMS < 30000
      else
      begin
        Keep:=S.Peer.Pump(NowMS, NTP);
        Reason:=wcPeerEnded;
        if Keep then
        begin
          Last:=S.Peer.Stats.LastMediaMS;
          if Last = 0 then
          begin
            Reason:=wcFirstMediaTimeout;
            Keep:=NowMS - S.CreatedMS < FConfig.FirstMediaMS;
          end else
          begin
            Reason:=wcIdleTimeout;
            Keep:=NowMS - Last < FConfig.IdleMS;
          end;
        end;
      end;
    except
      Inc(FFailures);
      Reason:=wcPumpFailed;
      Keep:=False;
    end;
    if NOT Keep then
      Remove(I, Reason);
  end;
end;

end.
