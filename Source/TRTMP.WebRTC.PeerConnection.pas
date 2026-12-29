unit TRTMP.WebRTC.PeerConnection;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media, TRTMP.Core.Routing, TRTMP.WebRTC.Provider,
  TRTMP.WebRTC.Signaling, TRTMP.WebRTC.Ice, TRTMP.RTP.Session, TRTMP.RTP.Feedback, TRTMP.RTP.Sender, TRTMP.RTP.RTCP;

type
  TWebRtcPeerStats = record
    Received, Sent, Reports, Units: UInt64;
    LastMediaMS, SentBytes, ReceivedBytes, Retransmitted: UInt64;
    VideoSkipped, NacksSent, NacksReceived, PlisSent, PlisReceived: UInt64;
    VideoSuspended: Boolean;
    Bitrate: array[TMediaKind] of UInt32;
    RTT: array[TMediaKind] of Integer;
    HaveLossReport: array[TMediaKind] of Boolean;
    FractionLost: array[TMediaKind] of Byte;
    StopReason: TRtpStopReason;
    State: TWebRtcState;
    Incoming: array[TMediaKind] of TRtpReceiveStats;
  end;

  // One owner pumps a peer. Inbound and outbound peers use independent
  // RTP sessions, negotiated payload types and sequence numbers.
  TWebRtcPeerConnection = class
  private
    FPeer: IWebRtcPeer;
    FRemoteIce: TWebRtcIceGeneration;
    FSource: IMediaPublisher;
    FViewer: IMediaSubscription;
    FBindings: TWebRtcBindings;
    FTracks: array[TMediaKind] of TMediaTrack;
    FReceivers: array[TMediaKind] of TRtpReceiveSession;
    FSenders: array[TMediaKind] of TRtpSender;
    FFeedback: array[TMediaKind] of TRtpFeedback;
    FTimers: array[TMediaKind] of TRtcpSchedule;
    FLocal, FRemote: array[TMediaKind] of UInt32;
    FLastFeedback: array[TMediaKind] of UInt64;
    FLastNack: array[TMediaKind] of UInt64;
    FSPS, FPPS: TBytes;
    FCName: string;
    FPending: TMediaEvent;
    FHasPending, FEnded, FAnchored: Boolean;
    FStats: TWebRtcPeerStats;
    procedure BindSource(Kind: TMediaKind; SSRC: UInt32);
    procedure BindViewer(const Track: TMediaTrack);
    procedure InputPicture(var Data: TMediaAccessUnit);
    procedure Input(Kind: TMediaKind; NowMS, NTP: UInt64);
    procedure Control(Kind: TMediaKind; const Wire: TBytes; NowMS, NTP: UInt64);
    procedure Output(NowMS: UInt64);
    procedure Send(Kind: TMediaKind; const Wire: TBytes);
  public
    constructor Create(const Peer: IWebRtcPeer; const Bindings: TWebRtcBindings;
      const Source: IMediaPublisher; const Viewer: IMediaSubscription);
    destructor Destroy; override;
    function Snapshot: TWebRtcPeerStats;
    function Answer(const Offer: string; GatherTimeoutMS: Cardinal): string;
    function LocalOffer(GatherTimeoutMS: Cardinal): string;
    procedure AcceptAnswer(const SDP: string);
    function AnswerRestart(const Body: string; TimeoutMS: Cardinal; out Reply: string): Integer;
    function BeginRestart(TimeoutMS: Cardinal): string;
    procedure FinishRestart(const Body: string);
    function CanRestart: Boolean;
    function AddCandidates(const Fragment: string): Integer;
    function Pump(NowMS, NTP: UInt64): Boolean;
    property Stats: TWebRtcPeerStats read FStats;
  end;

implementation

uses
  TRTMP.Core.Bytes, TRTMP.RTP.Packet, TRTMP.Core.Compat;

function SameBytes(const A, B: TBytes): Boolean;
begin
  Result:=(Length(A) = Length(B)) AND ((Length(A) = 0) OR CompareMem(@A[0], @B[0], Length(A)));
end;

function Compatible(const SPS: TBytes; Offset: Integer): Boolean;
begin
  Result:=(Length(SPS) >= Offset + 3) AND (SPS[Offset] = 66) AND
    ((SPS[Offset + 1] AND $40) <> 0) AND (SPS[Offset + 2] <= 31);
end;

function OpusHead: IMediaPayload;
var
  B: TBytes;
begin
  B:=RtmpStringToUtf8Bytes('OpusHead');
  SetLength(B, 19);
  B[8]:=1;
  B[9]:=2;
  B[12]:=$80;
  B[13]:=$BB;
  Result:=MediaPayload(B);
end;

constructor TWebRtcPeerConnection.Create(const Peer: IWebRtcPeer; const Bindings: TWebRtcBindings;
  const Source: IMediaPublisher; const Viewer: IMediaSubscription);
var
  Kind: TMediaKind;
begin
  inherited Create;
  if (Peer = nil) OR ((Source = nil) = (Viewer = nil)) then
    raise EWebRtc.Create('Expected one media direction');
  FPeer:=Peer;
  FBindings:=Bindings;
  FSource:=Source;
  FViewer:=Viewer;
  FCName:=WebRtcToken;
  for Kind:=Low(TMediaKind) to High(TMediaKind) do
    if Bindings[Kind].Enabled then
    begin
      FLocal[Kind]:=WebRtcRandom;
      FTimers[Kind]:=TRtcpSchedule.Create(RtmpGetTickCount64, FCName, 64000, 64, WebRtcRandom);
      FPeer.AddTrack(Kind, LocalMedia(Kind, Bindings[Kind], Viewer <> nil, FLocal[Kind], FCName));
    end;
  if Viewer <> nil then
  begin
    while Viewer.Read(FPending) do
      case FPending.Kind of
        meConfig: BindViewer(FPending.Data.Track);
        meUnit:
          begin
            FHasPending:=True;
            Break;
          end;
        meEnd, meTimeout: raise EWebRtc.Create('Stream ended');
      end;
    for Kind:=Low(TMediaKind) to High(TMediaKind) do
      if Bindings[Kind].Enabled AND (FSenders[Kind] = nil) then
        raise EWebRtc.Create('Requested track unavailable');
  end;
end;

destructor TWebRtcPeerConnection.Destroy;
var
  Kind: TMediaKind;
begin
  if FPeer <> nil then
    FPeer.Close;
  FRemoteIce.Free;
  for Kind:=Low(TMediaKind) to High(TMediaKind) do
  begin
    FFeedback[Kind].Free;
    FTimers[Kind].Free;
    FReceivers[Kind].Free;
    FSenders[Kind].Free;
  end;
  inherited Destroy;
end;

function TWebRtcPeerConnection.Snapshot: TWebRtcPeerStats;
var
  Kind: TMediaKind;
begin
  Result:=FStats;
  Result.State:=FPeer.State;
  for Kind:=Low(TMediaKind) to High(TMediaKind) do
    if FReceivers[Kind] <> nil then
      Result.Incoming[Kind]:=FReceivers[Kind].Stats;
end;

function TWebRtcPeerConnection.Answer(const Offer: string; GatherTimeoutMS: Cardinal): string;
begin
  FreeAndNil(FRemoteIce);
  FRemoteIce:=TWebRtcIceGeneration.Create(Offer);
  FPeer.SetRemote(Offer, True);
  Result:=FPeer.LocalDescription(False, GatherTimeoutMS);
end;

function TWebRtcPeerConnection.LocalOffer(GatherTimeoutMS: Cardinal): string;
begin
  Result:=FPeer.LocalDescription(True, GatherTimeoutMS);
end;

procedure TWebRtcPeerConnection.AcceptAnswer(const SDP: string);
var
  Tracks: TWebRtcBindings;
  K: TMediaKind;
begin
  if NOT ParseWebRtcAnswer(SDP, FSource <> nil, Tracks) then
    raise EWebRtc.Create('Invalid streaming answer');
  for K:=Low(TMediaKind) to High(TMediaKind) do
    if (Tracks[K].Enabled <> FBindings[K].Enabled) OR
      (Tracks[K].Enabled AND ((Tracks[K].Mid <> FBindings[K].Mid) OR
       (Tracks[K].PT <> FBindings[K].PT) OR (Tracks[K].Profile <> FBindings[K].Profile))) then
      raise EWebRtc.Create('Answer changed media binding');
  FreeAndNil(FRemoteIce);
  FRemoteIce:=TWebRtcIceGeneration.Create(SDP);
  FPeer.SetRemote(SDP, False);
  for K:=Low(TMediaKind) to High(TMediaKind) do
  begin
    FBindings[K].Nack:=FBindings[K].Nack AND Tracks[K].Nack;
    FBindings[K].Pli:=FBindings[K].Pli AND Tracks[K].Pli;
  end;
end;

function TWebRtcPeerConnection.CanRestart: Boolean;
begin
  Result:=(FRemoteIce <> nil) AND Supports(FPeer, IWebRtcRestartPeer);
end;

function TWebRtcPeerConnection.AnswerRestart(const Body: string; TimeoutMS: Cardinal; out Reply: string): Integer;
var
  SDP: string;
  NewIce: TWebRtcIceGeneration;
begin
  Reply:='';
  if NOT CanRestart then
    Exit(422);
  Result:=FRemoteIce.RestartSDP(Body, SDP);
  if Result <> 200 then
    Exit;
  NewIce:=TWebRtcIceGeneration.Create(SDP);
  try
    FPeer.SetRemote(SDP, True);
    Reply:=TWebRtcIceGeneration.RestartBody(FPeer.LocalDescription(False, TimeoutMS));
    FRemoteIce.Free;
    FRemoteIce:=NewIce;
    NewIce:=nil;
  finally
    NewIce.Free;
  end;
end;

function TWebRtcPeerConnection.BeginRestart(TimeoutMS: Cardinal): string;
var
  Native: IWebRtcRestartPeer;
begin
  if NOT Supports(FPeer, IWebRtcRestartPeer, Native) then
    raise EWebRtc.Create('ICE restart unavailable');
  Result:=TWebRtcIceGeneration.RestartBody(Native.RestartOffer(TimeoutMS));
end;

procedure TWebRtcPeerConnection.FinishRestart(const Body: string);
var
  SDP: string;
begin
  if (FRemoteIce = nil) OR (FRemoteIce.RestartSDP(Body, SDP) <> 200) then
    raise EWebRtc.Create('Invalid ICE restart answer');
  AcceptAnswer(SDP);
end;

function TWebRtcPeerConnection.AddCandidates(const Fragment: string): Integer;
begin
  if FRemoteIce = nil then
    Exit(422);
  Result:=FRemoteIce.Apply(FPeer, Fragment);
end;

procedure TWebRtcPeerConnection.BindViewer(const Track: TMediaTrack);
var
  C: TRtpSendConfig;
  K: TMediaKind;
begin
  K:=Track.Kind;
  if NOT FBindings[K].Enabled then
    Exit;
  if ((K = mkAudio) AND (Track.Codec <> mcOpus)) OR
    ((K = mkVideo) AND ((Track.Codec <> mcH264) OR NOT Compatible(Track.Config.Bytes, 1))) then
    raise EWebRtc.Create('Incompatible route codec');
  if FSenders[K] <> nil then
  begin
    if (K = mkVideo) AND (Track.Revision > FTracks[K].Revision) then
    begin
      // The router resumes at an IDR. Preserve this peer's SSRC and sequence.
      FSenders[K].UpdateH264(Track);
      FTracks[K]:=Track;
    end else if NOT SameBytes(Track.Config.Bytes, FTracks[K].Config.Bytes) then
      raise EWebRtc.Create('Track changed, reconnect required');
    Exit;
  end;
  FTracks[K]:=Track;
  C:=TRtpSendConfig.CreateDefault;
  C.Track:=Track;
  C.Header.SSRC:=FLocal[K];
  C.Header.PayloadType:=FBindings[K].PT;
  C.ProtectionBytes:=24;
  C.Nack:=FBindings[K].Nack;
  C.Pli:=FBindings[K].Pli;
  FSenders[K]:=TRtpSender.Create(C, WebRtcRandom);
  if K = mkVideo then
    FFeedback[K]:=TRtpFeedback.Create(FSenders[K].SSRC, 96000, 4000000)
  else
    FFeedback[K]:=TRtpFeedback.Create(FSenders[K].SSRC, 24000, 192000);
  FStats.RTT[K]:=-1;
  FStats.Bitrate[K]:=FFeedback[K].Rate;
  FSenders[K].MaxBitrate:=FFeedback[K].Rate;
end;

procedure TWebRtcPeerConnection.BindSource(Kind: TMediaKind; SSRC: UInt32);
var
  C: TRtpReceiveConfig;
begin
  FRemote[Kind]:=SSRC;
  C:=TRtpReceiveConfig.CreateDefault;
  C.SSRC:=SSRC;
  C.LocalSSRC:=FLocal[Kind];
  C.PayloadType:=FBindings[Kind].PT;
  C.Track.Kind:=Kind;
  C.Track.Revision:=1;
  if Kind = mkAudio then
  begin
    C.Track.Codec:=mcOpus;
    C.Track.ClockRate:=48000;
    C.Track.Channels:=2;
    C.Track.Config:=OpusHead;
    if NOT FSource.Configure(C.Track) then
      raise EWebRtc.Create('Audio configuration rejected');
  end else
  begin
    C.Track.Codec:=mcH264;
    C.Track.ClockRate:=90000;
    // The receiver needs clock and codec before it can discover in-band SPS/PPS.
    // No video config is published until the first complete IDR.
  end;
  FTracks[Kind]:=C.Track;
  if Kind = mkVideo then
    FTracks[Kind].Config:=nil;
  FReceivers[Kind]:=TRtpReceiveSession.Create(C);
end;

procedure TWebRtcPeerConnection.InputPicture(var Data: TMediaAccessUnit);
var
  I: Integer;
  B, Config: TBytes;
  Part: TMediaRange;
  W: TRtmpByteWriter;
begin
  B:=Data.Payload.Bytes;
  for I:=0 to Data.Payload.PartCount - 1 do
  begin
    Part:=Data.Payload.Part(I);
    case B[Part.Offset] AND 31 of
      7:
        begin
          if (Part.Size < 4) OR (Part.Size > 65535) OR NOT Compatible(B, Part.Offset + 1) then
            raise EWebRtc.Create('Unsupported H.264 profile');
          FSPS:=Copy(B, Part.Offset, Part.Size);
        end;
      8:
        begin
          if Part.Size > 65535 then
            raise EWebRtc.Create('Oversize PPS');
          FPPS:=Copy(B, Part.Offset, Part.Size);
        end;
    end;
  end;
  if Data.Keyframe AND (Length(FSPS) > 0) AND (Length(FPPS) > 0) then
  begin
    W:=TRtmpByteWriter.Create;
    try
      W.WriteUInt8(1);
      W.WriteBytesRange(FSPS, 1, 3);
      W.WriteUInt8(255);
      W.WriteUInt8(225);
      W.WriteUInt16BE(Length(FSPS));
      W.WriteBytes(FSPS);
      W.WriteUInt8(1);
      W.WriteUInt16BE(Length(FPPS));
      W.WriteBytes(FPPS);
      Config:=W.ToBytes;
    finally
      W.Free;
    end;
    if (FTracks[mkVideo].Config = nil) OR NOT SameBytes(FTracks[mkVideo].Config.Bytes, Config) then
    begin
      Inc(FTracks[mkVideo].Revision);
      FTracks[mkVideo].Config:=MediaPayload(Config);
      if NOT FSource.Configure(FTracks[mkVideo]) then
        raise EWebRtc.Create('Video configuration rejected');
    end;
  end;
  Data.Track:=FTracks[mkVideo];
end;

procedure TWebRtcPeerConnection.Send(Kind: TMediaKind; const Wire: TBytes);
begin
  if NOT FPeer.Send(Kind, Wire) then
    raise EWebRtc.Create('Native track send failed');
  Inc(FStats.Sent);
  Inc(FStats.SentBytes, Length(Wire));
end;

procedure TWebRtcPeerConnection.Control(Kind: TMediaKind; const Wire: TBytes; NowMS, NTP: UInt64);
var
  M: TRtcpMessages;
  Resent: TRtpPayloads;
  I, J: Integer;
begin
  if NOT ParseRtcp(Wire, M) then
    Exit;
  FTimers[Kind].NotePacket(Length(Wire));
  Inc(FStats.Reports);
  for I:=0 to High(M) do
    for J:=0 to High(M[I].Reports) do
      if FFeedback[Kind] <> nil then
      begin
        if M[I].Reports[J].SSRC = FSenders[Kind].SSRC then
        begin
          FStats.HaveLossReport[Kind]:=True;
          FStats.FractionLost[Kind]:=M[I].Reports[J].FractionLost;
        end;
        FFeedback[Kind].Report(NowMS, (NTP SHR 16) AND $FFFFFFFF, M[I].Reports[J]);
        FSenders[Kind].MaxBitrate:=FFeedback[Kind].Rate;
        FStats.Bitrate[Kind]:=FFeedback[Kind].Rate;
        FStats.RTT[Kind]:=FFeedback[Kind].RTT;
      end;
  for I:=0 to High(M) do
  begin
    case M[I].Kind of
      rkPli: Inc(FStats.PlisReceived);
      rkNack: Inc(FStats.NacksReceived);
    end;
    case M[I].Kind of
      rkSenderReport:
        if FReceivers[Kind] <> nil then
          FReceivers[Kind].SenderReport(M[I], NowMS, NTP);
      rkBye:
        if M[I].SSRC = FRemote[Kind] then
          FEnded:=True;
      rkPli:
        if FBindings[Kind].Pli AND (FSenders[Kind] <> nil) AND
          FSenders[Kind].RequestKeyframe(M[I], NowMS * 1000) then
          FViewer.RequestKeyframe;
      rkNack:
        if FBindings[Kind].Nack AND (FSenders[Kind] <> nil) AND (NowMS - FLastNack[Kind] >= 10) then
        begin
          Resent:=FSenders[Kind].Retransmit(M[I], NowMS * 1000);
          if Length(Resent) > 0 then
            FLastNack[Kind]:=NowMS;
          for J:=0 to High(Resent) do
          begin
            if (J >= 2) OR NOT FFeedback[Kind].CanSend(NowMS) then
              Break;
            Send(Kind, Resent[J]);
            FFeedback[Kind].Sent(NowMS, Length(Resent[J]), True);
            Inc(FStats.Retransmitted);
          end;
        end;
    end;
  end;
end;

procedure TWebRtcPeerConnection.Input(Kind: TMediaKind; NowMS, NTP: UInt64);
var
  Wire: TBytes;
  P: TRtpPacket;
  I: Integer;
  D: TMediaAccessUnit;
  R: TRtpReceiveSession;
  M: TRtcpMessage;
begin
  for I:=1 to 128 do
  begin
    if NOT FPeer.Receive(Kind, Wire) then
      Break;
    Inc(FStats.Received);
    Inc(FStats.ReceivedBytes, Length(Wire));
    if Length(Wire) < 4 then
      Continue;
    if Wire[1] IN [192..223] then
      Control(Kind, Wire, NowMS, NTP)
    else if FSource <> nil then
    begin
      if FReceivers[Kind] = nil then
      begin
        if NOT TRtpPacket.TryParse(Wire, P, 2048, 256) OR (P.PayloadType <> FBindings[Kind].PT) then
          Continue;
        BindSource(Kind, P.SSRC);
      end;
      FReceivers[Kind].Push(Wire, NowMS);
    end;
  end;
  R:=FReceivers[Kind];
  if R = nil then
    Exit;
  while R.Read(NowMS, D) do
  begin
    if Kind = mkVideo then
      InputPicture(D);
    if (D.Track.Config <> nil) AND FSource.Publish(D) then
    begin
      Inc(FStats.Units);
      FStats.LastMediaMS:=NowMS;
    end;
  end;
  if FBindings[Kind].Nack AND (NowMS - FLastNack[Kind] >= 20) AND R.MissingRequest(NowMS, M) then
  begin
    Send(Kind, M.Encode);
    Inc(FStats.NacksSent);
    FLastNack[Kind]:=NowMS;
  end;
  if (Kind = mkVideo) AND FBindings[Kind].Pli AND (NowMS - FLastFeedback[Kind] >= 500) AND
    (R.NeedsKeyframe OR (FTracks[Kind].Config = nil) OR FSource.TakeKeyframeRequest) then
  begin
    M:=Default(TRtcpMessage);
    M.Kind:=rkPli;
    M.SSRC:=FLocal[Kind];
    M.MediaSSRC:=FRemote[Kind];
    Send(Kind, M.Encode);
    Inc(FStats.PlisSent);
    FLastFeedback[Kind]:=NowMS;
  end;
end;

procedure TWebRtcPeerConnection.Output(NowMS: UInt64);
var
  I: Integer;
  D: TMediaAccessUnit;
  K, TrackKind: TMediaKind;
  Wire: TBytes;
begin
  for I:=1 to 256 do
  begin
    for K:=Low(TMediaKind) to High(TMediaKind) do
      if (FSenders[K] <> nil) AND FSenders[K].Busy then
      begin
        if NOT FSenders[K].Read(NowMS * 1000, Wire) then
          Exit;
        if NOT FFeedback[K].CanSend(NowMS) then
        begin
          FStats.StopReason:=FFeedback[K].Reason;
          FEnded:=True;
          Exit;
        end;
        Send(K, Wire);
        FFeedback[K].Sent(NowMS, Length(Wire));
        FStats.LastMediaMS:=NowMS;
      end;
    if ((FSenders[mkAudio] <> nil) AND FSenders[mkAudio].Busy) OR
      ((FSenders[mkVideo] <> nil) AND FSenders[mkVideo].Busy) then
      Continue;
    if NOT FHasPending AND NOT FViewer.Read(FPending) then
      Break;
    FHasPending:=False;
    D:=FPending.Data;
    K:=D.Track.Kind;
    case FPending.Kind of
      meEnd, meTimeout:
        begin
          FEnded:=True;
          Exit;
        end;
      meGap: FAnchored:=False;
      meConfig: BindViewer(D.Track);
      meUnit:
        if FSenders[K] <> nil then
        begin
          if NOT FAnchored OR D.Discontinuity then
          begin
            for TrackKind:=Low(TMediaKind) to High(TMediaKind) do
              if FSenders[TrackKind] <> nil then
                FSenders[TrackKind].Anchor(D.PTSNS, NowMS * 1000);
            FAnchored:=True;
            D.Discontinuity:=False;
          end;
          if K = mkVideo then
          begin
            if NOT FFeedback[K].AllowVideo(NowMS, D.Payload.Size, D.Keyframe) then
            begin
              Inc(FStats.VideoSkipped);
              FStats.VideoSuspended:=FFeedback[K].HoldingVideo;
              if FFeedback[K].Reason <> srNone then
              begin
                FStats.StopReason:=FFeedback[K].Reason;
                FEnded:=True;
                Exit;
              end;
              FViewer.RequestKeyframe;
              Continue;
            end;
            FStats.VideoSuspended:=False;
          end;
          D.Track:=FTracks[K];
          if NOT FSenders[K].Queue(D, NowMS * 1000) then
            raise EWebRtc.Create('Failed to packetize access unit');
          Inc(FStats.Units);
        end;
    end;
  end;
end;

function TWebRtcPeerConnection.Pump(NowMS, NTP: UInt64): Boolean;
var
  K: TMediaKind;
  M: TRtcpMessage;
begin
  FStats.State:=FPeer.State;
  if FStats.State IN [wsClosed, wsFailed] then
    Exit(False);
  if FStats.State <> wsConnected then
    Exit(True);
  for K:=Low(TMediaKind) to High(TMediaKind) do
    if FBindings[K].Enabled then
      Input(K, NowMS, NTP);
  if FViewer <> nil then
    Output(NowMS);
  for K:=Low(TMediaKind) to High(TMediaKind) do
    if (FTimers[K] <> nil) AND FTimers[K].Due(NowMS) then
    begin
      if FReceivers[K] <> nil then
        M:=FReceivers[K].ReceiverReport(NowMS)
      else if FAnchored AND (FSenders[K] <> nil) then
        M:=FSenders[K].SenderReport(NowMS * 1000, NTP)
      else
        Continue;
      Send(K, FTimers[K].Emit(NowMS, M));
    end;
  Result:=NOT FEnded;
end;

end.
