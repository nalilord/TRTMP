program WebRtcLifetimeSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ELSE}Windows,{$ENDIF}
  SysUtils, TRTMP.Core.Compat, TRTMP.Core.Media, TRTMP.WebRTC.Provider,
  TRTMP.WebRTC.Provider.LibDataChannel, TRTMP.WebRTC.Provider.Pion, TRTMP.WebRTC.Signaling;

{$IFDEF MSWINDOWS}
function GetExtendedUdpTable(Table: Pointer; var Size: DWORD; Sorted: BOOL;
  Family, TableClass, Reserved: DWORD): DWORD; stdcall; external 'iphlpapi.dll';

function LocalSockets(Family: DWORD; RowWords: Integer): Integer;
const
  UDP_TABLE_OWNER_PID = 1;
var
  Table: array of DWORD;
  Size, Status: DWORD;
  I: Integer;
begin
  Size:=4096;
  repeat
    SetLength(Table, (Size + 3) DIV 4);
    Status:=GetExtendedUdpTable(@Table[0], Size, False, Family, UDP_TABLE_OWNER_PID, 0);
  until Status <> ERROR_INSUFFICIENT_BUFFER;
  if Status <> NO_ERROR then
    RaiseLastOSError(Status);
  Result:=0;
  if Table[0] > DWORD((Length(Table) - 1) DIV RowWords) then
    raise Exception.Create('Invalid UDP table size');
  // Each MIB_UDPROW_OWNER_PID or MIB_UDP6ROW_OWNER_PID ends in a DWORD PID.
  for I:=1 to Integer(Table[0]) do
    if Table[I * RowWords] = GetCurrentProcessId then
      Inc(Result);
end;
{$ENDIF}

function Handles: Integer;
{$IFDEF FPC}
var
  Info: TSearchRec;
begin
  Result:=0;
  if FindFirst('/proc/self/fd/*', faAnyFile, Info) <> 0 then
    raise Exception.Create('Cannot enumerate file descriptors');
  try
    repeat
      if StrToIntDef(Info.Name, -1) >= 0 then
        Inc(Result);
    until FindNext(Info) <> 0;
  finally
    FindClose(Info);
  end;
end;
{$ELSE}
var
  Count: DWORD;
begin
  if NOT GetProcessHandleCount(GetCurrentProcess, Count) then
    RaiseLastOSError;
  Result:=Count;
end;
{$ENDIF}

function Load(const Path: string): IWebRtcProvider;
begin
  if ParamStr(1) = 'pion' then
    Result:=LoadPion(Path)
  else
    Result:=LoadDataChannel(Path);
end;

procedure Reject(const Path: string);
begin
  try
    Load(Path);
  except
    on E: EWebRtc do
      Exit;
  end;
  raise Exception.Create('Accepted invalid provider');
end;

procedure Exercise(const Provider: IWebRtcProvider; Phase: Integer);
var
  A, B: IWebRtcPeer;
  Gather: IWebRtcTricklePeer;
  Track: TWebRtcBinding;
  Offer, Answer: string;
  Deadline: UInt64;
begin
  Track:=Default(TWebRtcBinding);
  Track.Enabled:=True;
  Track.PT:=111;
  Track.Mid:='0';
  A:=Provider.CreatePeer(nil, False);
  B:=Provider.CreatePeer(nil, False);
  try
    if Phase = 0 then
      Exit;
    A.AddTrack(mkAudio, LocalMedia(mkAudio, Track, True, 101, 'probe'));
    B.AddTrack(mkAudio, LocalMedia(mkAudio, Track, False, 0, ''));
    if Phase = 1 then
      Exit;
    Gather:=A AS IWebRtcTricklePeer;
    Gather.BeginOffer;
    if Phase = 2 then
      Exit;
    Offer:=Gather.GatheredDescription(3000);
    if Phase = 3 then
      Exit;
    B.SetRemote(Offer, True);
    if Phase = 4 then
      Exit;
    Answer:=B.LocalDescription(False, 3000);
    if Phase = 5 then
      Exit;
    A.SetRemote(Answer, False);
    if Phase = 6 then
      Exit;
    Deadline:=RtmpGetTickCount64 + 5000;
    while (A.State <> wsConnected) OR (B.State <> wsConnected) do
    begin
      if RtmpGetTickCount64 >= Deadline then
        raise Exception.Create('Peer connection timeout');
      Sleep(2);
    end;
    if Phase = 8 then
    begin
      Offer:=(A AS IWebRtcRestartPeer).RestartOffer(3000);
      B.SetRemote(Offer, True);
    end;
  finally
    A.Close;
    B.Close;
    B.Close;
    A.Close;
    if (A.State <> wsClosed) OR (B.State <> wsClosed) then
      raise Exception.Create('Closed peer changed state');
  end;
end;

function Endpoints: Integer;
begin
  {$IFDEF MSWINDOWS}
  Result:=LocalSockets(2, 3) + LocalSockets(23, 7);
  WriteLn('Process UDP endpoints=', Result);
  {$ELSE}
  Result:=0;
  {$ENDIF}
end;

procedure ReportPion;
var
  Workers, Threads: Integer;
begin
  if ParamStr(1) = 'pion' then
  begin
    PionRuntimeStats(Workers, Threads);
    WriteLn('Pion runtime goroutines=', Workers, ' threads=', Threads);
    if Workers <> 1 then
      raise Exception.Create('Outstanding Pion workers');
  end;
end;

procedure Run;
var
  Provider: IWebRtcProvider;
  I, Batch, Before, After, Phases, Idle, Warm: Integer;
begin
  if (ParamCount <> 3) OR ((ParamStr(1) <> 'pion') AND (ParamStr(1) <> 'datachannel')) then
    raise Exception.Create('Expected provider name, library path and unrelated test library path');
  RtmpMaskFloatingPointExceptions;
  Reject(ParamStr(2) + '.missing');
  Reject(ParamStr(3));
  WriteLn('Handles before load=', Handles);
  Idle:=Endpoints;
  Provider:=Load(ParamStr(2));
  Phases:=8 + Ord(ParamStr(1) = 'pion');
  for I:=0 to Phases - 1 do
    Exercise(Provider, I);
  Sleep(500);
  WriteLn('Handles after warmup=', Handles);
  Warm:=Endpoints;
  Before:=0;
  ReportPion;
  for Batch:=1 to 3 do
  begin
    for I:=0 to 99 do
      Exercise(Provider, I MOD Phases);
    Sleep(1000);
    After:=Handles;
    if Endpoints > Warm then
      raise Exception.Create('Additional UDP endpoints after cancellation');
    if Batch = 1 then
      Before:=After;
    WriteLn('Handles after ', Batch * 100, ' cancellations=', After);
    ReportPion;
    Flush(Output);
  end;
  Provider:=nil;
  Sleep(500);
  WriteLn('Handles after releasing provider=', Handles);
  if Endpoints > Idle then
    raise Exception.Create('UDP endpoint survived provider teardown');
  if After > Before then
    raise Exception.Create('Outstanding handles');
end;

begin
  Run;
  WriteLn('WebRTC lifetime PASS');
end.
