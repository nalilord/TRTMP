unit TRTMP.RTSP.Protocol;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils;

type
  ERtsp = class(Exception);
  TRtspKind = (rtRequest, rtResponse, rtInterleaved);
  TRtspField = record
    Name, Value: string;
  end;

  TRtspMessage = record
    Kind: TRtspKind;
    Method, URI, Reason, Body: string;
    Status, CSeq, Channel: Integer;
    Data: TBytes;
    Fields: array of TRtspField;
    procedure Add(const Name, Value: string);
    function Header(const Name: string): string;
    function Session: string;
    function Encode: TBytes;
    class function Request(const Method, URI: string; Sequence: Integer): TRtspMessage; static;
    class function Response(Code, Sequence: Integer; const Reason: string): TRtspMessage; static;
    class function Frame(Channel: Integer; const Data: TBytes): TRtspMessage; static;
  end;

  TRtspParser = class
  private
    FBuffer: TBytes;
    FStart, FEnd, FScan, FBody, FLength: Integer;
    FPending: TRtspMessage;
    procedure ParseHeader;
    procedure Advance(Count: Integer);
  public
    procedure Feed(const Data: TBytes);
    function Read(out Message: TRtspMessage): Boolean;
  end;

  TRtspTransport = record
    TCP, RecordMode: Boolean;
    ClientRTP, ClientRTCP, ServerRTP, ServerRTCP: Integer;
    class function Parse(const Value: string; out Transport: TRtspTransport): Boolean; static;
    function Encode: string;
  end;

function RtspNumber(const S: string; Max: Integer): Integer;
function RtspTake(var S: string; Delimiter: Char): string;

implementation

uses
  TRTMP.Core.Bytes;

const
  MaxHeader = 16384;
  MaxBody = 65535;
  MaxBuffered = 131072;

function RtspNumber(const S: string; Max: Integer): Integer;
var
  I: Integer;
  Value: Int64;
begin
  Result:=-1;
  if (Length(S) = 0) OR (Length(S) > 10) then
    Exit;
  Value:=0;
  for I:=1 to Length(S) do
  begin
    if NOT CharInSet(S[I], ['0'..'9']) then
      Exit;
    Value:=Value * 10 + Ord(S[I]) - 48;
    if Value > Max then
      Exit;
  end;
  Result:=Integer(Value);
end;

function RtspTake(var S: string; Delimiter: Char): string;
var
  P: Integer;
begin
  P:=Pos(Delimiter, S);
  if P = 0 then
    P:=Length(S) + 1;
  Result:=Trim(Copy(S, 1, P - 1));
  Delete(S, 1, P);
  S:=TrimLeft(S);
end;

procedure Require(OK: Boolean);
begin
  if NOT OK then
    raise ERtsp.Create('Invalid or oversized RTSP message');
end;

function Clean(const S: string; Spaces: Boolean): Boolean;
var
  I: Integer;
begin
  Result:=False;
  if (Length(S) = 0) OR (Length(S) > 4096) then
    Exit;
  for I:=1 to Length(S) do
    if (Ord(S[I]) < 33 - Ord(Spaces)) OR (Ord(S[I]) > 126) then
      Exit;
  Result:=True;
end;

class function TRtspMessage.Request(const Method, URI: string; Sequence: Integer): TRtspMessage;
begin
  Result:=Default(TRtspMessage);
  Result.Kind:=rtRequest;
  Result.Method:=Method;
  Result.URI:=URI;
  Result.CSeq:=Sequence;
end;

class function TRtspMessage.Response(Code, Sequence: Integer; const Reason: string): TRtspMessage;
begin
  Result:=Default(TRtspMessage);
  Result.Kind:=rtResponse;
  Result.Status:=Code;
  Result.Reason:=Reason;
  Result.CSeq:=Sequence;
end;

class function TRtspMessage.Frame(Channel: Integer; const Data: TBytes): TRtspMessage;
begin
  Result:=Default(TRtspMessage);
  Result.Kind:=rtInterleaved;
  Result.Channel:=Channel;
  Result.Data:=Data;
end;

procedure TRtspMessage.Add(const Name, Value: string);
var
  N: Integer;
begin
  N:=Length(Fields);
  Require((N < 64) AND Clean(Name, False) AND (Pos(':', Name) = 0) AND
    Clean(Value, True) AND (Header(Name) = '') AND NOT SameText(Name, 'CSeq') AND
    NOT SameText(Name, 'Content-Length') AND NOT SameText(Name, 'Transfer-Encoding'));
  SetLength(Fields, N + 1);
  Fields[N].Name:=Name;
  Fields[N].Value:=Value;
end;

function TRtspMessage.Header(const Name: string): string;
var
  I: Integer;
begin
  for I:=0 to High(Fields) do
    if SameText(Fields[I].Name, Name) then
      Exit(Fields[I].Value);
  Result:='';
end;

function TRtspMessage.Session: string;
var
  S: string;
begin
  S:=Header('Session');
  Result:=RtspTake(S, ';');
end;

function TRtspMessage.Encode: TBytes;
var
  I, Size: Integer;
  Head: string;
begin
  Result:=nil;
  if Kind = rtInterleaved then
  begin
    Size:=Length(Data);
    Require((Channel >= 0) AND (Channel <= 255) AND (Size > 0) AND (Size <= 65535));
    SetLength(Result, Size + 4);
    Result[0]:=36;
    Result[1]:=Channel;
    Result[2]:=Size SHR 8;
    Result[3]:=Size AND 255;
    Move(Data[0], Result[4], Size);
    Exit;
  end;
  Require(CSeq >= 0);
  if Kind = rtRequest then
  begin
    Require(Clean(Method, False) AND (Length(Method) <= 32) AND Clean(URI, False));
    Head:=Method + ' ' + URI + ' RTSP/1.0';
  end else
  begin
    Require((Status >= 100) AND (Status <= 599) AND Clean(Reason, True));
    Head:='RTSP/1.0 ' + IntToStr(Status) + ' ' + Reason;
  end;
  Require(Length(Head) <= 2048);
  Head:=Head + #13#10'CSeq: ' + IntToStr(CSeq) + #13#10;
  for I:=0 to High(Fields) do
  begin
    Require(Clean(Fields[I].Name, False) AND Clean(Fields[I].Value, True));
    Head:=Head + Fields[I].Name + ': ' + Fields[I].Value + #13#10;
  end;
  Size:=Length(RtmpStringToUtf8Bytes(Body));
  Require(Size <= MaxBody);
  if Size > 0 then
    Head:=Head + 'Content-Length: ' + IntToStr(Size) + #13#10;
  Require(Length(Head) + 2 <= MaxHeader);
  Result:=RtmpStringToUtf8Bytes(Head + #13#10 + Body);
end;

procedure TRtspParser.Feed(const Data: TBytes);
var
  N: Integer;
begin
  N:=Length(Data);
  if N = 0 then
    Exit;
  Require(N <= MaxBuffered - (FEnd - FStart));
  if FBuffer = nil then
    SetLength(FBuffer, MaxBuffered);
  if FEnd + N > MaxBuffered then
  begin
    Move(FBuffer[FStart], FBuffer[0], FEnd - FStart);
    Dec(FEnd, FStart);
    Dec(FScan, FStart);
    FStart:=0;
  end;
  Move(Data[0], FBuffer[FEnd], N);
  Inc(FEnd, N);
end;

procedure TRtspParser.Advance(Count: Integer);
begin
  Inc(FStart, Count);
  if FStart = FEnd then
  begin
    FStart:=0;
    FEnd:=0;
  end;
  FScan:=FStart;
  FBody:=0;
  FPending:=Default(TRtspMessage);
end;

procedure TRtspParser.ParseHeader;
var
  S, L, K, V: string;
  P, I: Integer;
  HaveLength: Boolean;
begin
  S:=RtmpUtf8BytesToString(Copy(FBuffer, FStart, FBody - 2));
  I:=0;
  FLength:=0;
  HaveLength:=False;
  FPending.CSeq:=-1;
  while S <> '' do
  begin
    P:=Pos(#13#10, S);
    Require((P > 1) AND (P <= 4097));
    L:=Copy(S, 1, P - 1);
    Delete(S, 1, P + 1);
    Require(Clean(L, True));
    if I = 0 then
    begin
      Require(Length(L) <= 2048);
      K:=RtspTake(L, ' ');
      if K = 'RTSP/1.0' then
      begin
        FPending.Kind:=rtResponse;
        FPending.Status:=RtspNumber(RtspTake(L, ' '), 599);
        Require((FPending.Status >= 100) AND (L <> ''));
        FPending.Reason:=L;
      end else
      begin
        FPending.Method:=K;
        FPending.URI:=RtspTake(L, ' ');
        Require((L = 'RTSP/1.0') AND (Length(K) <= 32) AND (K <> '') AND (FPending.URI <> ''));
      end;
    end else
    begin
      P:=Pos(':', L);
      Require((P > 1) AND (I <= 64));
      K:=Copy(L, 1, P - 1);
      V:=Trim(Copy(L, P + 1, MaxInt));
      Require(Clean(K, False));
      if SameText(K, 'CSeq') then
      begin
        Require(FPending.CSeq < 0);
        FPending.CSeq:=RtspNumber(V, MaxInt);
        Require(FPending.CSeq >= 0);
      end else if SameText(K, 'Content-Length') then
      begin
        Require(NOT HaveLength);
        HaveLength:=True;
        FLength:=RtspNumber(V, MaxBody);
        Require(FLength >= 0);
      end else
        FPending.Add(K, V);
    end;
    Inc(I);
  end;
  Require(FPending.CSeq >= 0);
end;

function TRtspParser.Read(out Message: TRtspMessage): Boolean;
var
  N: Integer;
begin
  Message:=Default(TRtspMessage);
  Result:=False;
  if FStart = FEnd then
    Exit;
  if FBuffer[FStart] = 36 then
  begin
    if FEnd - FStart < 4 then
      Exit;
    N:=Integer(FBuffer[FStart + 2]) * 256 + FBuffer[FStart + 3];
    Require(N > 0);
    if FEnd - FStart < N + 4 then
      Exit;
    Message:=TRtspMessage.Frame(FBuffer[FStart + 1], Copy(FBuffer, FStart + 4, N));
    Advance(N + 4);
    Exit(True);
  end;
  if FBody = 0 then
  begin
    while FScan + 3 < FEnd do
    begin
      Require(FScan + 4 - FStart <= MaxHeader);
      if (FBuffer[FScan] = 13) AND (FBuffer[FScan + 1] = 10) AND
        (FBuffer[FScan + 2] = 13) AND (FBuffer[FScan + 3] = 10) then
      begin
        FBody:=FScan + 4 - FStart;
        ParseHeader;
        Break;
      end;
      Inc(FScan);
    end;
  end;
  if (FBody = 0) OR (FEnd - FStart < FBody + FLength) then
    Exit;
  Message:=FPending;
  Message.Body:=RtmpUtf8BytesToString(Copy(FBuffer, FStart + FBody, FLength));
  Advance(FBody + FLength);
  Result:=True;
end;

function Pair(S: string; Low, High: Integer; out A, B: Integer): Boolean;
begin
  A:=RtspNumber(RtspTake(S, '-'), High);
  B:=RtspNumber(S, High);
  Result:=(A >= Low) AND (B >= Low) AND (A <> B);
end;

class function TRtspTransport.Parse(const Value: string; out Transport: TRtspTransport): Boolean;
var
  S, K, V: string;
  Unicast, HasPair, HasMode: Boolean;
begin
  Result:=False;
  Transport:=Default(TRtspTransport);
  if (Length(Value) > 1024) OR (Pos(',', Value) > 0) then
    Exit;
  S:=LowerCase(Value);
  K:=RtspTake(S, ';');
  Transport.TCP:=K = 'rtp/avp/tcp';
  if NOT Transport.TCP AND (K <> 'rtp/avp') AND (K <> 'rtp/avp/udp') then
    Exit;
  Unicast:=False;
  HasPair:=False;
  HasMode:=False;
  while S <> '' do
  begin
    V:=RtspTake(S, ';');
    K:=RtspTake(V, '=');
    if (K = 'unicast') AND (V = '') then
      Unicast:=True
    else if (K = 'mode') AND NOT HasMode then
    begin
      HasMode:=True;
      Transport.RecordMode:=(V = 'record') OR (V = '"record"');
      if NOT Transport.RecordMode AND (V <> 'play') AND (V <> '"play"') then
        Exit;
    end else if (K = 'interleaved') AND Transport.TCP AND NOT HasPair then
      HasPair:=Pair(V, 0, 255, Transport.ClientRTP, Transport.ClientRTCP)
    else if (K = 'client_port') AND NOT Transport.TCP AND NOT HasPair then
      HasPair:=Pair(V, 1, 65535, Transport.ClientRTP, Transport.ClientRTCP)
    else if (K = 'server_port') AND NOT Transport.TCP AND (Transport.ServerRTP = 0) then
    begin
      if NOT Pair(V, 1, 65535, Transport.ServerRTP, Transport.ServerRTCP) then
        Exit;
    end else if (K <> 'ssrc') AND (K <> 'source') then
      Exit;
  end;
  Result:=Unicast AND HasPair;
end;

function TRtspTransport.Encode: string;
var
  T: TRtspTransport;
begin
  if TCP then
    Result:='RTP/AVP/TCP;unicast;interleaved='
  else
    Result:='RTP/AVP;unicast;client_port=';
  Result:=Result + IntToStr(ClientRTP) + '-' + IntToStr(ClientRTCP);
  if NOT TCP AND (ServerRTP <> 0) then
    Result:=Result + ';server_port=' + IntToStr(ServerRTP) + '-' + IntToStr(ServerRTCP);
  if RecordMode then
    Result:=Result + ';mode=record';
  if NOT Parse(Result, T) then
    raise ERtsp.Create('Invalid RTSP transport');
end;

end.
