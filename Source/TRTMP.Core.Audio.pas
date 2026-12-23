unit TRTMP.Core.Audio;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media;

type
  EMediaAudio = class(Exception);
  TAudioUnits = array of TMediaAccessUnit;

  // A converter is private to one route generation and one target codec.
  IMediaAudioConverter = interface
    ['{F1870411-6B63-48E6-BA07-C54B1747D3DF}']
    function Convert(const Input: TMediaAccessUnit): TAudioUnits;
    function Finish: TAudioUnits;
    function DelaySamples: Integer;
  end;

  IMediaAudioFactory = interface
    ['{9DF58F7B-8FFC-4DCF-8F58-11F7CFF1138E}']
    function CreateConverter(Target: TMediaCodec): IMediaAudioConverter;
  end;

function RequireAudioConverter(const Factory: IMediaAudioFactory;
  Target: TMediaCodec): IMediaAudioConverter;

implementation

function RequireAudioConverter(const Factory: IMediaAudioFactory;
  Target: TMediaCodec): IMediaAudioConverter;
begin
  if (Factory = nil) OR NOT (Target IN [mcAAC, mcOpus]) then
    raise EMediaAudio.Create('Audio converter unavailable');
  Result:=Factory.CreateConverter(Target);
  if Result = nil then
    raise EMediaAudio.Create('Unsupported audio conversion');
end;

end.
