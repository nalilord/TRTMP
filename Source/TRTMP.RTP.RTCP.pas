unit TRTMP.RTP.RTCP;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils;

type
  TRtcpKind = (rkSenderReport, rkReceiverReport, rkCName, rkBye, rkNack, rkPli);
  TRtcpBlock = record
    SSRC, HighestSequence, Jitter, LSR, DLSR: UInt32;
    FractionLost: Byte;
    Lost: Integer;
  end;

  TRtcpMessage = record
    Kind: TRtcpKind;
    SSRC, MediaSSRC: UInt32;
    NTP: UInt64;
    Timestamp, Packets, Octets: UInt32;
    Reports: array of TRtcpBlock;
    CName: string;
    PID, Mask: Word;
    function Encode: TBytes;
  end;
  TRtcpMessages = array of TRtcpMessage;
  TRtpRandom = function: UInt32;

  // Fixed two-member unicast session, one sender. Times are monotonic ms.
  TRtcpSchedule = class
  private
    FCName: string;
    FNextMS: UInt64;
    FRandom: TRtpRandom;
    FAverage, FBandwidth: Double;
    FOverhead: Integer;
    FClosed: Boolean;
    procedure Schedule(NowMS: UInt64; First: Boolean);
  public
    constructor Create(NowMS: UInt64; const CName: string; SessionBitrate: UInt32;
      OverheadBytes: Integer; RandomSource: TRtpRandom);
    procedure NotePacket(Size: Integer);
    function Due(NowMS: UInt64): Boolean;
    function Emit(NowMS: UInt64; const Report: TRtcpMessage; Bye: Boolean = False): TBytes;
    property NextMS: UInt64 read FNextMS;
  end;

// Supports compound and negotiated reduced-size RTCP. Unknown types are skipped.
function ParseRtcp(const Wire: TBytes; out Messages: TRtcpMessages): Boolean;
function RtcpCompound(const Report: TRtcpMessage; const CName: string; Bye: Boolean = False): TBytes;
function RtcpRoundTripMS(CompactNow: UInt32; const Report: TRtcpBlock): Integer;

implementation

uses
  TRTMP.RTP.Packet, TRTMP.Core.Bytes;

constructor TRtcpSchedule.Create(NowMS: UInt64; const CName: string; SessionBitrate: UInt32;
  OverheadBytes: Integer; RandomSource: TRtpRandom);
begin
  inherited Create;
  if NOT Assigned(RandomSource) OR (SessionBitrate = 0) OR (CName = '') OR
    (Length(RtmpStringToUtf8Bytes(CName)) > 255) OR (OverheadBytes < 0) OR
    (OverheadBytes > 65535) then
    raise EArgumentException.Create('Invalid RTCP scheduling parameters');
  FRandom:=RandomSource;
  FCName:=CName;
  FOverhead:=OverheadBytes;
  FBandwidth:=SessionBitrate * 0.05 / 8;
  FAverage:=128 + FOverhead;
  Schedule(NowMS, True);
end;

procedure TRtcpSchedule.Schedule(NowMS: UInt64; First: Boolean);
var
  Interval, Minimum, Jitter: Double;
begin
  Minimum:=5000;
  if First then
    Minimum:=Minimum / 2;
  Interval:=2000 * FAverage / FBandwidth;
  if Interval < Minimum then
    Interval:=Minimum;
  Jitter:=0.5 + FRandom() / 4294967296.0;
  FNextMS:=NowMS + UInt64(Round(Interval * Jitter / 1.21828));
end;

procedure TRtcpSchedule.NotePacket(Size: Integer);
begin
  if (Size < 4) OR (Size > 65535) then
    raise ERangeError.Create('Invalid RTCP packet size');
  FAverage:=(15 * FAverage + Size + FOverhead) / 16;
end;

function TRtcpSchedule.Due(NowMS: UInt64): Boolean;
begin
  Result:=NOT FClosed AND (NowMS >= FNextMS);
end;

function TRtcpSchedule.Emit(NowMS: UInt64; const Report: TRtcpMessage; Bye: Boolean): TBytes;
begin
  Result:=nil;
  if FClosed OR (NOT Bye AND NOT Due(NowMS)) then
    Exit;
  Result:=RtcpCompound(Report, FCName, Bye);
  NotePacket(Length(Result));
  FClosed:=Bye;
  if NOT Bye then
    Schedule(NowMS, False);
end;

function RtcpRoundTripMS(CompactNow: UInt32; const Report: TRtcpBlock): Integer;
var
  Delta: Int64;
begin
  Result:=-1;
  if Report.LSR = 0 then
    Exit;
  Delta:=(Int64(CompactNow) - Report.LSR - Report.DLSR) AND $FFFFFFFF;
  if Delta < $80000000 then
    Result:=(Delta * 1000 + 32768) DIV 65536;
end;

function TRtcpMessage.Encode: TBytes;
var
  P, I: Integer;
  Name: TBytes;
begin
  Result:=nil;
  if Length(Reports) > 31 then
    raise ERangeError.Create('Too many RTCP report blocks');
  case Kind of
    rkSenderReport, rkReceiverReport:
      begin
        P:=8;
        if Kind = rkSenderReport then
          P:=28;
        SetLength(Result, P + Length(Reports) * 24);
        Result[0]:=$80 OR Length(Reports);
        Result[1]:=200 + Ord(Kind = rkReceiverReport);
        if Kind = rkSenderReport then
        begin
          RtpWrite32(Result, 8, NTP SHR 32);
          RtpWrite32(Result, 12, UInt32(NTP AND $FFFFFFFF));
          RtpWrite32(Result, 16, Timestamp);
          RtpWrite32(Result, 20, Packets);
          RtpWrite32(Result, 24, Octets);
        end;
        for I:=0 to High(Reports) do
        begin
          if (Reports[I].Lost < -8388608) OR (Reports[I].Lost > 8388607) then
            raise ERangeError.Create('RTCP loss outside signed 24-bit range');
          RtpWrite32(Result, P, Reports[I].SSRC);
          RtpWrite32(Result, P + 4, (UInt32(Reports[I].FractionLost) SHL 24) OR
            UInt32(Reports[I].Lost AND $FFFFFF));
          RtpWrite32(Result, P + 8, Reports[I].HighestSequence);
          RtpWrite32(Result, P + 12, Reports[I].Jitter);
          RtpWrite32(Result, P + 16, Reports[I].LSR);
          RtpWrite32(Result, P + 20, Reports[I].DLSR);
          Inc(P, 24);
        end;
      end;
    rkCName:
      begin
        Name:=RtmpStringToUtf8Bytes(CName);
        if (Length(Name) = 0) OR (Length(Name) > 255) then
          raise ERangeError.Create('Invalid CNAME length');
        SetLength(Result, ((Length(Name) + 14) DIV 4) * 4);
        Result[0]:=$81;
        Result[1]:=202;
        Result[8]:=1;
        Result[9]:=Length(Name);
        Move(Name[0], Result[10], Length(Name));
      end;
    rkBye:
      begin
        SetLength(Result, 8);
        Result[0]:=$81;
        Result[1]:=203;
      end;
    rkNack, rkPli:
      begin
        SetLength(Result, 12 + 4 * Ord(Kind = rkNack));
        Result[0]:=$81;
        Result[1]:=205 + Ord(Kind = rkPli);
        RtpWrite32(Result, 8, MediaSSRC);
        if Kind = rkNack then
        begin
          RtpWrite16(Result, 12, PID);
          RtpWrite16(Result, 14, Mask);
        end;
      end;
  end;
  RtpWrite16(Result, 2, Length(Result) DIV 4 - 1);
  RtpWrite32(Result, 4, SSRC);
end;

function RtcpCompound(const Report: TRtcpMessage; const CName: string; Bye: Boolean): TBytes;
var
  M: TRtcpMessage;
  W: TRtmpByteWriter;
begin
  if NOT (Report.Kind IN [rkSenderReport, rkReceiverReport]) then
    raise EArgumentException.Create('Expected RTCP report');
  M:=Default(TRtcpMessage);
  M.SSRC:=Report.SSRC;
  M.Kind:=rkCName;
  M.CName:=CName;
  W:=TRtmpByteWriter.Create;
  try
    W.WriteBytes(Report.Encode);
    W.WriteBytes(M.Encode);
    if Bye then
    begin
      M.Kind:=rkBye;
      W.WriteBytes(M.Encode);
    end;
    Result:=W.ToBytes;
  finally
    W.Free;
  end;
end;

function ParseRtcp(const Wire: TBytes; out Messages: TRtcpMessages): Boolean;
var
  Parsed: TRtcpMessages;
  M: TRtcpMessage;
  Count, Offset, P, Limit, Next, Format, PT, I, N, Item, Packets: Integer;

  function Add: Boolean;
  begin
    Result:=Count < 256;
    if Result then
    begin
      if Count = Length(Parsed) then
        SetLength(Parsed, Count * 2 + 1);
      Parsed[Count]:=M;
      Inc(Count);
    end;
  end;

begin
  Messages:=nil;
  Result:=False;
  if (Length(Wire) < 4) OR (Length(Wire) > 65535) OR (Length(Wire) MOD 4 <> 0) then
    Exit;
  Offset:=0;
  Count:=0;
  Packets:=0;
  while Offset < Length(Wire) do
  begin
    Inc(Packets);
    if (Packets > 128) OR (Wire[Offset] SHR 6 <> 2) then
      Exit;
    Format:=Wire[Offset] AND 31;
    PT:=Wire[Offset + 1];
    if (PT < 192) OR (PT > 223) then
      Exit;
    Next:=Offset + 4 * (Integer(RtpRead16(Wire, Offset + 2)) + 1);
    if Next > Length(Wire) then
      Exit;
    Limit:=Next;
    P:=Offset + 4;
    if (Wire[Offset] AND 32) <> 0 then
    begin
      N:=Wire[Next - 1];
      if (Next <> Length(Wire)) OR (N = 0) OR (N MOD 4 <> 0) OR (N > Limit - P) then
        Exit;
      Dec(Limit, N);
    end;
    M:=Default(TRtcpMessage);
    case PT of
      200, 201:
        begin
          if Limit - P < 4 + 20 * Ord(PT = 200) + 24 * Format then
            Exit;
          M.SSRC:=RtpRead32(Wire, P);
          Inc(P, 4);
          if PT = 200 then
          begin
            M.Kind:=rkSenderReport;
            M.NTP:=(UInt64(RtpRead32(Wire, P)) SHL 32) OR RtpRead32(Wire, P + 4);
            M.Timestamp:=RtpRead32(Wire, P + 8);
            M.Packets:=RtpRead32(Wire, P + 12);
            M.Octets:=RtpRead32(Wire, P + 16);
            Inc(P, 20);
          end else
            M.Kind:=rkReceiverReport;
          SetLength(M.Reports, Format);
          for I:=0 to Format - 1 do
          begin
            M.Reports[I].SSRC:=RtpRead32(Wire, P);
            M.Reports[I].FractionLost:=Wire[P + 4];
            N:=RtpRead32(Wire, P + 4) AND $FFFFFF;
            if N >= $800000 then
              Dec(N, $1000000);
            M.Reports[I].Lost:=N;
            M.Reports[I].HighestSequence:=RtpRead32(Wire, P + 8);
            M.Reports[I].Jitter:=RtpRead32(Wire, P + 12);
            M.Reports[I].LSR:=RtpRead32(Wire, P + 16);
            M.Reports[I].DLSR:=RtpRead32(Wire, P + 20);
            Inc(P, 24);
          end;
          if NOT Add then
            Exit;
        end;
      202:
        begin
          M.Kind:=rkCName;
          for I:=1 to Format do
          begin
            if Limit - P < 5 then
              Exit;
            M.SSRC:=RtpRead32(Wire, P);
            Inc(P, 4);
            repeat
              if P >= Limit then
                Exit;
              Item:=Wire[P];
              Inc(P);
              if Item = 0 then
                Break;
              if P >= Limit then
                Exit;
              N:=Wire[P];
              Inc(P);
              if N > Limit - P then
                Exit;
              if Item = 1 then
              begin
                M.CName:=RtmpUtf8BytesToString(Copy(Wire, P, N));
                if (N = 0) OR NOT Add then
                  Exit;
              end;
              Inc(P, N);
            until False;
            while P MOD 4 <> 0 do
            begin
              if (P >= Limit) OR (Wire[P] <> 0) then
                Exit;
              Inc(P);
            end;
          end;
          if P <> Limit then
            Exit;
        end;
      203:
        begin
          M.Kind:=rkBye;
          if Format * 4 > Limit - P then
            Exit;
          for I:=1 to Format do
          begin
            M.SSRC:=RtpRead32(Wire, P);
            if NOT Add then
              Exit;
            Inc(P, 4);
          end;
          if (P < Limit) AND (Wire[P] > Limit - P - 1) then
            Exit;
        end;
      205, 206:
        begin
          if Limit - P < 8 then
            Exit;
          M.SSRC:=RtpRead32(Wire, P);
          M.MediaSSRC:=RtpRead32(Wire, P + 4);
          Inc(P, 8);
          if Format = 1 then
            if PT = 206 then
            begin
              M.Kind:=rkPli;
              if (P <> Limit) OR NOT Add then
                Exit;
            end else
            begin
              M.Kind:=rkNack;
              if P = Limit then
                Exit;
              while P < Limit do
              begin
                M.PID:=RtpRead16(Wire, P);
                M.Mask:=RtpRead16(Wire, P + 2);
                if NOT Add then
                  Exit;
                Inc(P, 4);
              end;
            end;
        end;
    end;
    Offset:=Next;
  end;
  SetLength(Parsed, Count);
  Messages:=Parsed;
  Result:=True;
end;

end.
