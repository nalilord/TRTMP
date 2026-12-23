program AudioConverterSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  SysUtils, Classes, TRTMP.Core.Compat, TRTMP.Core.Media, TRTMP.Core.Audio, TRTMP.FFmpeg.Audio;

procedure Check(OK: Boolean);
begin
  if NOT OK then
    raise Exception.Create('Audio conversion test failed');
end;

procedure Run;
var
  Factory: IMediaAudioFactory;
  Forward, Back: IMediaAudioConverter;
  Input, OutputFile: TFileStream;
  H: array[0..6] of Byte;
  B: TBytes;
  D: TMediaAccessUnit;
  N, Frames, Opus, AAC: Integer;
  NextPTS: Int64;

  procedure Save(const Units: TAudioUnits);
  var
    I, Size: Integer;
    Header: array[0..6] of Byte;
    Bytes: TBytes;
  begin
    for I:=0 to High(Units) do
    begin
      Check((Units[I].Track.Codec = mcAAC) AND (Units[I].PTSNS = NextPTS));
      Inc(NextPTS, Units[I].DurationNS);
      Bytes:=Units[I].Payload.Bytes;
      Size:=Length(Bytes) + 7;
      Check(Size <= 8191);
      Header[0]:=$FF;
      Header[1]:=$F1;
      Header[2]:=$4C;
      Header[3]:=$80 OR (Size SHR 11);
      Header[4]:=(Size SHR 3) AND 255;
      Header[5]:=((Size AND 7) SHL 5) OR 31;
      Header[6]:=$FC;
      OutputFile.WriteBuffer(Header, 7);
      OutputFile.WriteBuffer(Bytes[0], Length(Bytes));
      Inc(AAC);
    end;
  end;

  procedure ReturnAudio(const Units: TAudioUnits);
  var
    I: Integer;
  begin
    for I:=0 to High(Units) do
    begin
      Check((Units[I].Track.Codec = mcOpus) AND (Units[I].DurationNS = 20000000) AND
        (Units[I].PTSNS = Int64(Opus) * 20000000));
      Inc(Opus);
      Save(Back.Convert(Units[I]));
    end;
  end;

begin
  RtmpMaskFloatingPointExceptions;
  Factory:=TFFmpegAudioFactory.Create;
  Forward:=RequireAudioConverter(Factory, mcOpus);
  Back:=RequireAudioConverter(Factory, mcAAC);
  Input:=TFileStream.Create(ParamStr(1), fmOpenRead);
  try
    OutputFile:=TFileStream.Create(ParamStr(2), fmCreate);
    try
      Frames:=0;
      Opus:=0;
      AAC:=0;
      NextPTS:=0;
      D:=Default(TMediaAccessUnit);
      D.Track.Kind:=mkAudio;
      D.Track.Codec:=mcAAC;
      D.Track.ClockRate:=44100;
      D.Track.Channels:=1;
      D.Track.Revision:=1;
      D.Track.Config:=MediaPayload(TBytes.Create($12, $08));
      while Input.Position < Input.Size do
      begin
        Input.ReadBuffer(H, 7);
        Check((H[0] = 255) AND (H[1] = $F1) AND (H[2] = $50));
        N:=((H[3] AND 3) SHL 11) + (H[4] SHL 3) + (H[5] SHR 5) - 7;
        Check(N > 0);
        SetLength(B, N);
        Input.ReadBuffer(B[0], N);
        D.Payload:=MediaPayload(B);
        D.PTSNS:=Int64(Frames) * 1024000000000 DIV 44100;
        D.DurationNS:=1024000000000 DIV 44100;
        ReturnAudio(Forward.Convert(D));
        Inc(Frames);
      end;
      ReturnAudio(Forward.Finish);
      Save(Back.Finish);
      Check((Opus > 90) AND (AAC > 90) AND (NextPTS < 2150000000));
      WriteLn('AAC input=', Frames, ' Opus=', Opus, ' AAC output=', AAC,
        ' delays=', Forward.DelaySamples, '/', Back.DelaySamples);
    finally
      OutputFile.Free;
    end;
  finally
    Input.Free;
  end;
end;

begin
  Run;
end.
