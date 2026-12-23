program WebRtcProviderProbe;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  SysUtils, Classes, TRTMP.Core.Compat, TRTMP.Core.Media,
  TRTMP.WebRTC.Provider, TRTMP.WebRTC.Provider.LibDataChannel;

procedure Exchange(const Peer: IWebRtcPeer);
var
  Description: UTF8String;
  Stream: TFileStream;
  Started: UInt64;
begin
  Description:=UTF8String(Peer.LocalDescription(True, 5000));
  Stream:=TFileStream.Create('offer.tmp', fmCreate);
  try
    Stream.WriteBuffer(Description[1], Length(Description));
  finally
    Stream.Free;
  end;
  if NOT RenameFile('offer.tmp', 'offer.sdp') then
    raise Exception.Create('Cannot publish offer');
  Started:=RtmpGetTickCount64;
  while NOT FileExists('answer.sdp') do
  begin
    if RtmpGetTickCount64 - Started >= 15000 then
      raise Exception.Create('Timeout waiting for browser answer');
    Sleep(10);
  end;
  Stream:=TFileStream.Create('answer.sdp', fmOpenRead);
  try
    if (Stream.Size <= 0) OR (Stream.Size > 65535) then
      raise Exception.Create('Invalid answer size');
    SetLength(Description, Stream.Size);
    Stream.ReadBuffer(Description[1], Stream.Size);
  finally
    Stream.Free;
  end;
  Peer.SetRemote(string(Description), False);
end;

procedure Echo(const Peer: IWebRtcPeer);
var
  Started: UInt64;
  CountA, CountV, Reports: Integer;
  Consent, Duplicates: Boolean;
  Seen: array[TMediaKind, 0..65535] of Boolean;
  Elapsed: UInt64;

  procedure Poll(Kind: TMediaKind; PT, SSRC: Integer; var Count: Integer);
  var
    Packet: TBytes;
    N: Integer;
  begin
    if NOT Peer.Receive(Kind, Packet) then
      Exit;
    N:=Length(Packet);
    if (N < 8) OR (Packet[0] SHR 6 <> 2) then
      Exit;
    if (Packet[1] >= 192) AND (Packet[1] <= 223) then
    begin
      Inc(Reports);
      Exit;
    end;
    if (N < 12) OR ((Packet[1] AND 127) <> PT) then
      Exit;
    if Duplicates then
    begin
      if Seen[Kind, Packet[2] * 256 + Packet[3]] then
        raise Exception.Create('Duplicate delivered to RTP consumer');
      Seen[Kind, Packet[2] * 256 + Packet[3]]:=True;
    end;
    // The test offer advertises no header extensions or CSRCs.
    if (Packet[0] AND $1F) <> 0 then
      raise Exception.Create('Unexpected RTP header');
    FillChar(Packet[8], 3, 0);
    Packet[11]:=SSRC;
    if NOT Peer.Send(Kind, Packet) then
      raise Exception.Create('Send failed');
    Inc(Count);
  end;

begin
  Duplicates:=GetEnvironmentVariable('TRTMP_TEST_DUPLICATES') = '1';
  FillChar(Seen, SizeOf(Seen), 0);
  Consent:=GetEnvironmentVariable('TRTMP_TEST_CONSENT') = '1';
  CountA:=0;
  CountV:=0;
  Reports:=0;
  Started:=RtmpGetTickCount64;
  repeat
    Elapsed:=RtmpGetTickCount64 - Started;
    if Consent AND (Peer.State IN [wsDisconnected, wsFailed, wsClosed]) then
      Break;
    Poll(mkAudio, 111, 101, CountA);
    Poll(mkVideo, 96, 102, CountV);
    Sleep(1);
  until (Elapsed >= 42000) OR (NOT Consent AND (Elapsed >= 6000));
  if Consent then
  begin
    WriteLn('Consent test elapsed ms=', Elapsed, ' state=', Ord(Peer.State), ' audio=', CountA);
    if (Elapsed < 28000) OR (Elapsed > 38000) OR (CountA < 1000) OR
      NOT (Peer.State IN [wsDisconnected, wsFailed, wsClosed]) then
      raise Exception.Create('Unexpected consent expiry');
  end;
  WriteLn('Opus=', CountA, ' H264=', CountV, ' RTCP=', Reports);
  if (CountA < 10) OR (CountV < 10) OR (Reports = 0) then
    raise Exception.Create('Insufficient inbound RTP');
end;

procedure Probe(const Provider: IWebRtcProvider; Cancel: Boolean);
const
  AudioSDP: string = 'audio 9 UDP/TLS/RTP/SAVPF 111'#13#10 +
    'a=mid:0'#13#10'a=sendrecv'#13#10'a=rtpmap:111 opus/48000/2'#13#10'a=ssrc:101 cname:probe'#13#10;
  VideoSDP: string = 'video 9 UDP/TLS/RTP/SAVPF 96'#13#10 +
    'a=mid:1'#13#10'a=sendrecv'#13#10'a=rtpmap:96 H264/90000'#13#10 +
    'a=fmtp:96 packetization-mode=1;profile-level-id=42e01f;level-asymmetry-allowed=1'#13#10 +
    'a=rtcp-fb:96 nack pli'#13#10'a=ssrc:102 cname:probe'#13#10;
var
  Peer: IWebRtcPeer;
begin
  Peer:=Provider.CreatePeer(nil, False);
  try
    Peer.AddTrack(mkAudio, AudioSDP);
    Peer.AddTrack(mkVideo, VideoSDP);
    if Cancel then
    begin
      try
        Peer.LocalDescription(True, 0);
      except
        on E: EWebRtc do
          if E.Message <> 'ICE gathering failed' then
            raise;
      end;
    end else
    begin
      Exchange(Peer);
      Echo(Peer);
    end;
  finally
    Peer.Close;
  end;
end;

procedure Run;
var
  Provider: IWebRtcProvider;
  I: Integer;
begin
  RtmpMaskFloatingPointExceptions;
  Provider:=LoadDataChannel(ParamStr(1));
  for I:=1 to 10 do
    Probe(Provider, True);
  Probe(Provider, False);
end;

begin
  try
    Run;
  except
    on E: Exception do
    begin
      WriteLn(E.Message);
      ExitCode:=1;
    end;
  end;
end.
