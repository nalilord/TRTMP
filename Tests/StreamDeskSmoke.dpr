program StreamDeskSmoke;

{$APPTYPE CONSOLE}

uses
  System.SysUtils, System.IOUtils, Winapi.Windows, Vcl.XPMan, Vcl.Forms,
  GatewayHttp in '..\Examples\GatewayHttp.pas',
  GatewayRuntime in '..\Examples\GatewayRuntime.pas',
  GatewayForm in '..\Examples\GatewayForm.pas';

procedure Test;
var
  Config: TGatewayConfig;
  Started: UInt64;
  Form: TGatewayForm;
  Seen, Live: Boolean;
  S: TGatewaySnapshot;
begin
  if NOT (ParamCount IN [4, 5]) then
    raise Exception.Create('Use the browser smoke runner with a provider path');
  Application.Initialize;
  Form:=TGatewayForm.Create(nil);
  try
    Config:=Default(TGatewayConfig);
    Config.Port:=StrToInt(ParamStr(4));
    Config.Token:=Trim(TFile.ReadAllText(ParamStr(2)));
    Config.Name:='test';
    Config.Audio:=True;
    if ParamStr(5) = 'obs' then
    begin
      Config.Input:=giObs;
      Config.InputValue:=IntToStr(Config.Port + 1);
      Config.Output:=goRtmp;
      Config.OutputValue:='rtmp://127.0.0.1:' + IntToStr(Config.Port + 2) + '/live/return';
      {$IFNDEF TRTMP_AUDIO_FFMPEG}
      Config.Audio:=False;
      {$ENDIF}
    end else if ParamStr(5) = 'rtsp' then
    begin
      Config.Input:=giRtsp;
      Config.InputValue:='rtsp://127.0.0.1:' + IntToStr(Config.Port + 1) + '/live/test';
      Config.Output:=goRtsp;
      Config.OutputValue:='rtsp://127.0.0.1:' + IntToStr(Config.Port + 1) + '/live/return';
    end else if ParamStr(5) = 'rtp' then
    begin
      Config.Input:=giRtp;
      Config.InputValue:=ParamStr(2) + '.sdp';
      Config.Output:=goRtp;
      Config.OutputValue:=IntToStr(Config.Port + 5);
      Config.Audio:=False;
    end;
    Form.TestStart(Config, ParamStr(1));
    Form.TestRoutes;
    WriteLn('Ready ', Config.Address);
    Flush(Output);
    Started:=GetTickCount64;
    Seen:=False;
    Live:=False;
    while Form.Selected.Worker <> nil do
    begin
      Application.ProcessMessages;
      S:=Form.Selected.Current;
      if S.Error <> '' then
        raise Exception.Create(S.Error);
      if NOT Live AND S.Live AND ((Config.Output <> goRtp) OR (S.SDP <> '')) then
      begin
        Live:=True;
        if Config.Output = goRtp then
          TFile.WriteAllText(ParamStr(2) + '.out.sdp', S.SDP, TEncoding.ASCII);
        WriteLn('Source live audio=', Ord(Config.Audio));
        Flush(Output);
      end;
      if NOT Seen AND (S.Viewers > 0) AND (S.Frames > 0) AND (S.Rate > 0) AND (Length(S.Peers) >= 1 + Ord(Config.Input = giBrowser)) then
      begin
        Seen:=True;
        WriteLn('Live frames=', S.Frames, ' rate=', S.Rate, ' viewers=', S.Viewers);
        Flush(Output);
      end;
      if GetTickCount64 - Started > 45000 then
        raise Exception.Create('Timed out waiting for browser shutdown');
      Sleep(5);
    end;
    if NOT Seen then
      raise Exception.Create('No live monitor sample');
    WriteLn('Stream Desk PASS sessions=', Length(Form.Selected.Current.Peers));
  finally
    Form.Free;
  end;
end;

begin
  try
    Test;
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ' ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
