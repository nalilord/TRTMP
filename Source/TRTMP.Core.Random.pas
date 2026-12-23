unit TRTMP.Core.Random;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

function MediaRandom: UInt32;

implementation

uses
  SysUtils, Classes;

{$IFDEF MSWINDOWS}
function BCryptGenRandom(Algorithm, Buffer: Pointer; Size, Flags: Cardinal): LongInt; stdcall;
  external 'bcrypt.dll';
{$ENDIF}

function MediaRandom: UInt32;
{$IFNDEF MSWINDOWS}
var
  Source: TFileStream;
{$ENDIF}
begin
  {$IFDEF MSWINDOWS}
  if BCryptGenRandom(nil, @Result, SizeOf(Result), 2) <> 0 then
    raise Exception.Create('Random source unavailable');
  {$ELSE}
  Source:=TFileStream.Create('/dev/urandom', fmOpenRead OR fmShareDenyNone);
  try
    Source.ReadBuffer(Result, SizeOf(Result));
  finally
    Source.Free;
  end;
  {$ENDIF}
end;

end.
