program WebRtcClientProbe;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  SysUtils, DateUtils, TRTMP.Core.Compat, TRTMP.Core.Media, TRTMP.Core.Routing, TRTMP.WebRTC.Provider,
  {$IFDEF TRTMP_WEBRTC_PION}TRTMP.WebRTC.Provider.Pion,{$ELSE}TRTMP.WebRTC.Provider.LibDataChannel,{$ENDIF} TRTMP.WebRTC.Http, TRTMP.WebRTC.Clients;

type
  TPolicy = class(TInterfacedObject, IMediaAuthorizer)
    function Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
  end;

function TPolicy.Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
begin
  Result:=Path = 'live/probe';
end;

procedure Run;
var
  Provider: IWebRtcProvider;
  Router: TMediaRouter;
  Source: IMediaPublisher;
  Config: TWebRtcClientConfig;
  Send: TWhipClient;
  Receive: TWhepClient;
  Started, Tick, NTP: UInt64;
  Local: TDateTime;
  Monitor: IMediaSubscription;
  Event: TMediaEvent;
  AudioReady, VideoReady, Restart: Boolean;
  Goal: UInt64;
begin
  if (ParamCount < 2) OR (ParamCount > 3) then
    raise Exception.Create('Expected library path and loopback port [--video]');
  Provider:={$IFDEF TRTMP_WEBRTC_PION}LoadPion{$ELSE}LoadDataChannel{$ENDIF}(ParamStr(1));
  Router:=TMediaRouter.Create(TMediaRouteConfig.CreateDefault, TPolicy.Create);
  Send:=nil;
  Receive:=nil;
  try
    Source:=Router.Reserve('live/probe', '');
    Config:=TWebRtcClientConfig.CreateDefault;
    Config.Trickle:=GetEnvironmentVariable('TRICKLE') = '1';
    if GetEnvironmentVariable('ICE_SERVER') <> '' then
    begin
      SetLength(Config.Servers, 1);
      Config.Servers[0]:=GetEnvironmentVariable('ICE_SERVER');
      Config.RelayOnly:=GetEnvironmentVariable('RELAY_ONLY') = '1';
    end;
    Config.Video:=ParamStr(3) = '--video';
    Monitor:=Router.Subscribe('live/probe', '');
    AudioReady:=False;
    VideoReady:=NOT Config.Video;
    Config.URL:='http://127.0.0.1:' + IntToStr(StrToInt(ParamStr(2)));
    Config.URL:=Config.URL + '/whep';
    Receive:=TWhepClient.Create(Provider, TWebRtcHttpClient.Create, Config);
    Receive.Start(Source);
    Config.URL:='http://127.0.0.1:' + ParamStr(2) + '/whip';
    Send:=TWhipClient.Create(Provider, TWebRtcHttpClient.Create, Config);
    Restart:=GetEnvironmentVariable('RESTART') = '1';
    Goal:=150;
    Started:=RtmpGetTickCount64;
    repeat
      Tick:=RtmpGetTickCount64;
      Local:=Now;
      NTP:=(UInt64(DateTimeToUnix(Local, False) + 2208988800) SHL 32) OR
        ((UInt64(MilliSecondOf(Local)) SHL 32) DIV 1000);
      if NOT Receive.Pump(Tick, NTP) then
        raise Exception.Create('WHEP disconnected');
      if Send.Peer = nil then
      begin
        while Monitor.Read(Event) do
          if Event.Kind = meUnit then
            if Event.Data.Track.Kind = mkAudio then
              AudioReady:=True
            else if Event.Data.Keyframe then
              VideoReady:=True;
        if AudioReady AND VideoReady then
          Send.Start(Router.Subscribe('live/probe', ''));
      end
      else if Send.Peer <> nil then
      begin
        if NOT Send.Pump(Tick, NTP) then
          raise Exception.Create('WHIP disconnected');
        if Restart AND (Send.Peer.Stats.Units >= 75) then
        begin
          if GetEnvironmentVariable('TRTMP_TEST_STUN') = '1' then
          begin
            WriteLn('Ready for NAT remapping');
            Flush(Output);
            Sleep(500);
          end;
          Receive.RestartIce;
          Send.RestartIce;
          Restart:=False;
          Goal:=Send.Peer.Stats.Units + 150;
        end;
        if Send.Peer.Stats.Units >= Goal then
          Break;
      end;
      if Tick - Started > 12000 then
        raise Exception.Create('Client media timeout');
      Sleep(2);
    until False;
    WriteLn('Media units received=', Receive.Peer.Stats.Units, ' sent=', Send.Peer.Stats.Units);
  finally
    Send.Free;
    Receive.Free;
    Router.Free;
  end;
end;

begin
  Run;
end.
