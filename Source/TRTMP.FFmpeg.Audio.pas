unit TRTMP.FFmpeg.Audio;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  TRTMP.Core.Audio, TRTMP.Core.Media;

type
  TFFmpegAudioFactory = class(TInterfacedObject, IMediaAudioFactory)
    function CreateConverter(Target: TMediaCodec): IMediaAudioConverter;
  end;

implementation

uses
  SysUtils, TRTMP.FFmpeg.API, TRTMP.FFmpeg, libavcodec, libavcodec_codec,
  libavcodec_packet, libavutil_channel_layout, libavutil_samplefmt,
  libavutil_frame, libavutil_error, libavutil_audio_fifo, libswresample;

const
  Rate = 48000;
  MaxSamples = 12288;
  MaxUnits = 16;

type
  TConverter = class(TInterfacedObject, IMediaAudioConverter)
  private
    FTarget: TMediaCodec;
    FInput, FOutput: TMediaTrack;
    FDecoder, FEncoder: PAVCodecContext;
    FPacket: PAVPacket;
    FDecoded, FResampled, FFrame: PAVFrame;
    FFifo: PAVAudioFifo;
    FResampler: PSwrContext;
    FStart, FSamples, FWritten: Int64;
    FFormat, FChannels, FRate: Integer;
    FArrival: UInt64;
    FDone, FGap, FEncoding: Boolean;
    procedure Clear;
    procedure Open(const Input: TMediaAccessUnit);
    procedure ReadDecoded(var Units: TAudioUnits);
    procedure Encode(var Units: TAudioUnits; Drain: Boolean);
    procedure ReadEncoded(var Units: TAudioUnits);
    function NewFrame(Count: Integer): PAVFrame;
    function TimeNS(Samples: Int64): Int64;
  public
    constructor Create(Target: TMediaCodec);
    destructor Destroy; override;
    function Convert(const Input: TMediaAccessUnit): TAudioUnits;
    function Finish: TAudioUnits;
    function DelaySamples: Integer;
  end;

procedure Require(OK: Boolean; const Msg: string);
begin
  if NOT OK then
    raise EMediaAudio.Create(Msg);
end;

function Check(Code: Integer): Integer;
begin
  if Code < 0 then
    raise EMediaAudio.Create(RtmpFFmpegErrorText(Code));
  Result:=Code;
end;

function FrameLayout(Frame: PAVFrame): PAVChannelLayout;
var
  Offset: NativeUInt;
begin
  // Four size_t crop fields precede private_ref and ch_layout. Some
  // TRadioPlayer headers use Cardinal for size_t on Linux x86-64.
  Offset:=NativeUInt(@Frame^.ch_layout) - NativeUInt(Frame);
  Inc(Offset, 4 * (SizeOf(Pointer) - SizeOf(Frame^.crop_top)));
  Require((SizeOf(Pointer) = 8) AND (Offset = 384) AND (SizeOf(TAVChannelLayout) = 24),
    'Unsupported FFmpeg 8 frame layout');
  Result:=PAVChannelLayout(NativeUInt(Frame) + Offset);
end;

function TFFmpegAudioFactory.CreateConverter(Target: TMediaCodec): IMediaAudioConverter;
begin
  Result:=TConverter.Create(Target);
end;

constructor TConverter.Create(Target: TMediaCodec);
begin
  inherited Create;
  Require(Target IN [mcAAC, mcOpus], 'Invalid audio target');
  FTarget:=Target;
end;

procedure TConverter.Clear;
begin
  // On live disconnect the destination is already gone. Drain delayed
  // encoder packets locally and never carry them into the next generation.
  if FEncoding AND NOT FDone then
    if avcodec_send_frame(FEncoder, nil) >= 0 then
      while avcodec_receive_packet(FEncoder, FPacket) >= 0 do
        av_packet_unref(FPacket);
  FEncoding:=False;
  if FFifo <> nil then
    av_audio_fifo_free(FFifo);
  FFifo:=nil;
  swr_free(@FResampler);
  av_packet_free(@FPacket);
  av_frame_free(@FDecoded);
  av_frame_free(@FResampled);
  av_frame_free(@FFrame);
  avcodec_free_context(@FDecoder);
  avcodec_free_context(@FEncoder);
  FInput:=Default(TMediaTrack);
end;

destructor TConverter.Destroy;
begin
  Clear;
  inherited Destroy;
end;

function TConverter.NewFrame(Count: Integer): PAVFrame;
begin
  Result:=av_frame_alloc();
  Require(Result <> nil, 'Cannot allocate audio frame');
  try
    Result^.format:=Ord(FEncoder^.sample_fmt);
    Result^.nb_samples:=Count;
    Result^.sample_rate:=Rate;
    Check(av_channel_layout_copy(FrameLayout(Result), @FEncoder^.ch_layout));
    Check(av_frame_get_buffer(Result, 0));
  except
    av_frame_free(@Result);
    raise;
  end;
end;

procedure TConverter.Open(const Input: TMediaAccessUnit);
var
  Decoder, Encoder: PAVCodec;
  B: TBytes;
begin
  Clear;
  if FTarget = mcOpus then
  begin
    Decoder:=avcodec_find_decoder_by_name('aac');
    Encoder:=avcodec_find_encoder_by_name('libopus');
  end else
  begin
    Decoder:=avcodec_find_decoder_by_name('opus');
    Encoder:=avcodec_find_encoder_by_name('aac');
  end;
  Require((Decoder <> nil) AND (Encoder <> nil), 'FFmpeg audio codec unavailable');
  FDecoder:=avcodec_alloc_context3(Decoder);
  FEncoder:=avcodec_alloc_context3(Encoder);
  FPacket:=av_packet_alloc();
  FDecoded:=av_frame_alloc();
  Require((FDecoder <> nil) AND (FEncoder <> nil) AND (FDecoded <> nil) AND
    (FPacket <> nil), 'Cannot allocate audio converter');
  FInput:=Input.Track;
  Check(TRtmpFFmpegApi.LoadExtradata(FDecoder, FInput.Config.Bytes));
  FDecoder^.sample_rate:=FInput.ClockRate;
  FDecoder^.pkt_timebase.num:=1;
  FDecoder^.pkt_timebase.den:=1000000000;
  av_channel_layout_default(@FDecoder^.ch_layout, FInput.Channels);
  Check(avcodec_open2(FDecoder, Decoder, nil));
  FEncoder^.sample_rate:=Rate;
  FEncoder^.time_base.num:=1;
  FEncoder^.time_base.den:=Rate;
  FEncoder^.flags:=FEncoder^.flags OR AV_CODEC_FLAG_GLOBAL_HEADER;
  FEncoder^.bit_rate:=96000;
  av_channel_layout_default(@FEncoder^.ch_layout, 2);
  if FTarget = mcOpus then
    FEncoder^.sample_fmt:=AV_SAMPLE_FMT_FLT
  else
    FEncoder^.sample_fmt:=AV_SAMPLE_FMT_FLTP;
  Check(avcodec_open2(FEncoder, Encoder, nil));
  FEncoding:=True;
  Require((FEncoder^.frame_size >= 960) AND (FEncoder^.frame_size <= 1024) AND
    (DelaySamples >= 0) AND (DelaySamples <= 2048), 'Unsupported audio encoder delay');
  Require((FEncoder^.extradata_size > 0) AND (FEncoder^.extradata_size <= 4096),
    'Missing audio configuration');
  SetLength(B, FEncoder^.extradata_size);
  Move(FEncoder^.extradata^, B[0], Length(B));
  FOutput.Kind:=mkAudio;
  FOutput.Codec:=FTarget;
  FOutput.ClockRate:=Rate;
  FOutput.Channels:=2;
  FOutput.ID:=FInput.ID;
  Inc(FOutput.Revision);
  FOutput.Config:=MediaPayload(B);
  FFrame:=NewFrame(FEncoder^.frame_size);
  FResampled:=NewFrame(MaxSamples);
  FFifo:=av_audio_fifo_alloc(FEncoder^.sample_fmt, 2, MaxSamples);
  Require(FFifo <> nil, 'Cannot allocate audio queue');
  FStart:=Input.PTSNS;
  FSamples:=0;
  FWritten:=0;
  FGap:=Input.Discontinuity OR (FOutput.Revision > 1);
end;

function TConverter.DelaySamples: Integer;
begin
  if FEncoder = nil then
    Exit(0);
  Result:=FEncoder^.initial_padding;
end;

function TConverter.TimeNS(Samples: Int64): Int64;
begin
  Result:=FStart + (Samples DIV Rate) * 1000000000 + (Samples MOD Rate) * 1000000000 DIV Rate;
end;

procedure TConverter.ReadEncoded(var Units: TAudioUnits);
var
  N, Code: Integer;
  B: TBytes;
  D: TMediaAccessUnit;
begin
  repeat
    Code:=avcodec_receive_packet(FEncoder, FPacket);
    if (Code = AVERROR_EAGAIN) OR (Code = AVERROR_EOF) then
      Exit;
    Check(Code);
    N:=Length(Units);
    Require((N < MaxUnits) AND (FPacket^.size > 0) AND (FPacket^.size <= 8191),
      'Encoded audio budget exceeded');
    SetLength(B, FPacket^.size);
    Move(FPacket^.data^, B[0], Length(B));
    av_packet_unref(FPacket);
    D:=Default(TMediaAccessUnit);
    D.Track:=FOutput;
    D.Payload:=MediaPayload(B);
    D.PTSNS:=TimeNS(FWritten);
    D.DTSNS:=D.PTSNS;
    D.HasDTS:=True;
    D.ArrivalMS:=FArrival;
    D.Discontinuity:=FGap;
    FGap:=False;
    Inc(FWritten, FEncoder^.frame_size);
    D.DurationNS:=TimeNS(FWritten) - D.PTSNS;
    SetLength(Units, N + 1);
    Units[N]:=D;
  until False;
end;

procedure TConverter.Encode(var Units: TAudioUnits; Drain: Boolean);
var
  N: Integer;
begin
  repeat
    N:=av_audio_fifo_size(FFifo);
    if (N = 0) OR ((N < FEncoder^.frame_size) AND NOT Drain) then
      Exit;
    if N > FEncoder^.frame_size then
      N:=FEncoder^.frame_size;
    Check(av_frame_make_writable(FFrame));
    Require(av_audio_fifo_read(FFifo, PPointer(FFrame^.extended_data), N) = N, 'Audio queue underflow');
    FFrame^.nb_samples:=N;
    FFrame^.pts:=FSamples;
    Inc(FSamples, N);
    Check(avcodec_send_frame(FEncoder, FFrame));
    ReadEncoded(Units);
  until False;
end;

procedure TConverter.ReadDecoded(var Units: TAudioUnits);
var
  Code, N: Integer;
begin
  repeat
    Code:=avcodec_receive_frame(FDecoder, FDecoded);
    if (Code = AVERROR_EAGAIN) OR (Code = AVERROR_EOF) then
      Exit;
    Check(Code);
    Require((FDecoded^.nb_samples > 0) AND (FDecoded^.nb_samples <= 5760) AND
      (FDecoded^.sample_rate >= 8000) AND (FDecoded^.sample_rate <= 96000) AND
      (FrameLayout(FDecoded)^.nb_channels IN [1, 2]), 'Unsupported decoded audio');
    if FResampler = nil then
    begin
      FFormat:=FDecoded^.format;
      FChannels:=FrameLayout(FDecoded)^.nb_channels;
      FRate:=FDecoded^.sample_rate;
      Check(swr_alloc_set_opts2(@FResampler, @FEncoder^.ch_layout, FEncoder^.sample_fmt, Rate,
        FrameLayout(FDecoded), TAVSampleFormat(FFormat), FRate, 0, nil));
      Check(swr_init(FResampler));
    end;
    Require((FFormat = FDecoded^.format) AND (FChannels = FrameLayout(FDecoded)^.nb_channels) AND
      (FRate = FDecoded^.sample_rate), 'Unsignaled audio format change');
    N:=MaxSamples - av_audio_fifo_size(FFifo);
    Require(Check(swr_get_out_samples(FResampler, FDecoded^.nb_samples)) <= N, 'Audio queue full');
    N:=Check(swr_convert(FResampler, FResampled^.extended_data, N, FDecoded^.extended_data,
      FDecoded^.nb_samples));
    av_frame_unref(FDecoded);
    Require(av_audio_fifo_write(FFifo, PPointer(FResampled^.extended_data), N) = N, 'Audio queue overflow');
    Encode(Units, False);
  until False;
end;

function TConverter.Convert(const Input: TMediaAccessUnit): TAudioUnits;
begin
  Result:=nil;
  Require(NOT FDone AND Input.Track.Valid AND (Input.Track.Kind = mkAudio) AND
    (Input.Track.Codec <> FTarget) AND (Input.Track.Config.Size <= 4096) AND
    (Input.Payload <> nil) AND (Input.Payload.Size <= 8191), 'Invalid audio input');
  try
    if (Input.Track.Revision <> FInput.Revision) OR Input.Discontinuity then
      Open(Input);
    Require((Input.Track.Codec = FInput.Codec) AND (Input.Track.ClockRate = FInput.ClockRate) AND
      (Input.Track.Channels = FInput.Channels), 'Audio change requires new revision');
    FArrival:=Input.ArrivalMS;
    Check(TRtmpFFmpegApi.LoadPacketBytes(FPacket, Input.Payload.Bytes, 0, Input.Payload.Size,
      Input.PTSNS, Input.PTSNS, Input.DurationNS, False));
    Check(avcodec_send_packet(FDecoder, FPacket));
    av_packet_unref(FPacket);
    ReadDecoded(Result);
  except
    Clear;
    raise;
  end;
end;

function TConverter.Finish: TAudioUnits;
var
  N: Integer;
begin
  Result:=nil;
  if FDone OR (FDecoder = nil) then
    Exit;
  FDone:=True;
  Check(avcodec_send_packet(FDecoder, nil));
  ReadDecoded(Result);
  if FResampler <> nil then
  begin
    N:=Check(swr_convert(FResampler, FResampled^.extended_data,
      MaxSamples - av_audio_fifo_size(FFifo), nil, 0));
    Require(av_audio_fifo_write(FFifo, PPointer(FResampled^.extended_data), N) = N, 'Drain overflow');
  end;
  Encode(Result, True);
  Check(avcodec_send_frame(FEncoder, nil));
  ReadEncoded(Result);
end;

end.
