unit TRTMP.RTP.Datagram;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Transport.Datagram;

type
  TRtpEndpoints = record
    Media, Control: TDatagramEndpoint;
    Mux: Boolean;
    class function Create(const Address: string; MediaPort, ControlPort: Word;
      Multiplex: Boolean): TRtpEndpoints; static;
  end;

  IRtpDestinationPolicy = interface
    ['{C7ABBA52-E0D4-4035-846A-2E0CC3F63BEB}']
    function Allow(const Destination: TDatagramEndpoint; Control: Boolean): Boolean;
  end;

  TRtpDatagram = class
  private
    FMedia, FControl: IDatagramSocket;
    FLocal, FRemote: TRtpEndpoints;
    FPolicy: IRtpDestinationPolicy;
    FControlNext, FBound: Boolean;
    FRejected: UInt64;
    function Accept(const Source: TDatagramEndpoint; Control: Boolean): Boolean;
  public
    constructor Create(const Factory: IDatagramFactory; const Local: TRtpEndpoints);
    destructor Destroy; override;
    procedure SetRemote(const Remote: TRtpEndpoints; const Policy: IRtpDestinationPolicy);
    procedure Send(const Data: TBytes; Control: Boolean);
    function Read(out Data: TBytes; out Control: Boolean; Capacity: Integer = 2048): Boolean;
    property Local: TRtpEndpoints read FLocal;
    property Rejected: UInt64 read FRejected;
  end;

implementation

uses
  TRTMP.Transport;

class function TRtpEndpoints.Create(const Address: string; MediaPort, ControlPort: Word;
  Multiplex: Boolean): TRtpEndpoints;
begin
  Result.Media:=TDatagramEndpoint.Create(Address, MediaPort);
  Result.Control:=TDatagramEndpoint.Create(Address, ControlPort);
  Result.Mux:=Multiplex;
end;

function Matches(const A, B: TDatagramEndpoint): Boolean;
begin
  Result:=(A.Port = B.Port) AND (A.Address = B.Address);
end;

function Valid(const Pair: TRtpEndpoints; Local: Boolean): Boolean;
begin
  Result:=(Pair.Media.Address <> '') AND (Pair.Control.Address <> '') AND
    (Local OR ((Pair.Media.Port > 0) AND (Pair.Control.Port > 0))) AND
    ((Pair.Mux = Matches(Pair.Media, Pair.Control)) OR
    (Local AND NOT Pair.Mux AND (Pair.Media.Port = 0)));
end;

constructor TRtpDatagram.Create(const Factory: IDatagramFactory; const Local: TRtpEndpoints);
begin
  inherited Create;
  if (Factory = nil) OR NOT Valid(Local, True) then
    raise ERtmpTransportError.Create('Invalid local RTP endpoints');
  FMedia:=Factory.Bind(Local.Media);
  if Local.Mux then
    FControl:=FMedia
  else
    FControl:=Factory.Bind(Local.Control);
  FLocal.Mux:=Local.Mux;
  FLocal.Media:=FMedia.LocalEndpoint;
  FLocal.Control:=FControl.LocalEndpoint;
end;

destructor TRtpDatagram.Destroy;
begin
  if FControl <> nil then
    FControl.Close;
  if FMedia <> nil then
    FMedia.Close;
  inherited Destroy;
end;

procedure TRtpDatagram.SetRemote(const Remote: TRtpEndpoints; const Policy: IRtpDestinationPolicy);
begin
  if FBound OR NOT Valid(Remote, False) OR (Remote.Mux <> FLocal.Mux) then
    raise ERtmpTransportError.Create('Invalid remote RTP endpoints');
  FRemote:=Remote;
  FPolicy:=Policy;
  FBound:=True;
end;

procedure TRtpDatagram.Send(const Data: TBytes; Control: Boolean);
var
  Target: TDatagramEndpoint;
  Socket: IDatagramSocket;
begin
  if NOT FBound OR (FPolicy = nil) OR (Length(Data) < 4) OR
    (FLocal.Mux AND ((Data[1] IN [192..223]) <> Control)) then
    raise ERtmpTransportError.Create('RTP output unavailable or ambiguous');
  if Control then
  begin
    Target:=FRemote.Control;
    Socket:=FControl;
  end else
  begin
    Target:=FRemote.Media;
    Socket:=FMedia;
  end;
  if NOT FPolicy.Allow(Target, Control) then
    raise ERtmpTransportError.Create('RTP destination denied');
  Socket.SendTo(Target, Data);
end;

function TRtpDatagram.Accept(const Source: TDatagramEndpoint; Control: Boolean): Boolean;
begin
  if Control then
    Result:=Matches(Source, FRemote.Control)
  else
    Result:=Matches(Source, FRemote.Media);
end;

function TRtpDatagram.Read(out Data: TBytes; out Control: Boolean; Capacity: Integer): Boolean;
var
  Source: TDatagramEndpoint;
  Socket: IDatagramSocket;
  I: Integer;
  Status: TDatagramStatus;
begin
  Result:=False;
  Control:=False;
  Data:=nil;
  if NOT FBound then
    Exit;
  for I:=1 to 2 do
  begin
    Control:=FControlNext;
    if Control then
      Socket:=FControl
    else
      Socket:=FMedia;
    FControlNext:=NOT FLocal.Mux AND NOT Control;
    Status:=Socket.ReceiveFrom(Source, Data, Capacity, 0);
    if Status = dsTimeout then
    begin
      if FLocal.Mux then
        Exit;
      Continue;
    end;
    if (Status = dsReceived) AND (Length(Data) >= 4) AND (Data[0] SHR 6 = 2) then
    begin
      if FLocal.Mux then
        Control:=Data[1] IN [192..223];
      if Accept(Source, Control) then
        Exit(True);
    end;
    Data:=nil;
    Inc(FRejected);
  end;
end;

end.
