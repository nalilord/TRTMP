unit TRTMP.WebRTC.Provider.LibDataChannel;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  TRTMP.WebRTC.Provider;

// One process-wide 0.25.0 binding. Peers hold the provider through teardown.
function LoadDataChannel(const LibraryPath: string): IWebRtcProvider;

implementation

uses
  {$IFDEF FPC}Dynlibs,{$ELSE}Windows,{$ENDIF}
  SysUtils, Classes, SyncObjs, TRTMP.Core.Media, TRTMP.Core.Compat;

type
  TRtcConfig = record
    Servers: Pointer;
    Count: Integer;
    Proxy, BindAddress: Pointer;
    CertificateType: Integer;
    Certificate, Key, Password: Pointer;
    Policy: Integer;
    IceTCP, UdpMux, Manual, ForceMedia: Byte;
    PortBegin, PortEnd: Word;
    MTU, MaxMessage: Integer;
    DisableVerification: Byte;
  end;

  TStateCallback = procedure(ID, State: Integer; User: Pointer); cdecl;
  TCreatePeer = function(var Config: TRtcConfig): Integer; cdecl;
  TUnary = function(ID: Integer): Integer; cdecl;
  TIsOpen = function(ID: Integer): Byte; cdecl;
  TSelectedPair = function(ID: Integer; Local: PAnsiChar; LocalSize: Integer;
    Remote: PAnsiChar; RemoteSize: Integer): Integer; cdecl;
  TMessageHandler = function(ID: Integer; Callback: Pointer): Integer; cdecl;
  THandler = function(ID: Integer; Callback: TStateCallback): Integer; cdecl;
  TWithText = function(ID: Integer; Text: PAnsiChar): Integer; cdecl;
  TRemote = function(ID: Integer; Text, Kind: PAnsiChar): Integer; cdecl;
  TWrite = function(ID: Integer; Data: Pointer; Size: Integer): Integer; cdecl;
  TRead = function(ID: Integer; Data: Pointer; var Size: Integer): Integer; cdecl;
  TCleanup = procedure; cdecl;

  TProvider = class(TInterfacedObject, IWebRtcProvider)
  private
    FLib: THandle;
    FReady, FReserved: Boolean;
    NewPeer: TCreatePeer;
    DeletePeer, DeleteTrack: TUnary;
    IsOpen: TIsOpen;
    SelectedPair: TSelectedPair;
    OnGather, OnState: THandler;
    SetMessageCallback: TMessageHandler;
    AddTrack, SetLocal: TWithText;
    SetRemote, AddRemote: TRemote;
    GetLocal, Send: TWrite;
    Receive: TRead;
    Cleanup: TCleanup;
    function Symbol(const Name: AnsiString): Pointer;
  public
    constructor Create(const Path: string);
    destructor Destroy; override;
    function CreatePeer(const Servers: TWebRtcIceServers; RelayOnly: Boolean): IWebRtcPeer;
  end;

  TPeer = class(TInterfacedObject, IWebRtcPeer, IWebRtcTricklePeer)
  private
    FOwner: IWebRtcProvider;
    FApi: TProvider;
    FID: Integer;
    FTracks: array[TMediaKind] of Integer;
    FState: TWebRtcState;
    FGathered, FRelayOnly: Boolean;
    FBytes: TBytes;
  public
    constructor Create(Api: TProvider; const Servers: TWebRtcIceServers; RelayOnly: Boolean);
    destructor Destroy; override;
    procedure AddTrack(Kind: TMediaKind; const MediaSDP: string);
    procedure SetRemote(const SDP: string; Offer: Boolean);
    procedure AddCandidate(const Mid, Candidate: string);
    function LocalDescription(Offer: Boolean; TimeoutMS: Cardinal): string;
    function BeginOffer: string;
    function GatheredDescription(TimeoutMS: Cardinal): string;
    function State: TWebRtcState;
    function Receive(Kind: TMediaKind; out Wire: TBytes): Boolean;
    function Send(Kind: TMediaKind; const Wire: TBytes): Boolean;
    procedure Close;
  end;

var
  Lock: TCriticalSection;
  Peers: TList;
  Loaded: Boolean;

// Never dereference a native user pointer. Remove the entry under the same
// lock before closing a peer so a queued callback cannot touch freed storage.
procedure Notify(ID, Value: Integer; Gathering: Boolean);
var
  I: Integer;
  Peer: TPeer;
begin
  Lock.Acquire;
  try
    for I:=0 to Peers.Count - 1 do
    begin
      Peer:=TPeer(Peers[I]);
      if Peer.FID = ID then
      begin
        if Gathering then
          Peer.FGathered:=Value = 2
        else if (Value >= 0) AND (Value <= Ord(High(TWebRtcState))) then
          Peer.FState:=TWebRtcState(Value);
        Break;
      end;
    end;
  finally
    Lock.Release;
  end;
end;

procedure Gather(ID, Value: Integer; User: Pointer); cdecl;
begin
  try
    Notify(ID, Value, True);
  except
    // Native callback boundary.
  end;
end;

procedure ChangeState(ID, Value: Integer; User: Pointer); cdecl;
begin
  try
    Notify(ID, Value, False);
  except
    // Native callback boundary.
  end;
end;

function Check(Code: Integer; const Operation: string): Integer;
begin
  if Code < 0 then
    raise EWebRtc.CreateFmt('%s failed (%d)', [Operation, Code]);
  Result:=Code;
end;

function TProvider.Symbol(const Name: AnsiString): Pointer;
begin
  Result:=GetProcAddress(FLib, PAnsiChar(Name));
  if Result = nil then
    raise EWebRtc.Create('Missing libdatachannel symbol ' + string(Name));
end;

constructor TProvider.Create(const Path: string);
begin
  inherited Create;
  if (SizeOf(TRtcConfig) <> 88) OR (SizeOf(Pointer) <> 8) OR (Path = '') OR
    (ExpandFileName(Path) <> Path) OR NOT FileExists(Path) then
    raise EWebRtc.Create('Expected absolute path to libdatachannel 0.25.0 x64');
  Lock.Acquire;
  try
    if Loaded then
      raise EWebRtc.Create('Reuse the existing WebRTC provider');
    Loaded:=True;
    FReserved:=True;
  finally
    Lock.Release;
  end;
  FLib:=LoadLibrary(PChar(Path));
  if FLib = 0 then
    raise EWebRtc.Create('Cannot load libdatachannel');
  NewPeer:=TCreatePeer(Symbol('rtcCreatePeerConnection'));
  DeletePeer:=TUnary(Symbol('rtcDeletePeerConnection'));
  DeleteTrack:=TUnary(Symbol('rtcDeleteTrack'));
  OnGather:=THandler(Symbol('rtcSetGatheringStateChangeCallback'));
  OnState:=THandler(Symbol('rtcSetStateChangeCallback'));
  AddTrack:=TWithText(Symbol('rtcAddTrack'));
  SetLocal:=TWithText(Symbol('rtcSetLocalDescription'));
  GetLocal:=TWrite(Symbol('rtcGetLocalDescription'));
  SetRemote:=TRemote(Symbol('rtcSetRemoteDescription'));
  AddRemote:=TRemote(Symbol('rtcAddRemoteCandidate'));
  SetMessageCallback:=TMessageHandler(Symbol('rtcSetMessageCallback'));
  Receive:=TRead(Symbol('rtcReceiveMessage'));
  Send:=TWrite(Symbol('rtcSendMessage'));
  IsOpen:=TIsOpen(Symbol('rtcIsOpen'));
  SelectedPair:=TSelectedPair(Symbol('rtcGetSelectedCandidatePair'));
  Cleanup:=TCleanup(Symbol('rtcCleanup'));
  FReady:=True;
end;

destructor TProvider.Destroy;
begin
  if FReady then
    Cleanup;
  if FLib <> 0 then
    FreeLibrary(FLib);
  if FReserved then
  begin
    Lock.Acquire;
    try
      Loaded:=False;
    finally
      Lock.Release;
    end;
  end;
  inherited Destroy;
end;

function TProvider.CreatePeer(const Servers: TWebRtcIceServers; RelayOnly: Boolean): IWebRtcPeer;
begin
  Result:=TPeer.Create(Self, Servers, RelayOnly);
end;

function LoadDataChannel(const LibraryPath: string): IWebRtcProvider;
begin
  Result:=TProvider.Create(LibraryPath);
end;

constructor TPeer.Create(Api: TProvider; const Servers: TWebRtcIceServers; RelayOnly: Boolean);
var
  Config: TRtcConfig;
  Names: array of UTF8String;
  Addresses: array of PAnsiChar;
  I: Integer;
begin
  inherited Create;
  FID:=-1;
  FTracks[mkAudio]:=-1;
  FTracks[mkVideo]:=-1;
  FOwner:=Api;
  FApi:=Api;
  if (Length(Servers) > 16) OR (RelayOnly AND (Length(Servers) = 0)) then
    raise EWebRtc.Create('Invalid ICE server configuration');
  Config:=Default(TRtcConfig);
  Config.Manual:=1;
  Config.Policy:=Ord(RelayOnly);
  FRelayOnly:=RelayOnly;
  Config.Count:=Length(Servers);
  SetLength(Names, Config.Count);
  SetLength(Addresses, Config.Count);
  for I:=0 to High(Servers) do
  begin
    Names[I]:=UTF8String(Servers[I]);
    Addresses[I]:=PAnsiChar(Names[I]);
  end;
  if Config.Count > 0 then
    Config.Servers:=@Addresses[0];
  SetLength(FBytes, 65536);
  FID:=Check(Api.NewPeer(Config), 'Create peer');
  Lock.Acquire;
  try
    Peers.Add(Self);
  finally
    Lock.Release;
  end;
  Check(Api.OnState(FID, ChangeState), 'State handler');
  Check(Api.OnGather(FID, Gather), 'ICE handler');
end;

procedure TPeer.Close;
var
  Kind: TMediaKind;
begin
  if FID < 0 then
    Exit;
  Lock.Acquire;
  try
    Peers.Remove(Self);
    FState:=wsClosed;
  finally
    Lock.Release;
  end;
  for Kind:=Low(TMediaKind) to High(TMediaKind) do
    if FTracks[Kind] >= 0 then
    begin
      FApi.DeleteTrack(FTracks[Kind]);
      FTracks[Kind]:=-1;
    end;
  FApi.DeletePeer(FID);
  FID:=-1;
end;

destructor TPeer.Destroy;
begin
  Close;
  inherited Destroy;
end;

function TPeer.State: TWebRtcState;
var
  Kind: TMediaKind;
  Local, Remote: array[0..2047] of AnsiChar;
  Code: Integer;
begin
  Lock.Acquire;
  try
    Result:=FState;
  finally
    Lock.Release;
  end;
  // The connection callback can precede the individual track open events.
  if Result = wsConnected then
    for Kind:=Low(TMediaKind) to High(TMediaKind) do
      if (FTracks[Kind] >= 0) AND (FApi.IsOpen(FTracks[Kind]) = 0) then
        Exit(wsConnecting);
  if (Result = wsConnected) AND FRelayOnly then
  begin
    Code:=FApi.SelectedPair(FID, @Local[0], SizeOf(Local), @Remote[0], SizeOf(Remote));
    if Code = -3 then
      Exit(wsConnecting);
    if (Code < 0) OR (Pos(' typ relay ', string(PAnsiChar(@Local[0])) + ' ') = 0) then
      Exit(wsFailed);
  end;
end;

procedure TPeer.AddTrack(Kind: TMediaKind; const MediaSDP: string);
begin
  if FTracks[Kind] >= 0 then
    raise EWebRtc.Create('Duplicate media kind');
  FTracks[Kind]:=Check(FApi.AddTrack(FID, PAnsiChar(UTF8String(MediaSDP))), 'Add track');
  // Send-only tracks start with a discard callback. Clear it to poll RTCP.
  Check(FApi.SetMessageCallback(FTracks[Kind], nil), 'Enable track polling');
end;

function SDPType(Offer: Boolean): AnsiString;
begin
  if Offer then
    Result:='offer'
  else
    Result:='answer';
end;

procedure TPeer.SetRemote(const SDP: string; Offer: Boolean);
begin
  if (Length(SDP) > 65535) OR (Pos(#0, SDP) > 0) then
    raise EWebRtc.Create('Invalid remote description');
  Check(FApi.SetRemote(FID, PAnsiChar(UTF8String(SDP)), PAnsiChar(SDPType(Offer))), 'Set remote description');
end;

procedure TPeer.AddCandidate(const Mid, Candidate: string);
begin
  Check(FApi.AddRemote(FID, PAnsiChar(UTF8String(Candidate)), PAnsiChar(UTF8String(Mid))), 'Add candidate');
end;

function TPeer.LocalDescription(Offer: Boolean; TimeoutMS: Cardinal): string;
begin
  Check(FApi.SetLocal(FID, PAnsiChar(SDPType(Offer))), 'Set local description');
  Result:=GatheredDescription(TimeoutMS);
end;

function TPeer.BeginOffer: string;
begin
  Check(FApi.SetLocal(FID, PAnsiChar(SDPType(True))), 'Set local offer');
  Check(FApi.GetLocal(FID, @FBytes[0], Length(FBytes)), 'Get local offer');
  Result:=string(UTF8String(PAnsiChar(@FBytes[0])));
end;

function TPeer.GatheredDescription(TimeoutMS: Cardinal): string;
var
  Started: UInt64;
  Ready: Boolean;
begin
  Started:=RtmpGetTickCount64;
  repeat
    Lock.Acquire;
    try
      Ready:=FGathered;
    finally
      Lock.Release;
    end;
    if Ready then
      Break;
    if (RtmpGetTickCount64 - Started >= TimeoutMS) OR (State IN [wsFailed, wsClosed]) then
      raise EWebRtc.Create('ICE gathering failed');
    Sleep(2);
  until False;
  Check(FApi.GetLocal(FID, @FBytes[0], Length(FBytes)), 'Get local description');
  Result:=string(UTF8String(PAnsiChar(@FBytes[0])));
  if FRelayOnly AND (Pos(' typ relay', Result) = 0) then
    raise EWebRtc.Create('No TURN relay candidate');
end;

function TPeer.Receive(Kind: TMediaKind; out Wire: TBytes): Boolean;
var
  N, Code: Integer;
begin
  Wire:=nil;
  if FTracks[Kind] < 0 then
    Exit(False);
  N:=Length(FBytes);
  Code:=FApi.Receive(FTracks[Kind], @FBytes[0], N);
  if Code = -3 then
    Exit(False);
  Check(Code, 'Receive track');
  if (N < 0) OR (N > Length(FBytes)) then
    raise EWebRtc.Create('Invalid native packet length');
  Wire:=Copy(FBytes, 0, N);
  Result:=True;
end;

function TPeer.Send(Kind: TMediaKind; const Wire: TBytes): Boolean;
begin
  Result:=(FTracks[Kind] >= 0) AND (Length(Wire) > 0) AND (Length(Wire) <= 65535) AND
    (FApi.Send(FTracks[Kind], @Wire[0], Length(Wire)) >= 0);
end;

initialization
  Lock:=TCriticalSection.Create;
  Peers:=TList.Create;
finalization
  Peers.Free;
  Lock.Free;
end.
