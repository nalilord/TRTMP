program MediaRouteLifetimeSmoke;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ELSE}
  {$APPTYPE CONSOLE}
{$ENDIF}

uses
  {$IFDEF FPC}cthreads,{$ENDIF}
  SysUtils, TRTMP.Core.Media, TRTMP.Core.Routing;

type
  TPolicy = class(TInterfacedObject, IMediaAuthorizer)
    function Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
  end;

function TPolicy.Allow(Action: TMediaAction; const Path, Credential: string): Boolean;
begin
  if Credential = 'exception' then
    raise Exception.Create('Authorization unavailable');
  Result:=(Path = 'live/one') AND (((Action = maPublish) AND (Credential = 'writer')) OR
    ((Action = maRead) AND (Credential = 'reader')));
end;

procedure Check(OK: Boolean; const Msg: string);
begin
  if NOT OK then
    raise Exception.Create(Msg);
end;

function Payload(Value: Byte): IMediaPayload;
var
  B: TBytes;
begin
  SetLength(B, 2);
  B[0]:=Value;
  Result:=MediaPayload(B);
  B[0]:=0;
  B:=Result.Bytes;
  Check(B[0] = Value, 'Mutable input');
  B[0]:=0;
  Check(Result.Bytes[0] = Value, 'Mutable export');
end;

procedure Expect(const Reader: IMediaSubscription; Kind: TMediaEventKind; Value: Integer = -1);
var
  E: TMediaEvent;
begin
  Check(Reader.Read(E), 'Missing event');
  Check(E.Kind = Kind, Format('Expected %d got %d', [Ord(Kind), Ord(E.Kind)]));
  if Value >= 0 then
    Check(E.Data.Payload.Bytes[0] = Value, 'Wrong frame');
end;

procedure Test;
var
  Router: TMediaRouter;
  Config: TMediaRouteConfig;
  P, Replacement: IMediaPublisher;
  Fast, Slow, Late: IMediaSubscription;
  Data: TMediaAccessUnit;
  E: TMediaEvent;

  procedure Push(Value: Byte; Key: Boolean);
  begin
    Data.Payload:=Payload(Value);
    Data.Keyframe:=Key;
    Check(P.Publish(Data), 'Publish failed');
  end;

begin
  Config:=TMediaRouteConfig.CreateDefault;
  Config.MaxUnits:=3;
  Config.MaxBytes:=8;
  Config.KeyframeWaitMS:=15;
  Config.MaxAgeMS:=150;
  Router:=TMediaRouter.Create(Config, TPolicy.Create);
  try
    Check(Router.Reserve('live/one', 'exception') = nil, 'Authorization exception');
    Check(Router.Reserve('live/one', 'reader') = nil, 'Writer permissions');
    Check(MediaRoutePath('/live/../one') = '', 'Traversal');
    P:=Router.Reserve('/live/one?token=secret', 'writer');
    Check(P <> nil, 'Reserve');
    Check(Router.Reserve('live/one', 'writer') = nil, 'Duplicate accepted');
    Check(Router.Subscribe('live/one', 'writer') = nil, 'Read permissions');
    Data:=Default(TMediaAccessUnit);
    Data.Track.Kind:=mkVideo;
    Data.Track.Codec:=mcH264;
    Data.Track.Config:=Payload(99);
    Data.Track.Revision:=1;
    Data.Track.ClockRate:=90000;
    Check(P.Configure(Data.Track), 'Configure');
    Fast:=Router.Subscribe('live/one', 'reader');
    Slow:=Router.Subscribe('live/one', 'reader');
    Push(1, True);
    Expect(Fast, meStart);
    Expect(Fast, meConfig);
    Expect(Fast, meUnit, 1);
    Expect(Slow, meStart);
    Expect(Slow, meConfig);
    Expect(Slow, meUnit, 1);
    Push(2, False);
    Expect(Fast, meUnit, 2);
    Push(3, False);
    Expect(Fast, meUnit, 3);
    Push(4, False);
    Expect(Fast, meUnit, 4);
    Push(5, False);
    Expect(Fast, meUnit, 5);
    Check((P.Stats.Bytes = 8) AND (P.Stats.Evicted = 2), 'Budget');
    Late:=Router.Subscribe('live/one', 'reader');
    Expect(Late, meStart);
    Expect(Late, meConfig);
    Check(NOT Late.Read(E), 'Evicted keyframe');
    Expect(Slow, meGap);
    Expect(Slow, meConfig);
    Check(NOT Slow.Read(E), 'Delivered delta after gap');
    Check(P.TakeKeyframeRequest AND NOT P.TakeKeyframeRequest, 'Keyframe request');
    Sleep(25);
    Expect(Late, meTimeout);
    Push(6, True);
    Expect(Fast, meUnit, 6);
    Expect(Slow, meUnit, 6);
    Inc(Data.Track.Revision);
    Check(P.Configure(Data.Track), 'Reconfigure');
    Expect(Fast, meGap);
    Expect(Fast, meConfig);
    Push(7, False);
    Check(NOT Fast.Read(E), 'Stale IDR');
    Push(8, True);
    Expect(Fast, meUnit, 8);
    Sleep(170);
    Check(P.Stats.Units = 0, 'Expired media');
    Router.Release('live/one', P.Generation);
    Replacement:=Router.Reserve('live/one', 'writer');
    Router.Release('live/one', P.Generation);
    Check(NOT P.Publish(Data), 'Stale publisher');
    Check(Replacement.Configure(Data.Track), 'Stale release');
    Expect(Slow, meEnd);
    Check(NOT Slow.Read(E), 'Duplicate end');
    Late:=Router.Subscribe('live/one', 'reader');
    Expect(Late, meStart);
  finally
    Router.Free;
  end;
  Expect(Late, meEnd);
end;

begin
  Test;
  WriteLn('Media route lifetime PASS');
end.
