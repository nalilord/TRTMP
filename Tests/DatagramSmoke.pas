program DatagramSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  SysUtils, Classes, TRTMP.Core.Compat, TRTMP.Transport,
  TRTMP.Transport.Datagram, TRTMP.Transport.Datagram.Native, TRTMP.Transport.Datagram.Memory,
  TRTMP.RTP.Datagram, TRTMP.RTP.SDP, TRTMP.Core.Media;

type
  TPolicy = class(TInterfacedObject, IRtpDestinationPolicy)
    function Allow(const Destination: TDatagramEndpoint; Control: Boolean): Boolean;
  end;

  TReader = class(TThread)
    Socket: IDatagramSocket;
    Status: TDatagramStatus;
    procedure Execute; override;
  end;

function TPolicy.Allow(const Destination: TDatagramEndpoint; Control: Boolean): Boolean;
begin
  Result:=(Destination.Address = '127.0.0.1') OR (Destination.Address = '::1') OR
    (Destination.Address = 'memory');
end;

procedure TReader.Execute;
var
  Source: TDatagramEndpoint;
  Data: TBytes;
begin
  Status:=Socket.ReceiveFrom(Source, Data, 1024, 5000);
end;

procedure Check(OK: Boolean; const Msg: string);
begin
  if NOT OK then
    raise Exception.Create(Msg);
end;

procedure Pair(const Factory: IDatagramFactory; const Address: string; Mux: Boolean);
var
  A, B: TRtpDatagram;
  Other: IDatagramSocket;
  Local: TRtpEndpoints;
  Data: TBytes;
  Control: Boolean;
begin
  Local:=TRtpEndpoints.Create(Address, 0, 0, Mux);
  A:=TRtpDatagram.Create(Factory, Local);
  B:=nil;
  try
    B:=TRtpDatagram.Create(Factory, Local);
    A.SetRemote(B.Local, TPolicy.Create);
    B.SetRemote(A.Local, nil);
    Data:=TBytes.Create(128, 96, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1);
    try
      B.Send(Data, False);
      Check(False, 'Missing destination policy');
    except
      on ERtmpTransportError do
        Check(NOT A.Read(Data, Control), 'Denied output');
    end;
    Other:=Factory.Bind(TDatagramEndpoint.Create(Address, 0));
    Data:=TBytes.Create(128, 96, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1);
    Other.SendTo(B.Local.Media, Data);
    Sleep(5);
    Check(NOT B.Read(Data, Control) AND (B.Rejected = 1), 'Source filtering');
    A.Send(TBytes.Create(128, 96, 0, 2, 0, 0, 0, 0, 0, 0, 0, 1), False);
    Sleep(5);
    Check(B.Read(Data, Control) AND NOT Control AND (Data[3] = 2), 'RTP input');
    A.Send(TBytes.Create(128, 201, 0, 1, 0, 0, 0, 1), True);
    Sleep(5);
    Check(B.Read(Data, Control) AND Control AND (Data[1] = 201), 'RTCP input');
    if NOT Mux then
    begin
      Local.Media:=Other.LocalEndpoint;
      Other.Close;
      Local.Control:=B.Local.Control;
      try
        TRtpDatagram.Create(Factory, Local).Free;
        Check(False, 'Port collision');
      except
        on ERtmpTransportError do
          Other:=Factory.Bind(Local.Media);
      end;
    end;
  finally
    B.Free;
    A.Free;
  end;
end;

procedure Run(const Factory: IDatagramFactory; const Address: string);
var
  A, B: IDatagramSocket;
  Source, Local: TDatagramEndpoint;
  Data: TBytes;
  Reader: TReader;
  Started: UInt64;
begin
  Local:=TDatagramEndpoint.Create(Address, 0);
  A:=Factory.Bind(Local);
  B:=Factory.Bind(Local);
  Check(A.LocalEndpoint.Port <> B.LocalEndpoint.Port, 'Ports');
  try
    Factory.Bind(A.LocalEndpoint);
    Check(False, 'Expected port conflict');
  except
    on ERtmpTransportError do
      Check(A.LocalEndpoint.Port <> 0, 'Unbound port');
  end;
  Check(B.ReceiveFrom(Source, Data, 512, 10) = dsTimeout, 'Timeout');
  A.SendTo(B.LocalEndpoint, TBytes.Create(1, 2, 3, 4));
  A.SendTo(B.LocalEndpoint, TBytes.Create(5, 6));
  Check((B.ReceiveFrom(Source, Data, 1, 250) = dsTruncated) AND (Length(Data) = 0), 'Truncate');
  Check((B.ReceiveFrom(Source, Data, 2, 250) = dsReceived) AND (Length(Data) = 2) AND
    (Data[0] = 5) AND (Data[1] = 6) AND (Source.Address = Address) AND
    (Source.Port = A.LocalEndpoint.Port), 'Datagram boundary');
  A.SendTo(B.LocalEndpoint, nil);
  Check((B.ReceiveFrom(Source, Data, 1, 250) = dsReceived) AND (Data = nil), 'Empty packet');
  Reader:=TReader.Create(True);
  try
    Reader.Socket:=B;
    Reader.Start;
    Sleep(30);
    Started:=RtmpGetTickCount64;
    B.Interrupt;
    Reader.WaitFor;
    Check((Reader.Status = dsInterrupted) AND (RtmpGetTickCount64 - Started < 500), 'Cancellation');
  finally
    Reader.Free;
  end;
  B.Close;
  B.Close;
  Check(B.ReceiveFrom(Source, Data, 1, 0) = dsClosed, 'Close');
  B:=Factory.Bind(B.LocalEndpoint);
  Pair(Factory, Address, True);
  Pair(Factory, Address, False);
  WriteLn(Address, ' datagram PASS');
end;

procedure Descriptions;
const
  Audio = 'v=0'#13#10'o=- 0 0 IN IP4 127.0.0.1'#13#10's=No Name'#13#10 +
    'c=IN IP4 127.0.0.1'#13#10't=0 0'#13#10'm=audio 19868 RTP/AVP 97'#13#10 +
    'a=rtpmap:97 MPEG4-GENERIC/44100/1'#13#10 +
    'a=fmtp:97 profile-level-id=1;mode=AAC-hbr;sizelength=13;indexlength=3;indexdeltalength=3; config=120856E500'#13#10;
  Video = 'm=video 19870 RTP/AVP 96'#13#10'c=IN IP6 ::1'#13#10 +
    'a=rtpmap:96 H264/90000'#13#10'a=fmtp:96 packetization-mode=1'#13#10'a=rtcp-mux'#13#10;
var
  Tracks, Other: TRtpDescriptions;
  SDP: string;
begin
  Check(ParseRtpSDP(Audio + Video, Tracks) AND (Length(Tracks) = 2), 'FFmpeg SDP');
  Check((Tracks[0].Track.Codec = mcAAC) AND (Tracks[0].Endpoints.Control.Port = 19869) AND
    (Tracks[1].Track.Codec = mcH264) AND Tracks[1].Endpoints.Mux, 'SDP mapping');
  SDP:=WriteRtpSDP(Tracks);
  Check(ParseRtpSDP(SDP, Other) AND (Other[1].Endpoints.Media.Address = '::1'), 'SDP round trip');
  Check(NOT ParseRtpSDP(Audio + Video + Video, Other), 'Too many tracks');
  Check(NOT ParseRtpSDP(StringReplace(Audio, 'AVP', 'SAVP', []), Other), 'Unsupported profile');
  Check(NOT ParseRtpSDP(StringReplace(Audio, 'AVP 97', 'AVP 97 98', []), Other), 'Ambiguous payload');
  Check(NOT ParseRtpSDP(StringReplace(Audio, 'length=13', 'length=12', []), Other), 'Invalid AU framing');
  Check(NOT ParseRtpSDP(StringReplace(Audio, '127.0.0.1', '999.0.0.1', [rfReplaceAll]), Other), 'Bad address');
  Check(NOT ParseRtpSDP(Audio + 'a=rtpmap:97 opus/48000/2'#13#10, Other), 'Duplicate mapping');
  SDP:='v=0'#13#10'c=IN IP4 127.0.0.1'#13#10'm=audio 0 RTP/AVP 111'#13#10 +
    'a=rtpmap:111 opus/48000/2'#13#10'a=control:trackID=0'#13#10;
  Check(NOT ParseRtpSDP(SDP, Other) AND ParseRtpSDP(SDP, Tracks, True) AND
    (Tracks[0].Control = 'trackID=0') AND (Tracks[0].Track.Codec = mcOpus), 'RTSP control');
end;

procedure Test;
var
  Factory: IDatagramFactory;
begin
  Descriptions;
  Factory:=TMemoryDatagramFactory.Create;
  Run(Factory, 'memory');
  Factory:=TNativeDatagramFactory.Create;
  Run(Factory, '127.0.0.1');
  Run(Factory, '::1');
end;

begin
  Test;
end.
