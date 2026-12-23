unit TRTMP.RTSP.Stream;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media, TRTMP.Core.Routing, TRTMP.Transport,
  TRTMP.RTP.SDP, TRTMP.RTP.Session, TRTMP.RTP.Sender, TRTMP.RTP.RTCP,
  TRTMP.RTP.Datagram, TRTMP.RTSP.Protocol;

type
  TRtspConnection = class
  private
    FSocket: IRtmpConnection;
    FParser: TRtspParser;
    FBuffer: TBytes;
  public
    constructor Create(const Socket: IRtmpConnection);
    destructor Destroy; override;
    procedure Write(const Message: TRtspMessage; TimeoutMS: Cardinal = 2000);
    function Read(out Message: TRtspMessage; TimeoutMS: Cardinal): Boolean;
    property Socket: IRtmpConnection read FSocket;
  end;

  TRtspStream = class
  private type
    TBinding = record
      Ready: Boolean;
      Transport: TRtspTransport;
      Datagram: TRtpDatagram;
      Receiver: TRtpReceiveSession;
      Sender: TRtpSender;
      Timer: TRtcpSchedule;
      LocalSSRC: UInt32;
    end;
  private
    FConnection: TRtspConnection;
    FTracks: TRtpDescriptions;
    FBindings: array[0..1] of TBinding;
    FSource: IMediaPublisher;
    FViewer: IMediaSubscription;
    FPending: TMediaEvent;
    FHasPending: Boolean;
    FUnits, FLastMedia: UInt64;
    FGeneration: UInt64;
    procedure Receive(Index: Integer; Control: Boolean; const Wire: TBytes; Tick, NTP: UInt64);
    procedure Send(Index: Integer; Control: Boolean; const Wire: TBytes);
    procedure Output(Tick: UInt64);
  public
    constructor Create(Connection: TRtspConnection);
    destructor Destroy; override;
    procedure Ingest(const Tracks: TRtpDescriptions; const Source: IMediaPublisher);
    procedure Deliver(const Viewer: IMediaSubscription);
    procedure Resume(const Viewer: IMediaSubscription);
    function RtpInfo(const Base: string): string;
    procedure Bind(Index: Integer; const Transport: TRtspTransport; Datagram: TRtpDatagram);
    function Bound(Index: Integer): Boolean;
    procedure Input(const Frame: TRtspMessage; Tick, NTP: UInt64);
    procedure Pump(Tick, NTP: UInt64);
    property Tracks: TRtpDescriptions read FTracks;
    property Units: UInt64 read FUnits;
    property LastMedia: UInt64 read FLastMedia;
  end;

function RtspNTP: UInt64;

implementation

uses
  DateUtils, TRTMP.Core.Compat, TRTMP.Core.Random, TRTMP.RTP.Packet;

function RtspNTP: UInt64;
var
  T: TDateTime;
begin
  T:=Now;
  Result:=(UInt64(DateTimeToUnix(T, False) + 2208988800) SHL 32) OR
    ((UInt64(MilliSecondOf(T)) SHL 32) DIV 1000);
end;

constructor TRtspConnection.Create(const Socket: IRtmpConnection);
begin
  inherited Create;
  FSocket:=Socket;
  FParser:=TRtspParser.Create;
  SetLength(FBuffer, 8192);
end;

destructor TRtspConnection.Destroy;
begin
  if FSocket <> nil then
    FSocket.Close;
  FParser.Free;
  inherited Destroy;
end;

procedure TRtspConnection.Write(const Message: TRtspMessage; TimeoutMS: Cardinal);
var
  Wire: TBytes;
  N, Offset: Integer;
  Start, Elapsed: UInt64;
begin
  Wire:=Message.Encode;
  Offset:=0;
  Start:=RtmpGetTickCount64;
  while Offset < Length(Wire) do
  begin
    Elapsed:=RtmpGetTickCount64 - Start;
    if Elapsed >= TimeoutMS then
      raise ERtsp.Create('RTSP write timeout');
    N:=FSocket.Send(Wire[Offset], Length(Wire) - Offset, Integer(TimeoutMS - Elapsed));
    if N <= 0 then
      raise ERtsp.Create('RTSP write failed');
    Inc(Offset, N);
  end;
end;

function TRtspConnection.Read(out Message: TRtspMessage; TimeoutMS: Cardinal): Boolean;
var
  N: Integer;
begin
  if FParser.Read(Message) then
    Exit(True);
  N:=FSocket.Receive(FBuffer[0], Length(FBuffer), TimeoutMS);
  if N > 0 then
    FParser.Feed(Copy(FBuffer, 0, N))
  else if NOT FSocket.Connected then
    raise ERtsp.Create('RTSP connection closed');
  Result:=FParser.Read(Message);
end;

constructor TRtspStream.Create(Connection: TRtspConnection);
begin
  inherited Create;
  FConnection:=Connection;
end;

destructor TRtspStream.Destroy;
var
  I: Integer;
begin
  for I:=0 to High(FBindings) do
  begin
    FBindings[I].Datagram.Free;
    FBindings[I].Receiver.Free;
    FBindings[I].Sender.Free;
    FBindings[I].Timer.Free;
  end;
  inherited Destroy;
end;

procedure TRtspStream.Ingest(const Tracks: TRtpDescriptions; const Source: IMediaPublisher);
var
  I: Integer;
begin
  if (Length(FTracks) <> 0) OR (Length(Tracks) < 1) OR (Length(Tracks) > 2) OR (Source = nil) then
    raise ERtsp.Create('Invalid RTSP source');
  FSource:=Source;
  FTracks:=Copy(Tracks, 0, Length(Tracks));
  for I:=0 to High(FTracks) do
    if NOT Source.Configure(Tracks[I].Track) then
      raise ERtsp.Create('Missing or invalid track configuration');
end;

procedure TRtspStream.Deliver(const Viewer: IMediaSubscription);
var
  I: Integer;
begin
  if (Viewer = nil) OR (Length(FTracks) <> 0) then
    raise ERtsp.Create('Invalid RTSP subscription');
  FViewer:=Viewer;
  while Viewer.Read(FPending) do
    case FPending.Kind of
      meStart: FGeneration:=FPending.Generation;
      meEnd, meTimeout: raise ERtsp.Create('RTSP source unavailable');
      meUnit:
        begin
          FHasPending:=True;
          Break;
        end;
      meConfig:
        begin
          I:=Length(FTracks);
          if I >= 2 then
            raise ERtsp.Create('Too many RTSP tracks');
          SetLength(FTracks, I + 1);
          FTracks[I].Track:=FPending.Data.Track;
          FTracks[I].PayloadType:=96 + I;
          FTracks[I].Endpoints:=TRtpEndpoints.Create('0.0.0.0', 0, 0, False);
          FTracks[I].Control:='trackID=' + IntToStr(I);
        end;
    end;
  if Length(FTracks) = 0 then
    raise ERtsp.Create('No configured RTSP tracks');
end;

procedure TRtspStream.Resume(const Viewer: IMediaSubscription);
var
  E: TMediaEvent;
  I: Integer;
begin
  if (Viewer = nil) OR NOT Viewer.Read(E) OR (E.Kind <> meStart) OR (E.Generation <> FGeneration) then
    raise ERtsp.Create('RTSP source replaced');
  FViewer:=Viewer;
  FHasPending:=False;
  for I:=0 to High(FTracks) do
    if FBindings[I].Sender <> nil then
      FBindings[I].Sender.ResetTimeline;
end;

function TRtspStream.RtpInfo(const Base: string): string;
var
  I: Integer;
  S: TRtpSender;
begin
  Result:='';
  for I:=0 to High(FTracks) do
  begin
    S:=FBindings[I].Sender;
    if S = nil then
      Continue;
    if Result <> '' then
      Result:=Result + ',';
    Result:=Result + 'url=' + Base + FTracks[I].Control + ';seq=' + IntToStr(S.NextSequence) +
      ';rtptime=' + IntToStr(Int64(S.TimestampBase));
  end;
end;

function TRtspStream.Bound(Index: Integer): Boolean;
begin
  Result:=(Index >= 0) AND (Index < Length(FTracks)) AND FBindings[Index].Ready;
end;

procedure TRtspStream.Bind(Index: Integer; const Transport: TRtspTransport; Datagram: TRtpDatagram);
var
  I: Integer;
  C: TRtpSendConfig;
  Other: TRtspTransport;
begin
  if (Index < 0) OR (Index >= Length(FTracks)) OR Bound(Index) OR (Transport.TCP <> (Datagram = nil)) then
    raise ERtsp.Create('Invalid RTSP track binding');
  for I:=0 to High(FTracks) do
    if Bound(I) AND Transport.TCP AND FBindings[I].Transport.TCP then
    begin
      Other:=FBindings[I].Transport;
      if (Other.ClientRTP = Transport.ClientRTP) OR (Other.ClientRTCP = Transport.ClientRTCP) OR
        (Other.ClientRTP = Transport.ClientRTCP) OR (Other.ClientRTCP = Transport.ClientRTP) then
        raise ERtsp.Create('RTSP channel already bound');
    end;
  FBindings[Index].LocalSSRC:=MediaRandom;
  if FViewer <> nil then
  begin
    C:=TRtpSendConfig.CreateDefault;
    C.Track:=FTracks[Index].Track;
    C.Header.PayloadType:=FTracks[Index].PayloadType;
    C.Header.SSRC:=FBindings[Index].LocalSSRC;
    FBindings[Index].Sender:=TRtpSender.Create(C, MediaRandom);
  end;
  FBindings[Index].Timer:=TRtcpSchedule.Create(RtmpGetTickCount64, 'trtmp@rtsp', 128000, 48, MediaRandom);
  FBindings[Index].Transport:=Transport;
  FBindings[Index].Datagram:=Datagram;
  FBindings[Index].Ready:=True;
end;

procedure TRtspStream.Receive(Index: Integer; Control: Boolean; const Wire: TBytes; Tick, NTP: UInt64);
var
  Messages: TRtcpMessages;
  I: Integer;
  P: TRtpPacket;
  C: TRtpReceiveConfig;
begin
  if Control then
  begin
    if ParseRtcp(Wire, Messages) then
    begin
      FBindings[Index].Timer.NotePacket(Length(Wire));
      if FBindings[Index].Receiver <> nil then
        for I:=0 to High(Messages) do
          if Messages[I].Kind = rkSenderReport then
            FBindings[Index].Receiver.SenderReport(Messages[I], Tick, NTP);
    end;
    Exit;
  end;
  if FSource = nil then
    raise ERtsp.Create('Unexpected inbound media');
  if FBindings[Index].Receiver = nil then
  begin
    if NOT TRtpPacket.TryParse(Wire, P, 2048, 256) OR (P.PayloadType <> FTracks[Index].PayloadType) then
      Exit;
    C:=TRtpReceiveConfig.CreateDefault;
    C.Track:=FTracks[Index].Track;
    C.SSRC:=P.SSRC;
    C.LocalSSRC:=FBindings[Index].LocalSSRC;
    C.PayloadType:=P.PayloadType;
    FBindings[Index].Receiver:=TRtpReceiveSession.Create(C);
  end;
  FBindings[Index].Receiver.Push(Wire, Tick);
end;

procedure TRtspStream.Input(const Frame: TRtspMessage; Tick, NTP: UInt64);
var
  I: Integer;
  T: TRtspTransport;
begin
  for I:=0 to High(FTracks) do
    if Bound(I) AND FBindings[I].Transport.TCP then
    begin
      T:=FBindings[I].Transport;
      if (Frame.Channel = T.ClientRTP) OR (Frame.Channel = T.ClientRTCP) then
      begin
        Receive(I, Frame.Channel = T.ClientRTCP, Frame.Data, Tick, NTP);
        Exit;
      end;
    end;
  raise ERtsp.Create('Unknown interleaved channel');
end;

procedure TRtspStream.Send(Index: Integer; Control: Boolean; const Wire: TBytes);
var
  Channel: Integer;
begin
  if FBindings[Index].Datagram <> nil then
    FBindings[Index].Datagram.Send(Wire, Control)
  else
  begin
    if Control then
      Channel:=FBindings[Index].Transport.ClientRTCP
    else
      Channel:=FBindings[Index].Transport.ClientRTP;
    FConnection.Write(TRtspMessage.Frame(Channel, Wire));
  end;
end;

procedure TRtspStream.Output(Tick: UInt64);
var
  I, J: Integer;
  S: TRtpSender;
  Wire: TBytes;
begin
  for J:=1 to 128 do
  begin
    for I:=0 to High(FTracks) do
    begin
      S:=FBindings[I].Sender;
      while (S <> nil) AND S.Busy do
      begin
        if NOT S.Read(Tick * 1000, Wire) then
          Exit;
        Send(I, False, Wire);
        FLastMedia:=Tick;
      end;
    end;
    if NOT FHasPending AND NOT FViewer.Read(FPending) then
      Exit;
    FHasPending:=False;
    if FPending.Kind IN [meEnd, meTimeout] then
      raise ERtsp.Create('RTSP source ended');
    if FPending.Kind = meGap then
      FViewer.RequestKeyframe;
    if NOT (FPending.Kind IN [meConfig, meUnit]) then
      Continue;
    for I:=0 to High(FTracks) do
      if Bound(I) AND (FTracks[I].Track.Kind = FPending.Data.Track.Kind) then
      begin
        if FTracks[I].Track.Revision <> FPending.Data.Track.Revision then
          raise ERtsp.Create('RTSP track configuration changed');
        if FPending.Kind = meUnit then
        begin
          if NOT FBindings[I].Sender.Queue(FPending.Data, Tick * 1000) then
            raise ERtsp.Create('RTSP packetization failed');
          Inc(FUnits);
        end;
      end;
  end;
end;

procedure TRtspStream.Pump(Tick, NTP: UInt64);
var
  I, J: Integer;
  D: TMediaAccessUnit;
  Wire: TBytes;
  Control: Boolean;
  M: TRtcpMessage;
begin
  if FViewer <> nil then
    Output(Tick);
  for I:=0 to High(FTracks) do
    if Bound(I) then
    begin
      if FBindings[I].Datagram <> nil then
        for J:=1 to 128 do
        begin
          if NOT FBindings[I].Datagram.Read(Wire, Control) then
            Break;
          // A recording server may probe the client's UDP media port.
          // A sending track consumes only RTCP from its peer.
          if (FSource = nil) AND NOT Control then
            Continue;
          Receive(I, Control, Wire, Tick, NTP);
        end;
      if FBindings[I].Receiver <> nil then
        while FBindings[I].Receiver.Read(Tick, D) do
        begin
          if NOT FSource.Publish(D) then
            raise ERtsp.Create('RTSP publisher no longer active');
          Inc(FUnits);
          FLastMedia:=Tick;
        end;
      if FBindings[I].Timer.Due(Tick) then
      begin
        if FBindings[I].Receiver <> nil then
          M:=FBindings[I].Receiver.ReceiverReport(Tick)
        else if FBindings[I].Sender <> nil then
          M:=FBindings[I].Sender.SenderReport(Tick * 1000, NTP)
        else
          Continue;
        Send(I, True, FBindings[I].Timer.Emit(Tick, M));
      end;
    end;
end;

end.
