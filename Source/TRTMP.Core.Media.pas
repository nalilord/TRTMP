unit TRTMP.Core.Media;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils;

type
  TMediaKind = (mkAudio, mkVideo);
  TMediaCodec = (mcAAC, mcOpus, mcH264);

  TMediaRange = record
    Offset, Size: Integer;
  end;

  // Copy on entry and export. Readers share immutable storage across routes.
  IMediaPayload = interface
    ['{95DD3A72-C627-46F0-B70A-CA38D74C00B9}']
    function Size: Integer;
    function PartCount: Integer;
    function Part(Index: Integer): TMediaRange;
    function Bytes: TBytes;
    procedure CopyTo(Offset, Count: Integer; var Destination);
  end;

  TMediaTrack = record
    ID: Byte;
    Kind: TMediaKind;
    Codec: TMediaCodec;
    ClockRate, Channels: Integer;
    Revision: UInt32;
    Config: IMediaPayload;
    function Valid: Boolean;
  end;

  TMediaAccessUnit = record
    Track: TMediaTrack;
    Payload: IMediaPayload;
    PTSNS, DTSNS, DurationNS: Int64;
    ArrivalMS: UInt64;
    HasDTS, Keyframe, Discontinuity: Boolean;
  end;

function MediaPayload(const Data: TBytes): IMediaPayload; overload;
function MediaPayload(const Data: TBytes; const Parts: array of TMediaRange): IMediaPayload; overload;

implementation

type
  TMediaPayload = class(TInterfacedObject, IMediaPayload)
  private
    FData: TBytes;
    FParts: array of TMediaRange;
  public
    constructor Create(const Data: TBytes; const Parts: array of TMediaRange);
    function Size: Integer;
    function PartCount: Integer;
    function Part(Index: Integer): TMediaRange;
    function Bytes: TBytes;
    procedure CopyTo(Offset, Count: Integer; var Destination);
  end;

function TMediaTrack.Valid: Boolean;
begin
  Result:=(Revision > 0) AND (Config <> nil) AND (Config.Size > 0);
  if NOT Result then
    Exit;
  case Codec of
    mcAAC: Result:=(Kind = mkAudio) AND (ClockRate > 0) AND (Channels > 0);
    mcOpus: Result:=(Kind = mkAudio) AND (ClockRate = 48000) AND (Channels IN [1, 2]);
    mcH264: Result:=(Kind = mkVideo) AND (ClockRate = 90000);
    else Result:=False;
  end;
end;

constructor TMediaPayload.Create(const Data: TBytes; const Parts: array of TMediaRange);
var
  I, EndOffset: Integer;
begin
  inherited Create;
  if (Length(Data) > MaxInt) OR (Length(Parts) > 1024) OR (Length(Parts) = 0) then
    raise ERangeError.Create('Invalid media payload dimensions');
  EndOffset:=0;
  SetLength(FParts, Length(Parts));
  for I:=0 to High(Parts) do
  begin
    if (Parts[I].Offset < EndOffset) OR (Parts[I].Size <= 0) OR
      (Parts[I].Offset > Length(Data) - Parts[I].Size) then
      raise ERangeError.Create('Invalid media byte range');
    EndOffset:=Parts[I].Offset + Parts[I].Size;
    FParts[I]:=Parts[I];
  end;
  FData:=Copy(Data, 0, Length(Data));
end;

function TMediaPayload.Size: Integer;
begin
  Result:=Length(FData);
end;

function TMediaPayload.PartCount: Integer;
begin
  Result:=Length(FParts);
end;

function TMediaPayload.Part(Index: Integer): TMediaRange;
begin
  if (Index < 0) OR (Index >= Length(FParts)) then
    raise ERangeError.Create('Invalid media part index');
  Result:=FParts[Index];
end;

function TMediaPayload.Bytes: TBytes;
begin
  Result:=Copy(FData, 0, Length(FData));
end;

procedure TMediaPayload.CopyTo(Offset, Count: Integer; var Destination);
begin
  if (Offset < 0) OR (Count < 0) OR (Offset > Length(FData) - Count) then
    raise ERangeError.Create('Invalid media copy range');
  if Count > 0 then
    Move(FData[Offset], Destination, Count);
end;

function MediaPayload(const Data: TBytes; const Parts: array of TMediaRange): IMediaPayload;
begin
  Result:=TMediaPayload.Create(Data, Parts);
end;

function MediaPayload(const Data: TBytes): IMediaPayload;
var
  Range: TMediaRange;
begin
  Range.Offset:=0;
  Range.Size:=Length(Data);
  Result:=MediaPayload(Data, [Range]);
end;

end.
