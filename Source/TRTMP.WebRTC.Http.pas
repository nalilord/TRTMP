unit TRTMP.WebRTC.Http;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  TRTMP.Transport, TRTMP.WebRTC.Clients;

type
  TWebRtcHttpClient = class(TInterfacedObject, IWebRtcHttpClient)
  private
    FCancellation: IRtmpConnectCancellation;
  public
    constructor Create(const Cancellation: IRtmpConnectCancellation = nil);
    function Exchange(const Method, URL, Bearer, ContentType, Body, IfMatch: string;
      TimeoutMS: Cardinal): TWebRtcReply;
  end;

implementation

uses
  SysUtils, TRTMP.Core.Bytes, TRTMP.Core.Compat, TRTMP.Transport.Control, TRTMP.WebRTC.Provider, TRTMP.WebRTC.Ice;

constructor TWebRtcHttpClient.Create(const Cancellation: IRtmpConnectCancellation);
begin
  inherited Create;
  FCancellation:=Cancellation;
end;

function Number(const Text: string; Base: Integer): Integer;
var
  I, Digit: Integer;
begin
  if Text = '' then
    raise EWebRtc.Create('Missing HTTP number');
  Result:=0;
  for I:=1 to Length(Text) do
  begin
    Digit:=Pos(UpCase(Text[I]), '0123456789ABCDEF') - 1;
    if (Digit < 0) OR (Digit >= Base) OR (Result * Base + Digit > 65535) then
      raise EWebRtc.Create('Invalid or oversized HTTP number');
    Result:=Result * Base + Digit;
  end;
end;

function TWebRtcHttpClient.Exchange(const Method, URL, Bearer, ContentType, Body, IfMatch: string;
  TimeoutMS: Cardinal): TWebRtcReply;
var
  Started: UInt64;
  Socket: IRtmpConnection;
  Endpoint: TRtmpSocketEndpoint;
  Root, Host, Authority, Path, Header, Line, Key, Value: string;
  Port, P, I, N, ContentLength, Count, Index, Limit, Budget: Integer;
  Secure, Chunked: Boolean;
  Buffer: array[0..4095] of Byte;
  Wire, Payload: TBytes;

  function Remaining: Integer;
  var
    Elapsed: UInt64;
  begin
    Elapsed:=RtmpGetTickCount64 - Started;
    if Elapsed >= TimeoutMS then
      raise EWebRtc.Create('HTTP deadline exceeded');
    Result:=Integer(TimeoutMS) - Integer(Elapsed);
  end;

  function Next: Byte;
  begin
    if Index = Limit then
    begin
      repeat
        Limit:=Socket.Receive(Buffer[0], SizeOf(Buffer), ControlWait(Remaining, FCancellation));
        if (Limit < 0) OR ((Limit = 0) AND ((FCancellation = nil) OR NOT Socket.Connected)) then
          raise EWebRtc.Create('Incomplete HTTP response');
      until Limit > 0;
      Index:=0;
    end;
    Result:=Buffer[Index];
    Inc(Index);
  end;

  function ReadLine: string;
  var
    B: Byte;
  begin
    Result:='';
    repeat
      Dec(Budget);
      if Budget < 0 then
        raise EWebRtc.Create('HTTP headers too large');
      B:=Next;
      if B = 13 then
      begin
        if Next <> 10 then
          raise EWebRtc.Create('Invalid HTTP line ending');
        Exit;
      end;
      if (B < 32) AND (B <> 9) then
        raise EWebRtc.Create('Invalid HTTP header');
      Result:=Result + Char(B);
    until False;
  end;

  procedure ReadBytes(Size: Integer);
  var
    J: Integer;
  begin
    if Count + Size > 65535 then
      raise EWebRtc.Create('HTTP body too large');
    for J:=1 to Size do
    begin
      Payload[Count]:=Next;
      Inc(Count);
    end;
  end;

begin
  Result:=Default(TWebRtcReply);
  Started:=RtmpGetTickCount64;
  if (TimeoutMS > Cardinal(High(Integer))) OR ((Method <> 'POST') AND (Method <> 'PATCH') AND
    (Method <> 'DELETE')) OR ((ContentType <> '') AND (ContentType <> 'application/sdp') AND
    (ContentType <> IceFragmentType)) OR (Length(IfMatch) > 4096) OR
    (Length(Bearer) > 4096) then
    raise EWebRtc.Create('Invalid HTTP parameters');
  for I:=1 to Length(Bearer) do
    if (Ord(Bearer[I]) < 33) OR (Ord(Bearer[I]) > 126) then
      raise EWebRtc.Create('Invalid bearer');
  Root:=WebRtcOrigin(URL);
  Secure:=Copy(Root, 1, 6) = 'https:';
  Authority:=Copy(Root, Pos('://', Root) + 3, MaxInt);
  Path:=Copy(URL, Length(Root) + 1, MaxInt);
  if Copy(Path, 1, 1) <> '/' then
    Path:='/' + Path;
  Host:=Authority;
  if Secure then
    Port:=443
  else
    Port:=80;
  P:=Pos(':', Host);
  if P > 0 then
  begin
    Port:=Number(Copy(Host, P + 1, MaxInt), 10);
    SetLength(Host, P - 1);
  end;
  Payload:=RtmpStringToUtf8Bytes(Body);
  if Length(Payload) > 65535 then
    raise EWebRtc.Create('HTTP request too large');
  Header:=Method + ' ' + Path + ' HTTP/1.1'#13#10'Host: ' + Authority + #13#10 +
    'Connection: close'#13#10'Content-Length: ' + IntToStr(Length(Payload)) + #13#10;
  if Bearer <> '' then
    Header:=Header + 'Authorization: Bearer ' + Bearer + #13#10;
  if ContentType <> '' then
    Header:=Header + 'Content-Type: ' + ContentType + #13#10;
  for I:=1 to Length(IfMatch) do
    if (Ord(IfMatch[I]) < 33) OR (Ord(IfMatch[I]) > 126) then
      raise EWebRtc.Create('Invalid ICE tag');
  if IfMatch <> '' then
    Header:=Header + 'If-Match: ' + IfMatch + #13#10;
  Wire:=RtmpStringToUtf8Bytes(Header + #13#10 + Body);
  Endpoint:=TRtmpSocketEndpoint.Create(Host, Port);
  Socket:=ConnectControl(ControlFactory, Endpoint, Secure, '', Remaining, FCancellation);
  try
    I:=0;
    while I < Length(Wire) do
    begin
      ControlWait(Remaining, FCancellation);
      N:=Socket.Send(Wire[I], Length(Wire) - I, Remaining);
      if N <= 0 then
        raise EWebRtc.Create('Failed HTTP write');
      Inc(I, N);
    end;
    Index:=0;
    Limit:=0;
    Budget:=16384;
    Line:=ReadLine;
    if (Copy(Line, 1, 9) <> 'HTTP/1.1 ') AND (Copy(Line, 1, 9) <> 'HTTP/1.0 ') then
      raise EWebRtc.Create('Invalid HTTP status line');
    Result.Status:=Number(Copy(Line, 10, 3), 10);
    ContentLength:=-1;
    Chunked:=False;
    repeat
      Line:=ReadLine;
      if Line = '' then
        Break;
      P:=Pos(':', Line);
      if P < 2 then
        raise EWebRtc.Create('Invalid HTTP field');
      Key:=LowerCase(Copy(Line, 1, P - 1));
      Value:=Trim(Copy(Line, P + 1, MaxInt));
      if Key = 'location' then
      begin
        if Result.Location <> '' then
          raise EWebRtc.Create('Duplicate Location');
        Result.Location:=Value;
      end else if Key = 'etag' then
        Result.ETag:=Value
      else if Key = 'content-type' then
        Result.ContentType:=Trim(Copy(Value, 1, Pos(';', Value + ';') - 1))
      else if Key = 'content-length' then
      begin
        if ContentLength >= 0 then
          raise EWebRtc.Create('Duplicate Content-Length');
        ContentLength:=Number(Value, 10);
      end else if Key = 'transfer-encoding' then
      begin
        if Chunked OR NOT SameText(Value, 'chunked') then
          raise EWebRtc.Create('Invalid Transfer-Encoding');
        Chunked:=True;
      end;
    until False;
    if Chunked AND (ContentLength >= 0) then
      raise EWebRtc.Create('Ambiguous HTTP framing');
    if (Result.Status <> 201) AND (Result.Status <> 406) AND
      NOT ((Method = 'PATCH') AND (Result.Status = 200) AND (ContentType = IceFragmentType)) then
      Exit;
    Count:=0;
    SetLength(Payload, 65535);
    if Chunked then
    begin
      repeat
        Line:=ReadLine;
        N:=Number(Copy(Line, 1, Pos(';', Line + ';') - 1), 16);
        if N = 0 then
          Break;
        ReadBytes(N);
        if ReadLine <> '' then
          raise EWebRtc.Create('Invalid HTTP chunk');
      until False;
      while ReadLine <> '' do
        Continue;
    end else if ContentLength >= 0 then
      ReadBytes(ContentLength)
    else
      raise EWebRtc.Create('Missing HTTP body length');
    SetLength(Payload, Count);
    Result.Body:=RtmpUtf8BytesToString(Payload);
  finally
    Socket.Close;
  end;
end;

end.
