unit TRTMP.WebRTC.Provider.Pion;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  TRTMP.WebRTC.Provider;

function LoadPion(const LibraryPath: string): IWebRtcProvider;
procedure PionRuntimeStats(out Goroutines, Threads: Integer);

implementation

uses
  {$IFDEF FPC}Dynlibs,{$ELSE}Windows,{$ENDIF}
  SysUtils, SyncObjs, TRTMP.Core.Media;

type
  TAction = function(ID, Op, Arg: Integer; Data: Pointer; Size: Integer;
    Dest: Pointer; Capacity: Integer): Integer; cdecl;

  TPionProvider = class(TInterfacedObject, IWebRtcProvider)
    function CreatePeer(const Servers: TWebRtcIceServers; RelayOnly: Boolean): IWebRtcPeer;
  end;

  TPionPeer = class(TInterfacedObject, IWebRtcPeer, IWebRtcTricklePeer, IWebRtcRestartPeer)
  private
    FID: Integer;
    FRelayOnly: Boolean;
    FBuffer: TBytes;
    procedure Call(Op, Arg: Integer; const Text: string);
    function Description(Op: Integer; TimeoutMS: Cardinal): string;
  public
    constructor Create(const Servers: TWebRtcIceServers; RelayOnly: Boolean);
    destructor Destroy; override;
    procedure AddTrack(Kind: TMediaKind; const MediaSDP: string);
    procedure SetRemote(const SDP: string; Offer: Boolean);
    procedure AddCandidate(const Mid, Candidate: string);
    function LocalDescription(Offer: Boolean; TimeoutMS: Cardinal): string;
    function BeginOffer: string;
    function RestartOffer(TimeoutMS: Cardinal): string;
    function GatheredDescription(TimeoutMS: Cardinal): string;
    function State: TWebRtcState;
    function Receive(Kind: TMediaKind; out Wire: TBytes): Boolean;
    function Send(Kind: TMediaKind; const Wire: TBytes): Boolean;
    procedure Close;
  end;

var
  Lock: TCriticalSection;
  Action: TAction;
  LoadedPath: string;

procedure PionRuntimeStats(out Goroutines, Threads: Integer);
begin
  if NOT Assigned(Action) then
    raise EWebRtc.Create('Pion bridge is not loaded');
  Goroutines:=Action(0, 15, 0, nil, 0, nil, 0);
  Threads:=Action(0, 16, 0, nil, 0, nil, 0);
end;

function LoadPion(const LibraryPath: string): IWebRtcProvider;
var
  Lib: THandle;
  Fn: TAction;
begin
  if (SizeOf(Pointer) <> 8) OR (LibraryPath = '') OR (Pos(#0, LibraryPath) > 0) OR
    (ExpandFileName(LibraryPath) <> LibraryPath) OR NOT FileExists(LibraryPath) then
    raise EWebRtc.Create('Expected absolute path to the Pion x64 bridge');
  Lock.Acquire;
  try
    if NOT Assigned(Action) then
    begin
      // Go's c-shared runtime stays loaded for process lifetime.
      Lib:=LoadLibrary(PChar(LibraryPath));
      if Lib = 0 then
        raise EWebRtc.Create('Cannot load Pion bridge');
      Fn:=TAction(GetProcAddress(Lib, 'trtmp_pion_v1'));
      if NOT Assigned(Fn) OR (Fn(0, 0, 0, nil, 0, nil, 0) <> 1) then
        raise EWebRtc.Create('Incompatible Pion bridge');
      LoadedPath:=LibraryPath;
      Action:=Fn;
    end;
    if LoadedPath <> LibraryPath then
      raise EWebRtc.Create('Another Pion bridge is already loaded');
    Result:=TPionProvider.Create;
  finally
    Lock.Release;
  end;
end;

function TPionProvider.CreatePeer(const Servers: TWebRtcIceServers; RelayOnly: Boolean): IWebRtcPeer;
begin
  if (Length(Servers) > 16) OR (RelayOnly AND (Length(Servers) = 0)) then
    raise EWebRtc.Create('Invalid ICE server configuration');
  Result:=TPionPeer.Create(Servers, RelayOnly);
end;

constructor TPionPeer.Create(const Servers: TWebRtcIceServers; RelayOnly: Boolean);
var
  I: Integer;
begin
  inherited Create;
  SetLength(FBuffer, 65535);
  FID:=Action(0, 1, 0, nil, 0, nil, 0);
  if FID <= 0 then
    raise EWebRtc.Create('Could not create Pion peer');
  FRelayOnly:=RelayOnly;
  for I:=0 to High(Servers) do
    Call(14, Ord(RelayOnly), Servers[I]);
end;

destructor TPionPeer.Destroy;
begin
  Close;
  inherited Destroy;
end;

procedure TPionPeer.Close;
begin
  if FID > 0 then
    Action(FID, 9, 0, nil, 0, nil, 0);
  FID:=0;
end;

procedure TPionPeer.Call(Op, Arg: Integer; const Text: string);
var
  S: UTF8String;
begin
  S:=UTF8String(Text);
  if (Length(S) > 65535) OR (Action(FID, Op, Arg, PAnsiChar(S), Length(S), nil, 0) < 0) then
    raise EWebRtc.CreateFmt('Pion operation %d failed', [Op]);
end;

procedure TPionPeer.AddTrack(Kind: TMediaKind; const MediaSDP: string);
begin
  Call(8, Ord(Kind), MediaSDP);
end;

procedure TPionPeer.SetRemote(const SDP: string; Offer: Boolean);
begin
  Call(4, Ord(Offer), SDP);
end;

procedure TPionPeer.AddCandidate(const Mid, Candidate: string);
begin
  Call(13, 0, Mid + #10 + Candidate);
end;

function TPionPeer.Description(Op: Integer; TimeoutMS: Cardinal): string;
var
  N: Integer;
  S: UTF8String;
begin
  if TimeoutMS > 60000 then
    raise EWebRtc.Create('Gather timeout too long');
  N:=Action(FID, Op, TimeoutMS, nil, 0, @FBuffer[0], Length(FBuffer));
  if (N <= 0) OR (N > Length(FBuffer)) then
    raise EWebRtc.Create('ICE gathering failed');
  SetString(S, PAnsiChar(@FBuffer[0]), N);
  Result:=string(S);
  if FRelayOnly AND (Op <> 11) AND (Pos(' typ relay', Result) = 0) then
    raise EWebRtc.Create('No TURN relay candidate');
end;

function TPionPeer.LocalDescription(Offer: Boolean; TimeoutMS: Cardinal): string;
begin
  Result:=Description(3 - Ord(Offer), TimeoutMS);
end;

function TPionPeer.BeginOffer: string;
begin
  Result:=Description(11, 0);
end;

function TPionPeer.RestartOffer(TimeoutMS: Cardinal): string;
begin
  Result:=Description(10, TimeoutMS);
end;

function TPionPeer.GatheredDescription(TimeoutMS: Cardinal): string;
begin
  Result:=Description(12, TimeoutMS);
end;

function TPionPeer.State: TWebRtcState;
var
  Value: Integer;
begin
  Value:=Action(FID, 5, 0, nil, 0, nil, 0);
  if (Value < 0) OR (Value > Ord(High(TWebRtcState))) then
    Exit(wsClosed);
  Result:=TWebRtcState(Value);
end;

function TPionPeer.Send(Kind: TMediaKind; const Wire: TBytes): Boolean;
begin
  Result:=(Length(Wire) > 0) AND (Length(Wire) <= 65535) AND
    (Action(FID, 7, Ord(Kind), @Wire[0], Length(Wire), nil, 0) = 0);
end;

function TPionPeer.Receive(Kind: TMediaKind; out Wire: TBytes): Boolean;
var
  N: Integer;
begin
  Wire:=nil;
  N:=Action(FID, 6, Ord(Kind), nil, 0, @FBuffer[0], Length(FBuffer));
  if (N < 0) OR (N > Length(FBuffer)) then
    raise EWebRtc.Create('Pion receive failed');
  Result:=N > 0;
  if Result then
    Wire:=Copy(FBuffer, 0, N);
end;

initialization
  Lock:=TCriticalSection.Create;

finalization
  Lock.Free;

end.
