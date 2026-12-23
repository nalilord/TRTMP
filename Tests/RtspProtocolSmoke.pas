program RtspProtocolSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  SysUtils, TRTMP.Core.Bytes, TRTMP.RTSP.Protocol;

procedure Check(OK: Boolean; const Msg: string);
begin
  if NOT OK then
    raise Exception.Create(Msg);
end;

procedure Reject(const Text: string);
var
  Parser: TRtspParser;
  M: TRtspMessage;
begin
  Parser:=TRtspParser.Create;
  try
    try
      Parser.Feed(RtmpStringToUtf8Bytes(Text));
      Parser.Read(M);
      Check(False, 'Malformed request accepted');
    except
      on ERtsp do
        Exit;
    end;
  finally
    Parser.Free;
  end;
end;

procedure Test;
const
  Request = 'OPTIONS * RTSP/1.0'#13#10;
  CR = #13#10;
var
  Parser: TRtspParser;
  M, Parsed: TRtspMessage;
  T: TRtspTransport;
  Wire, Frame, Reply: TBytes;
  I: Integer;
begin
  Parser:=TRtspParser.Create;
  try
    M:=TRtspMessage.Request('ANNOUNCE', 'rtsp://127.0.0.1/test', 9);
    M.Add('Content-Type', 'application/sdp');
    M.Body:='v=0' + CR + 's=test' + CR;
    Wire:=M.Encode;
    for I:=0 to High(Wire) do
    begin
      Parser.Feed(Copy(Wire, I, 1));
      Check(Parser.Read(Parsed) = (I = High(Wire)), 'Fragmentation');
    end;
    Check((Parsed.Method = 'ANNOUNCE') AND (Parsed.CSeq = 9) AND (Parsed.Body = M.Body), 'Body');
    Frame:=TRtspMessage.Frame(7, TBytes.Create(0, 36, 13, 10, 255)).Encode;
    M:=TRtspMessage.Response(200, 9, 'OK');
    M.Add('Session', 'abc;timeout=60');
    Reply:=M.Encode;
    SetLength(Wire, Length(Frame) + Length(Reply));
    Move(Frame[0], Wire[0], Length(Frame));
    Move(Reply[0], Wire[Length(Frame)], Length(Reply));
    Parser.Feed(Copy(Wire, 0, 3));
    Check(NOT Parser.Read(Parsed), 'Partial frame');
    Parser.Feed(Copy(Wire, 3, MaxInt));
    Check(Parser.Read(Parsed) AND (Parsed.Kind = rtInterleaved) AND (Parsed.Channel = 7) AND
      (Parsed.Data[4] = 255), 'Binary data');
    Check(Parser.Read(Parsed) AND (Parsed.Kind = rtResponse) AND (Parsed.Status = 200) AND
      (Parsed.Session = 'abc') AND NOT Parser.Read(M), 'Coalesced response');
    Reject(Request + CR);
    Reject(Request + 'CSeq: 1' + CR + 'Cseq: 2' + CR + CR);
    Reject(Request + 'CSeq: 1' + CR + 'Content-Length: -1' + CR + CR);
    Reject(Request + 'CSeq: 1' + CR + 'Content-Length: 65536' + CR + CR);
    Reject(Request + 'CSeq: 1' + CR + 'Transfer-Encoding: chunked' + CR + CR);
    Reject(StringOfChar('a', 16385));
    Check(TRtspTransport.Parse('RTP/AVP/TCP;unicast;interleaved=2-3;mode=record', T) AND
      T.RecordMode AND T.TCP AND (T.ClientRTP = 2), 'Interleaving');
    Check(TRtspTransport.Parse('RTP/AVP;unicast;client_port=4000-4001;server_port=5000-5001', T)
      AND (T.ServerRTCP = 5001), 'Ports');
    Check(NOT TRtspTransport.Parse('RTP/AVP;unicast;client_port=3-4;destination=192.0.2.1', T), 'Redirection');
    Check(NOT TRtspTransport.Parse('RTP/AVP/TCP;unicast;interleaved=1-1', T), 'Channel collision');
  finally
    Parser.Free;
  end;
end;

begin
  Test;
  WriteLn('RTSP protocol PASS');
end.
