program RtpLoopbackConsole;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  SysUtils, Classes, DateUtils, TRTMP.Core.Compat, TRTMP.Core.Media, TRTMP.Core.Random,
  TRTMP.Core.Routing, TRTMP.RTMP.Types, TRTMP.RTMP.Server, TRTMP.RTMP.Client,
  TRTMP.RTMP.Media.Buffer, TRTMP.RTMP.Media.Bridge, TRTMP.RTMP.Pipeline.Bridge,
  TRTMP.Transport.Datagram, TRTMP.Transport.Datagram.Native, TRTMP.RTP.Datagram,
  TRTMP.RTP.RTCP, TRTMP.RTP.Session, TRTMP.RTP.Sender, TRTMP.RTP.SDP;

type
  TLoopback = class(TInterfacedObject, IRtpDestinationPolicy, IMediaAuthorizer)
    function Allow(Action: TMediaAction; const Path, Credential: string): Boolean; overload;
    function Allow(const Destination: TDatagramEndpoint; Control: Boolean): Boolean; overload;
  end;

  // Optional detour through a real verified loopback RTMPS connection.
  TSecureBridge = class
  private
    FRouter: TMediaRouter;
    FServer: TRtmpServer;
    FReader: TRtmpToMediaSink;
    FWriter: TMediaToRtmpSink;
    FBuffer: TRtmpCircularBuffer;
    FClient: TRtmpClient;
    FViewer: IMediaSubscription;
    FStarted: Boolean;
  public
    constructor Create(const Track: TMediaTrack; const Cert, Key: string; Port: Integer);
    destructor Destroy; override;
    procedure Write(const Data: TMediaAccessUnit);
    function Read(out Data: TMediaAccessUnit): Boolean;
  end;

function TLoopback.Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
begin
  Result:=Path = 'live/rtp';
end;

constructor TSecureBridge.Create(const Track: TMediaTrack; const Cert, Key: string; Port: Integer);
var
  E: TMediaEvent;
  Config: TRtmpServerConfig;
begin
  inherited Create;
  if NOT Track.Valid OR (Port < 1024) OR (Port > 65535) then
    raise Exception.Create('Invalid RTMPS port or missing codec headers');
  FRouter:=TMediaRouter.Create(TMediaRouteConfig.CreateDefault, TLoopback.Create);
  Config:=TRtmpServerConfig.CreateDefault.WithBind('127.0.0.1', Port).WithTls(Cert, Key);
  Config.AllowPlay:=False;
  Config.MaxSessions:=1;
  FServer:=TRtmpServer.Create(Config);
  FReader:=TRtmpToMediaSink.Create(FRouter, TRtmpBridgeConfig.CreateDefault);
  FServer.PacketSink:=FReader;
  FServer.PublishAdmission:=FReader.PublishAdmission;
  FServer.Start;
  FBuffer:=TRtmpCircularBuffer.Create(512, 8388608, 2000);
  FWriter:=TMediaToRtmpSink.Create(FBuffer, True, True);
  FClient:=TRtmpClient.Create(TRtmpClientConfig.CreateDefault.WithTargetUrl(
    'rtmps://127.0.0.1:' + IntToStr(Port) + '/live/rtp').WithTlsVerification(True, Cert));
  FClient.AttachBuffer(FBuffer);
  E:=Default(TMediaEvent);
  E.Generation:=1;
  E.Kind:=meStart;
  FWriter.Consume(E);
  E.Kind:=meConfig;
  E.Data.Track:=Track;
  if FWriter.Consume(E) <> brConfigured then
    raise Exception.Create('RTMPS configuration rejected');
end;

destructor TSecureBridge.Destroy;
begin
  FClient.Free;
  FServer.Free;
  FReader.Free;
  FViewer:=nil;
  FRouter.Free;
  FWriter.Free;
  FBuffer.Free;
  inherited Destroy;
end;

procedure TSecureBridge.Write(const Data: TMediaAccessUnit);
var
  E: TMediaEvent;
begin
  E:=Default(TMediaEvent);
  E.Generation:=1;
  E.Kind:=meUnit;
  E.Data:=Data;
  if FWriter.Consume(E) <> brPublished then
    raise Exception.Create('RTMPS rejected media');
  if NOT FStarted then
  begin
    FStarted:=True;
    FClient.Start;
  end;
end;

function TSecureBridge.Read(out Data: TMediaAccessUnit): Boolean;
var
  E: TMediaEvent;
begin
  Result:=False;
  if FViewer = nil then
    FViewer:=FRouter.Subscribe('live/rtp', '');
  if FViewer = nil then
    Exit;
  while FViewer.Read(E) do
    case E.Kind of
      meEnd, meTimeout: raise Exception.Create('RTMPS bridge stopped');
      meUnit:
        begin
          Data:=E.Data;
          Exit(True);
        end;
    end;
end;

function TLoopback.Allow(const Destination: TDatagramEndpoint; Control: Boolean): Boolean;
begin
  Result:=(Destination.Address = '127.0.0.1') OR (Destination.Address = '::1');
end;

function WallTime: UInt64;
var
  T: TDateTime;
begin
  T:=Now;
  Result:=(UInt64(DateTimeToUnix(T, False) + 2208988800) SHL 32) OR
    ((UInt64(MilliSecondOf(T)) SHL 32) DIV 1000);
end;

procedure Run;
var
  Bridge: TSecureBridge;
  Text: TStringList;
  Description: TRtpDescriptions;
  Factory: IDatagramFactory;
  Policy: IRtpDestinationPolicy;
  Inbound, Outbound: TRtpDatagram;
  Receiver: TRtpReceiveSession;
  Sender: TRtpSender;
  ReceiveConfig: TRtpReceiveConfig;
  SendConfig: TRtpSendConfig;
  Reports: TRtcpMessages;
  TimerIn, TimerOut: TRtcpSchedule;
  Wire: TBytes;
  Control: Boolean;
  Tick, Started, Last, NTP: UInt64;
  I, J, Port, Step, Sent, Received, SR, RR: Integer;
  D: TMediaAccessUnit;
  Address: string;
  Input, Target: TRtpEndpoints;
begin
  Bridge:=nil;
  if NOT (ParamCount IN [2, 5]) then
    raise Exception.Create('Expected input and output SDP file paths [certificate key RTMPS-port]');
  Text:=TStringList.Create;
  Receiver:=nil;
  Sender:=nil;
  Inbound:=nil;
  Outbound:=nil;
  TimerIn:=nil;
  TimerOut:=nil;
  try
    Text.LoadFromFile(ParamStr(1));
    if NOT ParseRtpSDP(Text.Text, Description) OR (Length(Description) <> 1) then
      raise Exception.Create('Expected a single RTP track');
    Input:=Description[0].Endpoints;
    Address:=Input.Media.Address;
    Port:=Input.Media.Port;
    Step:=Ord(NOT Input.Mux);
    if ((Address <> '127.0.0.1') AND (Address <> '::1')) OR
      (Address <> Input.Control.Address) OR (Port > 65528) OR (Port < 1024) OR
      (Input.Control.Port <> Port + Step) then
      raise Exception.Create('Expected loopback RTP with adjacent or multiplexed RTCP');
    Factory:=TNativeDatagramFactory.Create;
    Policy:=TLoopback.Create;
    Inbound:=TRtpDatagram.Create(Factory, Input);
    Inbound.SetRemote(TRtpEndpoints.Create(Address, Port + 2, Port + 2 + Step, Input.Mux), Policy);
    Outbound:=TRtpDatagram.Create(Factory, TRtpEndpoints.Create(Address, Port + 4, Port + 4 + Step, Input.Mux));
    Target:=TRtpEndpoints.Create(Address, Port + 6, Port + 6 + Step, Input.Mux);
    Outbound.SetRemote(Target, Policy);
    ReceiveConfig:=TRtpReceiveConfig.CreateDefault;
    ReceiveConfig.Track:=Description[0].Track;
    ReceiveConfig.PayloadType:=Description[0].PayloadType;
    ReceiveConfig.SSRC:=1234;
    ReceiveConfig.LocalSSRC:=MediaRandom;
    Receiver:=TRtpReceiveSession.Create(ReceiveConfig);
    if ParamCount = 5 then
      Bridge:=TSecureBridge.Create(ReceiveConfig.Track, ParamStr(3), ParamStr(4), StrToInt(ParamStr(5)));
    Description[0].Endpoints:=Target;
    Description[0].PayloadType:=110;
    SendConfig:=TRtpSendConfig.CreateDefault;
    SendConfig.Track:=Description[0].Track;
    SendConfig.Header.PayloadType:=Description[0].PayloadType;
    SendConfig.InjectParameters:=False;
    Sender:=TRtpSender.Create(SendConfig, MediaRandom);
    Text.Text:=WriteRtpSDP(Description);
    Text.SaveToFile(ParamStr(2));
    Started:=RtmpGetTickCount64;
    TimerIn:=TRtcpSchedule.Create(Started, 'in@loopback', 128000, 48, MediaRandom);
    TimerOut:=TRtcpSchedule.Create(Started, 'out@loopback', 128000, 48, MediaRandom);
    Sent:=0;
    Received:=0;
    SR:=0;
    RR:=0;
    Last:=Started;
    WriteLn('Ready');
    Flush(Output);
    repeat
      Tick:=RtmpGetTickCount64;
      NTP:=WallTime;
      for I:=1 to 128 do
      begin
        if NOT Inbound.Read(Wire, Control) then
          Break;
        if Control then
        begin
          if ParseRtcp(Wire, Reports) then
            for J:=0 to High(Reports) do
              if (Reports[J].Kind = rkSenderReport) AND (Reports[J].SSRC = ReceiveConfig.SSRC) then
              begin
                Receiver.SenderReport(Reports[J], Tick, NTP);
                TimerIn.NotePacket(Length(Wire));
                Inc(SR);
              end;
        end else if Receiver.Push(Wire, Tick) then
        begin
          Inc(Received);
          Last:=Tick;
        end;
      end;
      for I:=1 to 32 do
      begin
        if NOT Outbound.Read(Wire, Control) then
          Break;
        if Control AND ParseRtcp(Wire, Reports) then
          for J:=0 to High(Reports) do
            if (Reports[J].Kind = rkReceiverReport) AND (Length(Reports[J].Reports) > 0) AND
              (Reports[J].Reports[0].SSRC = Sender.SSRC) then
            begin
              TimerOut.NotePacket(Length(Wire));
              Inc(RR);
            end;
      end;
      if Bridge <> nil then
        while Receiver.Read(Tick, D) do
          Bridge.Write(D);
      for I:=1 to 256 do
      begin
        if NOT Sender.Busy then
        begin
          if Bridge <> nil then
          begin
            if NOT Bridge.Read(D) then
              Break;
            // The input SDP describes this single track on both sides.
            D.Track:=SendConfig.Track;
          end else if NOT Receiver.Read(Tick, D) then
            Break;
          if NOT Sender.Queue(D, Tick * 1000) then
            raise Exception.Create('Cannot packetize RTP unit');
          Inc(Sent);
        end;
        if NOT Sender.Read(Tick * 1000, Wire) then
          Break;
        Outbound.Send(Wire, False);
      end;
      if (Received > 0) AND TimerIn.Due(Tick) then
        Inbound.Send(TimerIn.Emit(Tick, Receiver.ReceiverReport(Tick)), True);
      if (Sent > 0) AND TimerOut.Due(Tick) then
        Outbound.Send(TimerOut.Emit(Tick, Sender.SenderReport(Tick * 1000, NTP)), True);
      Sleep(1);
    until ((Received > 0) AND (Tick - Last > 700) AND NOT Sender.Busy) OR (Tick - Started > 15000);
    if Sent > 0 then
      Outbound.Send(TimerOut.Emit(Tick, Sender.SenderReport(Tick * 1000, NTP), True), True);
    WriteLn('RTP packets=', Received, ' units=', Sent, ' SR=', SR, ' RR=', RR,
      ' invalid=', Receiver.Stats.Invalid, ' lost=', Receiver.Stats.Missing);
    if (Sent < 20) OR (SR = 0) OR (Receiver.Stats.Invalid > 0) then
      raise Exception.Create('Insufficient media or reports');
  finally
    Bridge.Free;
    TimerOut.Free;
    TimerIn.Free;
    Sender.Free;
    Receiver.Free;
    Outbound.Free;
    Inbound.Free;
    Text.Free;
  end;
end;

begin
  Run;
end.
