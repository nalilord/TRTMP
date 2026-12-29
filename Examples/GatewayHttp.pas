unit GatewayHttp;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  TRTMP.Transport, TRTMP.WebRTC.Endpoints;

function ServeGateway(const Socket: IRtmpConnection; Endpoints: TWebRtcEndpoints;
  const Host, Page, Token: string; var Done: Boolean): Integer;

implementation

uses
  SysUtils, Classes, TRTMP.Core.Compat;

function ReadRequest(const Socket: IRtmpConnection; const Host: string;
  out Request: TWebRtcHttpRequest): Boolean;
var
  Data: AnsiString;
  B: array[0..4095] of AnsiChar;
  P, I, N, BodySize, BodyOffset: Integer;
  Headers: TStringList;
  Line, Key, Value, ActualHost: string;
  Started: UInt64;
begin
  Result:=False;
  Request:=Default(TWebRtcHttpRequest);
  BodySize:=-1;
  Data:='';
  Started:=RtmpGetTickCount64;
  repeat
    if (Length(Data) > 16384) OR (RtmpGetTickCount64 - Started > 1500) then
      Exit;
    N:=Socket.Receive(B[0], SizeOf(B), 500);
    if N <= 0 then
      Exit;
    P:=Length(Data);
    SetLength(Data, P + N);
    Move(B[0], Data[P + 1], N);
    BodyOffset:=Pos(#13#10#13#10, Data);
  until BodyOffset > 0;
  Headers:=TStringList.Create;
  try
    Headers.Text:=string(Copy(Data, 1, BodyOffset - 1));
    if Headers.Count < 2 then
      Exit;
    Line:=Headers[0];
    P:=Pos(' ', Line);
    if P < 2 then
      Exit;
    Request.Method:=Copy(Line, 1, P - 1);
    Delete(Line, 1, P);
    P:=Pos(' ', Line);
    if (P < 2) OR (Copy(Line, P + 1, MaxInt) <> 'HTTP/1.1') then
      Exit;
    Request.Path:=Copy(Line, 1, P - 1);
    ActualHost:='';
    for I:=1 to Headers.Count - 1 do
    begin
      Line:=Headers[I];
      P:=Pos(':', Line);
      if P < 2 then
        Exit;
      Key:=LowerCase(Copy(Line, 1, P - 1));
      Value:=Trim(Copy(Line, P + 1, MaxInt));
      if Key = 'content-length' then
      begin
        if BodySize >= 0 then
          Exit;
        BodySize:=StrToIntDef(Value, -1);
        if (BodySize < 0) OR (BodySize > 65535) then
          Exit;
      end else if Key = 'transfer-encoding' then
        Exit
      else if Key = 'host' then
        ActualHost:=Value
      else if (Key = 'origin') AND (Value <> 'http://' + Host) then
        Exit
      else if Key = 'content-type' then
        Request.ContentType:=Value
      else if Key = 'if-match' then
        Request.IfMatch:=Value
      else if (Key = 'authorization') AND SameText(Copy(Value, 1, 7), 'Bearer ') then
        Request.Bearer:=Copy(Value, 8, MaxInt);
    end;
    if ActualHost <> Host then
      Exit;
  finally
    Headers.Free;
  end;
  Delete(Data, 1, BodyOffset + 3);
  if BodySize < 0 then
    BodySize:=0;
  while Length(Data) < BodySize do
  begin
    if RtmpGetTickCount64 - Started > 1500 then
      Exit;
    N:=Socket.Receive(B[0], SizeOf(B), 500);
    if N <= 0 then
      Exit;
    P:=Length(Data);
    SetLength(Data, P + N);
    Move(B[0], Data[P + 1], N);
  end;
  Request.Body:=string(Data);
  Result:=Length(Data) = BodySize;
end;

function ServeGateway(const Socket: IRtmpConnection; Endpoints: TWebRtcEndpoints;
  const Host, Page, Token: string; var Done: Boolean): Integer;
var
  Request: TWebRtcHttpRequest;
  Response: TWebRtcHttpResponse;
  Head, ContentType: string;
  Wire, Body: UTF8String;
  Offset, N: Integer;
begin
  Response:=Default(TWebRtcHttpResponse);
  ContentType:='application/sdp';
  if NOT ReadRequest(Socket, Host, Request) then
    Response.Status:=400
  else if (Request.Method = 'GET') AND ((Request.Path = '/') OR (Request.Path = '/?trickle')) then
  begin
    Response.Status:=200;
    ContentType:='text/html';
    Response.Body:=Page;
  end else if (Request.Method = 'POST') AND (Request.Path = '/shutdown') AND
    (Token <> '') AND (Request.Bearer = Token) then
  begin
    Done:=True;
    Response.Status:=200;
  end else
    Response:=Endpoints.Handle(Request);
  if (Request.Method = 'PATCH') AND (Response.Status = 200) then
    ContentType:='application/trickle-ice-sdpfrag';
  Body:=UTF8String(Response.Body);
  Head:='HTTP/1.1 ' + IntToStr(Response.Status) + ' Response'#13#10 +
    'Connection: close'#13#10'Cache-Control: no-store'#13#10 +
    'Access-Control-Allow-Origin: http://' + Host + #13#10 +
    'Access-Control-Allow-Headers: Authorization, Content-Type, If-Match'#13#10 +
    'Access-Control-Allow-Methods: POST, DELETE, OPTIONS, PATCH'#13#10 +
    'Access-Control-Expose-Headers: Location, ETag, Link'#13#10;
  if Response.Status <> 204 then
    Head:=Head + 'Content-Length: ' + IntToStr(Length(Body)) + #13#10;
  if Response.Location <> '' then
    Head:=Head + 'Location: ' + Response.Location + #13#10;
  if Response.ETag <> '' then
    Head:=Head + 'ETag: ' + Response.ETag + #13#10;
  if Response.Status = 401 then
    Head:=Head + 'WWW-Authenticate: Bearer'#13#10;
  if Length(Body) > 0 then
    Head:=Head + 'Content-Type: ' + ContentType + #13#10;
  Wire:=UTF8String(Head + #13#10) + Body;
  Offset:=1;
  while Offset <= Length(Wire) do
  begin
    N:=Socket.Send(Wire[Offset], Length(Wire) - Offset + 1, 500);
    if N <= 0 then
      Break;
    Inc(Offset, N);
  end;
  Result:=Response.Status;
end;

end.
