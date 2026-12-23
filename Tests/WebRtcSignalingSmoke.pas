program WebRtcSignalingSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  SysUtils, TRTMP.Core.Compat, TRTMP.Core.Media, TRTMP.Core.Routing,
  TRTMP.WebRTC.Provider, TRTMP.WebRTC.Ice, TRTMP.WebRTC.Signaling, TRTMP.WebRTC.Endpoints, TRTMP.WebRTC.Clients;

type
  TPolicy = class(TInterfacedObject, IMediaAuthorizer)
    function Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
  end;

  TFakePeer = class(TInterfacedObject, IWebRtcPeer)
    Closed: Boolean;
    procedure AddTrack(Kind: TMediaKind; const MediaSDP: string);
    procedure SetRemote(const SDP: string; Offer: Boolean);
    procedure AddCandidate(const Mid, Candidate: string);
    function LocalDescription(Offer: Boolean; TimeoutMS: Cardinal): string;
    function State: TWebRtcState;
    function Receive(Kind: TMediaKind; out Wire: TBytes): Boolean;
    function Send(Kind: TMediaKind; const Wire: TBytes): Boolean;
    procedure Close;
  end;

  TFakeProvider = class(TInterfacedObject, IWebRtcProvider)
    function CreatePeer(const Servers: TWebRtcIceServers; RelayOnly: Boolean): IWebRtcPeer;
  end;

  THttp = class(TInterfacedObject, IWebRtcHttpClient)
    Redirect: string;
    Posts, Patches, Deletes, Status: Integer;
    Publish, RejectPatch: Boolean;
    function Exchange(const Method, URL, Bearer, ContentType, Body, IfMatch: string;
      TimeoutMS: Cardinal): TWebRtcReply;
  end;

const
  OfferSDP = 'v=0'#13#10'a=group:BUNDLE v'#13#10'a=ice-ufrag:test'#13#10 +
    'a=ice-pwd:1234567890123456789012'#13#10'a=fingerprint:sha-256 fixture'#13#10 +
    'm=video 9 UDP/TLS/RTP/SAVPF 102 108'#13#10'a=mid:v'#13#10'a=rtcp-mux'#13#10 +
    'a=rtcp-mux-only'#13#10'a=sendonly'#13#10'a=rtpmap:102 VP8/90000'#13#10 +
    'a=rtpmap:108 H264/90000'#13#10'a=fmtp:108 packetization-mode=1;profile-level-id=42e01f'#13#10;

var
  Active, Applied: Integer;

procedure Check(OK: Boolean; const Msg: string);
begin
  if NOT OK then
    raise Exception.Create(Msg);
end;

function TPolicy.Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
begin
  Result:=(Path = 'live/test') AND (Credential = 'valid');
end;

function THttp.Exchange(const Method, URL, Bearer, ContentType, Body, IfMatch: string;
  TimeoutMS: Cardinal): TWebRtcReply;
begin
  Result:=Default(TWebRtcReply);
  Check(Bearer = 'secret', 'Client bearer');
  if Method = 'POST' then
  begin
    Check((Body = OfferSDP) AND (ContentType = 'application/sdp'), 'Client POST');
    Inc(Posts);
    if URL = 'https://example.test/a/start' then
    begin
      Result.Status:=307;
      Result.Location:=Redirect;
      Exit;
    end;
    Check(URL = 'https://example.test/stream/live?x=1', 'Redirect destination');
    Result.Status:=Status;
    Result.Location:='sessions/1?y=2';
    Result.ContentType:='application/sdp';
    Result.Body:=StringReplace(OfferSDP, 'mid:v', 'mid:0', []);
    Result.Body:=StringReplace(Result.Body, 'BUNDLE v', 'BUNDLE 0', []);
    if Publish then
      Result.Body:=StringReplace(Result.Body, 'sendonly', 'recvonly', []);
  end else
  begin
    Check(URL = 'https://example.test/stream/sessions/1?y=2', 'Session destination');
    if Method = 'PATCH' then
    begin
      Check((Body = 'answer') AND (ContentType = 'application/sdp'), 'Client answer');
      Inc(Patches);
      Result.Status:=204;
      if RejectPatch then
        Result.Status:=422;
    end else
    begin
      Check((Method = 'DELETE') AND (TimeoutMS = 1000) AND (Body = ''), 'Client DELETE');
      Inc(Deletes);
      Result.Status:=200;
    end;
  end;
end;

procedure Clients(Router: TMediaRouter; const Source: IMediaPublisher; const Viewer: IMediaSubscription);
var
  Config: TWebRtcClientConfig;
  Link: TWebRtcRouteLink;
  Send: TWhipClient;
  Receive: TWhepClient;
  Adapter: THttp;
  Http: IWebRtcHttpClient;

  procedure Reject(const Redirect: string; Expected: Integer);
  begin
    Adapter.Redirect:=Redirect;
    Adapter.Posts:=0;
    try
      Receive.Start(Source);
      Check(False, 'Expected client error');
    except
      on E: EWebRtc do
        Check((Active = 0) AND (Adapter.Posts = Expected), 'Failed client cleanup');
    end;
  end;

begin
  Adapter:=THttp.Create;
  Http:=Adapter;
  Adapter.Status:=201;
  Adapter.Redirect:='../stream/live?x=1';
  Adapter.Publish:=True;
  Config:=TWebRtcClientConfig.CreateDefault;
  Config.Audio:=False;
  Config.Bearer:='secret';
  Config.URL:='https://example.test/a/start';
  Send:=TWhipClient.Create(TFakeProvider.Create, Http, Config);
  try
    Send.Start(Viewer);
    Check(Active = 1, 'WHIP client');
    Send.Stop;
  finally
    Send.Free;
  end;
  Check((Adapter.Deletes = 1) AND (Active = 0), 'Single DELETE');
  Adapter.Publish:=False;
  Receive:=TWhepClient.Create(TFakeProvider.Create, Http, Config);
  try
    Receive.Start(Source);
    Receive.Stop;
    Adapter.Status:=406;
    Receive.Start(Source);
    Check((Adapter.Patches = 1) AND (Active = 1), 'WHEP counter-offer');
    Receive.Stop;
    Adapter.RejectPatch:=True;
    Reject(Adapter.Redirect, 2);
    Check((Adapter.Deletes = 4) AND (Adapter.Patches = 2), 'Failed PATCH cleanup');
    Adapter.Status:=401;
    Reject(Adapter.Redirect, 2);
    Reject('https://other.test/', 1);
    Reject('http://example.test/', 1);
    Reject('//other.test/', 1);
    Reject('/a/start', 4);
    Check(Adapter.Deletes = 4, 'No DELETE for untrusted responses');
    Router.Release('live/test', Source.Generation);
    Adapter.Redirect:='../stream/live?x=1';
    Adapter.Status:=201;
    Adapter.Posts:=0;
    Link:=TWebRtcRouteLink.Create(Router, 'live/test', 'valid', Receive);
    try
      Link.Pump(10, 0);
      Check((Active = 1) AND (Adapter.Posts = 2), 'Initial session');
      Link.Pump(15010, 0);
      Check((Active = 0) AND (Adapter.Deletes = 5) AND (Link.NextAttemptMS = 15260), 'First media timeout');
      Link.Pump(15259, 0);
      Check(Active = 0, 'Backoff');
      Link.Pump(15260, 0);
      Check((Active = 1) AND (Adapter.Posts = 4), 'New WHEP session');
      Link.Reconnect(15261);
      Adapter.Status:=403;
      try
        Link.Pump(15761, 0);
        Check(False, 'Expected authorization failure');
      except
        on E: EWebRtcAuthorization do
          Check((Active = 0) AND (Link.NextAttemptMS = High(UInt64)), 'Authorization retry stopped');
      end;
    finally
      Link.Free;
    end;
  finally
    Receive.Free;
  end;
end;

function TFakeProvider.CreatePeer(const Servers: TWebRtcIceServers; RelayOnly: Boolean): IWebRtcPeer;
begin
  Result:=TFakePeer.Create;
  Inc(Active);
end;

procedure TFakePeer.AddTrack(Kind: TMediaKind; const MediaSDP: string);
begin
  Check((Kind = mkVideo) AND ((Pos('a=recvonly', MediaSDP) > 0) OR
    (Pos('a=sendonly', MediaSDP) > 0)) AND
    (Pos('a=rtpmap:108 H264', MediaSDP) > 0), 'Negotiated track');
end;

procedure TFakePeer.SetRemote(const SDP: string; Offer: Boolean);
begin
  if Pos('bad-fingerprint', SDP) > 0 then
    raise EWebRtc.Create('Rejected fingerprint');
end;

procedure TFakePeer.AddCandidate(const Mid, Candidate: string);
begin
  Check((Mid = 'v') AND (Pos('candidate:', Candidate) = 1), 'Candidate mapping');
  Inc(Applied);
end;

function TFakePeer.LocalDescription(Offer: Boolean; TimeoutMS: Cardinal): string;
begin
  if Offer then
    Result:=OfferSDP
  else
    Result:='answer';
end;

function TFakePeer.State: TWebRtcState;
begin
  Result:=wsConnecting;
end;

function TFakePeer.Receive(Kind: TMediaKind; out Wire: TBytes): Boolean;
begin
  Wire:=nil;
  Result:=False;
end;

function TFakePeer.Send(Kind: TMediaKind; const Wire: TBytes): Boolean;
begin
  Result:=False;
end;

procedure TFakePeer.Close;
begin
  Check(NOT Closed, 'Duplicate close');
  Closed:=True;
  Dec(Active);
end;

procedure Test;
var
  R: TMediaRouter;
  H: TWebRtcEndpoints;
  Request: TWebRtcHttpRequest;
  Response: TWebRtcHttpResponse;
  Tracks: TWebRtcBindings;
  Location: string;
  Config: TWebRtcEndpointConfig;
  Source: IMediaPublisher;
  Track: TMediaTrack;

  procedure CounterOffer;
  begin
    Request.Method:='POST';
    Request.Path:='/whep/live/test';
    Request.Body:=StringReplace(OfferSDP, 'sendonly', 'recvonly', []);
    Response:=H.Handle(Request);
    Check((Response.Status = 406) AND (Response.Body = OfferSDP) AND
      (Response.Location <> '') AND (Active = 1), 'WHEP draft-05 counter-offer');
    Request.Path:=Response.Location;
    Request.Method:='PATCH';
  end;

begin
  Check(ParseWebRtcOffer(OfferSDP, True, Tracks) AND (Tracks[mkVideo].PT = 108), 'Codec selection');
  Check(NOT ParseWebRtcOffer(OfferSDP, False, Tracks), 'Direction');
  Check(NOT ParseWebRtcOffer(StringReplace(OfferSDP, 'rtcp-mux-only', 'x', []), True, Tracks), 'Mux');
  Check(ParseWebRtcAnswer(StringReplace(OfferSDP, 'rtcp-mux-only', 'x', []), True, Tracks), 'Answer mux');
  Check(NOT ParseWebRtcAnswer(StringReplace(OfferSDP, 'video 9', 'video 0', []), True, Tracks), 'Rejected track');
  Check(NOT ParseWebRtcAnswer(StringReplace(OfferSDP, 'sendonly', 'sendrecv', []), True, Tracks), 'Duplex answer');
  Check(NOT ParseWebRtcOffer(StringReplace(OfferSDP, 'BUNDLE v', 'BUNDLE b', []), True, Tracks), 'Bundle');
  Check(NOT ParseWebRtcOffer(StringReplace(OfferSDP, '42e01f', '64001f', []), True, Tracks), 'Profile');
  R:=TMediaRouter.Create(TMediaRouteConfig.CreateDefault, TPolicy.Create);
  Config:=TWebRtcEndpointConfig.CreateDefault;
  Config.MaxPeers:=1;
  Config.WhepCounterOffer:=True;
  H:=TWebRtcEndpoints.Create(R, TFakeProvider.Create, Config);
  try
    Request:=Default(TWebRtcHttpRequest);
    Request.Method:='OPTIONS';
    Check(H.Handle(Request).Status = 200, 'Preflight');
    Request.Method:='POST';
    Request.Path:='/whip/live/test';
    Check(H.Handle(Request).Status = 401, 'Missing authorization');
    Request.Bearer:='valid';
    Check(H.Handle(Request).Status = 415, 'Content type');
    Request.ContentType:='application/sdp';
    Request.Body:=OfferSDP + 'a=bad-fingerprint'#13#10;
    Check((H.Handle(Request).Status = 422) AND (Active = 0), 'Negotiation cleanup');
    Request.Body:=OfferSDP;
    Response:=H.Handle(Request);
    Check((Response.Status = 201) AND (Response.Body = 'answer') AND (Active = 1), 'WHIP answer');
    Check(H.Snapshot(0).Publishing AND (H.Snapshot(0).Path = 'live/test'), 'Publisher snapshot');
    Location:=Response.Location;
    Check((Length(Location) > 32) AND (H.Handle(Request).Status = 503), 'Session cap');
    Request.Method:='PATCH';
    Request.Path:=Location;
    Request.ContentType:='application/trickle-ice-sdpfrag';
    Request.Body:='a=ice-ufrag:test'#13#10'a=ice-pwd:1234567890123456789012'#13#10 +
      'm=video 9 UDP/TLS/RTP/SAVPF 108'#13#10'a=mid:v'#13#10 +
      'a=candidate:1 1 udp 12345 192.0.2.1 5000 typ host'#13#10;
    Check(H.Handle(Request).Status = 428, 'Missing ICE precondition');
    Request.IfMatch:='"stale"';
    Check(H.Handle(Request).Status = 412, 'Stale ICE precondition');
    Request.IfMatch:='*';
    Check(H.Handle(Request).Status = 422, 'Unsupported ICE restart');
    Request.IfMatch:=Response.ETag;
    Check((H.Handle(Request).Status = 204) AND (Applied = 1), 'Candidate PATCH');
    Response:=H.Handle(Request);
    Check((Response.Status = 204) AND (Response.ETag = '') AND (Applied = 1), 'Duplicate candidate');
    Request.Body:=StringReplace(Request.Body, 'ufrag:test', 'ufrag:other', []);
    Check(H.Handle(Request).Status = 422, 'Changed ICE credentials');
    Request.Body:='invalid';
    Check(H.Handle(Request).Status = 400, 'Invalid ICE fragment');
    Request.Method:='POST';
    Request.Path:='/whip/live/test';
    Request.Body:=OfferSDP;
    Request.ContentType:='application/sdp';
    H.Pump(RtmpGetTickCount64 + Config.FirstMediaMS + 1, 0);
    Check((H.Count = 0) AND (Active = 0), 'Expiry');
    Check((H.Stats.LastReason = wcFirstMediaTimeout) AND (H.Stats.PublishersAccepted = 1) AND
      (H.Stats.PublishersRejected = 4), 'Publisher outcome counters');
    Response:=H.Handle(Request);
    Check((Response.Status = 201) AND (Response.Location <> Location), 'Fresh resource');
    Request.Path:=Location;
    Request.Method:='DELETE';
    Check(H.Handle(Request).Status = 404, 'Stale resource');
    Request.Path:=Response.Location;
    Request.Bearer:='invalid';
    Check(H.Handle(Request).Status = 403, 'Wrong owner');
    Request.Bearer:='valid';
    Check((H.Handle(Request).Status = 200) AND (Active = 0), 'Delete');
    Check(H.Handle(Request).Status = 404, 'Repeated delete');
    Source:=R.Reserve('live/test', 'valid');
    Track:=Default(TMediaTrack);
    Track.Kind:=mkVideo;
    Track.Codec:=mcH264;
    Track.Revision:=1;
    Track.ClockRate:=90000;
    Track.Config:=MediaPayload(TBytes.Create(1, 66, $E0, 31, 255, 225, 0, 2, $67, 1, 1, 0, 2, $68, 2));
    Check(Source.Configure(Track), 'Video configuration');
    CounterOffer;
    H.Pump(RtmpGetTickCount64 + 30001, 0);
    Check((H.Handle(Request).Status = 404) AND (Active = 0), 'Unanswered offer expired');
    CounterOffer;
    Request.Body:=OfferSDP;
    Check((H.Handle(Request).Status = 422) AND (Active = 0), 'Invalid answer cleanup');
    CounterOffer;
    Request.Bearer:='invalid';
    Check(H.Handle(Request).Status = 403, 'Wrong PATCH owner');
    Request.Bearer:='valid';
    Request.ContentType:='text/plain';
    Check(H.Handle(Request).Status = 415, 'PATCH media type');
    Request.ContentType:='application/sdp';
    Response:=H.Handle(Request);
    Check((Response.Status = 204) AND (Response.Body = ''), 'Counter-offer accepted');
    Check(H.Handle(Request).Status = 422, 'Repeated answer');
    Request.ContentType:=IceFragmentType;
    Request.IfMatch:='*';
    Check(H.Handle(Request).Status = 422, 'Restart after counter-offer');
    Request.Method:='DELETE';
    Check((H.Handle(Request).Status = 200) AND (Active = 0), 'Viewer teardown');
    Check((H.Stats.LastReason = wcDeleted) AND (H.Stats.Closed[wcUnanswered] = 1) AND
      (H.Stats.Closed[wcNegotiationFailed] = 1) AND (H.Stats.ViewersAccepted = 3), 'Viewer outcomes');
    Clients(R, Source, R.Subscribe('live/test', 'valid'));
    R.Release('live/test', Source.Generation);
  finally
    H.Free;
    R.Free;
  end;
end;

procedure TestRestart;
const
  Credentials = 'a=ice-ufrag:next'#13#10'a=ice-pwd:abcdefghijklmnopqrstuv'#13#10;
  Media = 'm=video 9 UDP/TLS/RTP/SAVPF 108'#13#10'a=mid:v'#13#10;
  Candidate = 'a=candidate:2 1 UDP 42 127.0.0.1 54321 typ host'#13#10;
  Body = Credentials + Media + Candidate + 'a=end-of-candidates'#13#10;
var
  Ice: TWebRtcIceGeneration;
  SDP: string;
begin
  Ice:=TWebRtcIceGeneration.Create(OfferSDP + 'a=candidate:1 1 UDP 42 127.0.0.1 54320 typ host'#13#10);
  try
    Check(Ice.RestartSDP('a=recvonly'#13#10 + Body, SDP) = 400, 'Injected direction');
    Check(Ice.RestartSDP(Media + Candidate, SDP) = 400, 'Missing credentials');
    Check(Ice.RestartSDP(StringReplace(Body, 'next', 'test', []), SDP) = 422, 'Partial restart');
    Check(Ice.RestartSDP(StringReplace(Body, 'next', 'bad!', []), SDP) = 400, 'Invalid credential');
    Check(Ice.RestartSDP(Body, SDP) = 200, 'Valid ICE restart');
    Check((Pos('54320', SDP) = 0) AND (Pos(Candidate, SDP) > 0) AND
      (Pos('a=sendonly', SDP) > 0) AND (Pos(Credentials, SDP) > 0), 'Restart SDP merge');
    Check(Pos(Candidate, TWebRtcIceGeneration.RestartBody(SDP)) > 0, 'Restart response');
  finally
    Ice.Free;
  end;
end;

begin
  TestRestart;
  Test;
  WriteLn('WebRTC signaling tests PASS');
end.
