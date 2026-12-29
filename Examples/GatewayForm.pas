unit GatewayForm;

interface

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.Generics.Collections,
  Vcl.Graphics, Vcl.Controls, Vcl.Forms, Vcl.StdCtrls, Vcl.ExtCtrls, Vcl.ComCtrls,
  GatewayRuntime, TRTMP.WebRTC.Provider;

type
  TDeskRoute = class
    Config: TGatewayConfig;
    Worker: TGatewayWorker;
    Current: TGatewaySnapshot;
    Stopping: Boolean;
    History: array[0..59] of Integer;
    LastPoint: UInt64;
    Log: TStringList;
    constructor Create;
    destructor Destroy; override;
    function Status: string;
    procedure Note(const Text: string);
  end;

  TGatewayForm = class(TForm)
  private
    FRoutes: TObjectList<TDeskRoute>;
    FActive: TDeskRoute;
    FProvider: IWebRtcProvider;
    FDll, FPage: string;
    FTimer: TTimer;
    FLoading, FClosing: Boolean;
    FList: TListBox;
    FName, FPort, FSource, FTarget, FUser, FPassword: TEdit;
    FInput, FOutput: TComboBox;
    FAudio: TCheckBox;
    FAdd, FRemove, FStart, FStop, FOpen, FToken, FCopy, FSDP, FSelect, FBrowse: TButton;
    FHeading, FBadge, FHelp, FUrl, FProviderLabel, FInputTitle, FOutputTitle, FNote: TLabel;
    FValues: array[0..3] of TLabel;
    FGraph: TPaintBox;
    FPeers: TListView;
    FLog: TListBox;
    function Px(Value: Integer): Integer;
    procedure Design;
    procedure AddRoute(Sender: TObject);
    procedure RemoveRoute(Sender: TObject);
    procedure StartRoute(Sender: TObject);
    procedure StopRoute(Sender: TObject);
    procedure SelectRoute(Sender: TObject);
    procedure EditRoute(Sender: TObject);
    procedure ActionClick(Sender: TObject);
    procedure Browse(Sender: TObject);
    procedure RefreshControls;
    procedure RefreshMonitor;
    procedure Tick(Sender: TObject);
    procedure DrawRoute(Control: TWinControl; Index: Integer; Rect: TRect; State: TOwnerDrawState);
    procedure DrawGraph(Sender: TObject);
    procedure CloseDesk(Sender: TObject; var CanClose: Boolean);
    function AnyRunning: Boolean;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;
    {$IFDEF STREAMDESK_TEST}
    procedure TestStart(const Config: TGatewayConfig; const LibraryPath: string);
    procedure TestRoutes;
    property Selected: TDeskRoute read FActive;
    {$ENDIF}
  end;

var
  GatewayFormInstance: TGatewayForm;

implementation

uses
  Winapi.ShellAPI, System.StrUtils, System.IOUtils, Vcl.Clipbrd, Vcl.Dialogs,
  TRTMP.WebRTC.Signaling, TRTMP.WebRTC.Provider.LibDataChannel;

const
  Ink = $00382918;
  Muted = $007E6856;
  Ocean = $00736A00;
  Navy = $00302617;
  Fog = $00F8F6F2;
  Mint = $00CEE967;
  Dim = $00D5BDAC;
  InputNames: array[TGatewayInput] of string = ('WebRTC / WHIP', 'OBS / RTMP', 'RTSP camera', 'RTP / UDP');
  OutputNames: array[TGatewayOutput] of string = ('Browser only', 'Browser + RTMP', 'Browser + RTSP', 'Browser + RTP');
  {$IFDEF TRTMP_AUDIO_FFMPEG}
  HasAudioBridge = True;
  {$ELSE}
  HasAudioBridge = False;
  {$ENDIF}

constructor TDeskRoute.Create;
begin
  inherited Create;
  Log:=TStringList.Create;
  Config.Audio:=True;
  Config.Token:=WebRtcToken;
end;

destructor TDeskRoute.Destroy;
begin
  Worker.Free;
  Log.Free;
  inherited Destroy;
end;

function TDeskRoute.Status: string;
begin
  if Stopping then
    Exit('Stopping');
  if Current.Error <> '' then
    Exit('Error');
  if Worker = nil then
    Exit('Offline');
  if NOT Current.Ready then
    Exit('Starting');
  Result:=Current.Source;
end;

procedure TDeskRoute.Note(const Text: string);
begin
  Log.Insert(0, FormatDateTime('hh:nn:ss', Now) + '    ' + Text);
  if Log.Count > 100 then
    Log.Delete(100);
end;

function TGatewayForm.Px(Value: Integer): Integer;
begin
  Result:=MulDiv(Value, CurrentPPI, 96);
end;

constructor TGatewayForm.Create(AOwner: TComponent);
var
  Folder: string;
begin
  inherited CreateNew(AOwner);
  FRoutes:=TObjectList<TDeskRoute>.Create(True);
  Folder:=ExtractFilePath(ParamStr(0));
  FDll:=Folder + 'datachannel.dll';
  FPage:=Folder + 'WebRtcGateway.html';
  if NOT FileExists(FPage) then
    FPage:=ExpandFileName(Folder + '..\..\Examples\WebRtcGateway.html');
  Design;
  AddRoute(nil);
  FTimer:=TTimer.Create(Self);
  FTimer.Interval:=250;
  FTimer.OnTimer:=Tick;
  OnCloseQuery:=CloseDesk;
end;

destructor TGatewayForm.Destroy;
begin
  if FTimer <> nil then
    FTimer.Enabled:=False;
  FRoutes.Free;
  FProvider:=nil;
  inherited Destroy;
end;

procedure TGatewayForm.Design;
const
  Captions: array[0..3] of string = ('Media rate', 'Video frames', 'Viewers', 'Max viewer RTT');
  Headers: array[0..6] of string = ('Role', 'State', 'Units', 'Packets', 'Video loss', 'RTT', 'Repairs');
  Widths: array[0..6] of Integer = (80, 148, 105, 110, 108, 94, 88);
var
  Side, Head, Config, Metrics, Monitor: TPanel;
  I: Integer;
  L: TLabel;

  function PanelOf(ParentControl: TWinControl; X, Y, W, H: Integer; Background: TColor): TPanel;
  begin
    Result:=TPanel.Create(Self);
    Result.Parent:=ParentControl;
    Result.ParentBackground:=False;
    Result.BevelOuter:=bvNone;
    Result.Color:=Background;
    Result.SetBounds(Px(X), Px(Y), Px(W), Px(H));
  end;

  function TextOf(P: TWinControl; const Text: string; X, Y, W, H, Size: Integer;
    Color: TColor; Bold: Boolean = False): TLabel;
  begin
    Result:=TLabel.Create(Self);
    Result.Parent:=P;
    Result.AutoSize:=False;
    Result.SetBounds(Px(X), Px(Y), Px(W), Px(H));
    Result.Font.Size:=Size;
    Result.Font.Color:=Color;
    if Bold then
      Result.Font.Style:=[fsBold];
    Result.ShowAccelChar:=False;
    Result.Caption:=Text;
    Result.Layout:=tlCenter;
    Result.EllipsisPosition:=epEndEllipsis;
  end;

  function ButtonOf(P: TWinControl; const Text: string; X, Y, W: Integer; Handler: TNotifyEvent): TButton;
  begin
    Result:=TButton.Create(Self);
    Result.Parent:=P;
    Result.SetBounds(Px(X), Px(Y), Px(W), Px(32));
    Result.Caption:=Text;
    Result.OnClick:=Handler;
  end;

  function Field(P: TWinControl; X, Y, W: Integer): TEdit;
  begin
    Result:=TEdit.Create(Self);
    Result.Parent:=P;
    Result.SetBounds(Px(X), Px(Y), Px(W), Px(27));
    Result.OnChange:=EditRoute;
  end;

  function Options(P: TWinControl; X, Y, W: Integer): TComboBox;
  begin
    Result:=TComboBox.Create(Self);
    Result.Parent:=P;
    Result.Style:=csDropDownList;
    Result.SetBounds(Px(X), Px(Y), Px(W), Px(28));
    Result.OnChange:=EditRoute;
  end;

begin
  Caption:='TRTMP  /  Stream Desk';
  Font.Name:='Segoe UI';
  Font.Size:=10;
  Font.Color:=Ink;
  Color:=Fog;
  DoubleBuffered:=True;
  Position:=poScreenCenter;
  ClientWidth:=Px(1112);
  ClientHeight:=Px(704);
  Constraints.MinWidth:=Width;
  Constraints.MinHeight:=Height;

  Side:=PanelOf(Self, 0, 0, 220, 704, Navy);
  Side.Anchors:=[akLeft, akTop, akBottom];
  TextOf(Side, 'TRTMP', 20, 12, 180, 34, 18, Mint, True);
  TextOf(Side, 'STREAM DESK', 21, 43, 175, 20, 9, Dim, True);
  TextOf(Side, 'ROUTES', 20, 92, 178, 21, 9, Dim, True);
  FList:=TListBox.Create(Self);
  FList.Parent:=Side;
  FList.SetBounds(Px(10), Px(123), Px(200), Px(362));
  FList.BorderStyle:=bsNone;
  FList.Style:=lbOwnerDrawFixed;
  FList.ItemHeight:=Px(58);
  FList.Color:=Navy;
  FList.OnDrawItem:=DrawRoute;
  FList.OnClick:=SelectRoute;
  FList.Anchors:=[akLeft, akTop, akBottom];
  FAdd:=ButtonOf(Side, '+  New route', 16, 491, 188, AddRoute);
  FRemove:=ButtonOf(Side, 'Remove route', 16, 531, 188, RemoveRoute);
  FAdd.Anchors:=[akLeft, akBottom];
  FRemove.Anchors:=FAdd.Anchors;
  L:=TextOf(Side, 'WEBRTC PROVIDER', 19, 592, 180, 18, 9, Dim, True);
  L.Anchors:=FAdd.Anchors;
  FProviderLabel:=TextOf(Side, '', 19, 615, 184, 20, 10, clWhite);
  FProviderLabel.Anchors:=FAdd.Anchors;
  FBrowse:=ButtonOf(Side, 'Choose DLL...', 16, 647, 188, Browse);
  FBrowse.Anchors:=FAdd.Anchors;

  Head:=PanelOf(Self, 220, 0, 892, 76, clWhite);
  Head.Anchors:=[akLeft, akTop, akRight];
  FHeading:=TextOf(Head, '', 24, 10, 410, 34, 16, Ink, True);
  FBadge:=TextOf(Head, '', 25, 42, 565, 23, 10, Ocean);
  FStart:=ButtonOf(Head, 'Start route', 632, 22, 111, StartRoute);
  FStop:=ButtonOf(Head, 'Stop', 753, 22, 113, StopRoute);
  FStart.Anchors:=[akRight, akTop];
  FStop.Anchors:=FStart.Anchors;

  Config:=PanelOf(Self, 242, 94, 848, 241, clWhite);
  Config.Anchors:=Head.Anchors;
  TextOf(Config, 'Route name', 20, 12, 144, 22, 9, Muted, True);
  TextOf(Config, 'Browser port', 189, 12, 110, 22, 9, Muted, True);
  TextOf(Config, 'Input', 314, 12, 206, 22, 9, Muted, True);
  TextOf(Config, 'Output', 581, 12, 210, 22, 9, Muted, True);
  FName:=Field(Config, 20, 37, 154);
  FName.MaxLength:=40;
  FPort:=Field(Config, 189, 37, 110);
  FPort.NumbersOnly:=True;
  FInput:=Options(Config, 314, 37, 250);
  FOutput:=Options(Config, 581, 37, 246);
  for I:=0 to 3 do
  begin
    FInput.Items.Add(InputNames[TGatewayInput(I)]);
    FOutput.Items.Add(OutputNames[TGatewayOutput(I)]);
  end;
  FInputTitle:=TextOf(Config, '', 20, 72, 388, 22, 9, Muted, True);
  FOutputTitle:=TextOf(Config, '', 432, 72, 388, 22, 9, Muted, True);
  FSource:=Field(Config, 20, 97, 394);
  FSelect:=ButtonOf(Config, '...', 369, 94, 45, Browse);
  FTarget:=Field(Config, 432, 97, 395);
  FUser:=Field(Config, 20, 132, 186);
  FUser.TextHint:='RTSP user (optional)';
  FPassword:=Field(Config, 214, 132, 200);
  FPassword.TextHint:='Password';
  FPassword.PasswordChar:='*';
  FAudio:=TCheckBox.Create(Self);
  FAudio.Parent:=Config;
  FAudio.SetBounds(Px(432), Px(133), Px(395), Px(23));
  FAudio.Caption:='Include Opus audio in the browser';
  FAudio.OnClick:=EditRoute;
  FHelp:=TextOf(Config, '', 20, 130, 394, 27, 9, Muted);
  PanelOf(Config, 20, 166, 807, 1, Fog);
  FUrl:=TextOf(Config, '', 20, 183, 270, 34, 11, Ocean, True);
  FCopy:=ButtonOf(Config, 'Copy URL', 296, 183, 158, ActionClick);
  FToken:=ButtonOf(Config, 'Copy token', 464, 183, 151, ActionClick);
  FOpen:=ButtonOf(Config, 'Open browser', 625, 183, 202, ActionClick);

  Metrics:=PanelOf(Self, 242, 351, 848, 92, clWhite);
  Metrics.Anchors:=Head.Anchors;
  for I:=0 to 3 do
  begin
    TextOf(Metrics, Captions[I], 20 + I * 154, 11, 144, 22, 10, Muted);
    FValues[I]:=TextOf(Metrics, '-', 20 + I * 154, 35, 149, 43, 16, Ink, True);
  end;
  FGraph:=TPaintBox.Create(Self);
  FGraph.Parent:=Metrics;
  FGraph.SetBounds(Px(642), Px(16), Px(185), Px(60));
  FGraph.Anchors:=[akLeft, akTop, akRight];
  FGraph.OnPaint:=DrawGraph;
  FGraph.Hint:='Media bitrate over the last 60 seconds';
  FGraph.ShowHint:=True;

  Monitor:=PanelOf(Self, 242, 459, 848, 225, clWhite);
  Monitor.Anchors:=[akLeft, akTop, akRight, akBottom];
  TextOf(Monitor, 'WebRTC sessions', 20, 8, 205, 26, 11, Ink, True);
  FNote:=TextOf(Monitor, '', 230, 9, 452, 25, 9, Muted);
  FNote.Alignment:=taRightJustify;
  FNote.Anchors:=Head.Anchors;
  FSDP:=ButtonOf(Monitor, 'Copy RTP SDP', 693, 3, 134, ActionClick);
  FSDP.Anchors:=[akTop, akRight];
  FPeers:=TListView.Create(Self);
  FPeers.Parent:=Monitor;
  FPeers.ViewStyle:=vsReport;
  FPeers.ReadOnly:=True;
  FPeers.RowSelect:=True;
  FPeers.DoubleBuffered:=True;
  FPeers.SetBounds(Px(20), Px(40), Px(807), Px(102));
  FPeers.Anchors:=Monitor.Anchors;
  for I:=0 to 6 do
    with FPeers.Columns.Add do
    begin
      Caption:=Headers[I];
      Width:=Px(Widths[I]);
    end;
  FLog:=TListBox.Create(Self);
  FLog.Parent:=Monitor;
  FLog.Color:=clWhite;
  FLog.Font.Size:=9;
  FLog.Font.Color:=Muted;
  FLog.BorderStyle:=bsNone;
  FLog.IntegralHeight:=False;
  FLog.SetBounds(Px(20), Px(151), Px(807), Px(62));
  FLog.Anchors:=[akLeft, akRight, akBottom];
end;

function TGatewayForm.AnyRunning: Boolean;
var
  R: TDeskRoute;
begin
  for R IN FRoutes do
    if R.Worker <> nil then
      Exit(True);
  Result:=False;
end;

procedure TGatewayForm.AddRoute(Sender: TObject);
var
  R, Other: TDeskRoute;
  N: Integer;
  Used: Boolean;
begin
  R:=TDeskRoute.Create;
  N:=0;
  repeat
    R.Config.Name:=IfThen(N = 0, 'test', 'test' + IntToStr(N + 1));
    R.Config.Port:=18881 + 10 * N;
    Used:=False;
    for Other IN FRoutes do
      if (Other.Config.Port = R.Config.Port) OR SameText(Other.Config.Name, R.Config.Name) then
        Used:=True;
    Inc(N);
  until NOT Used;
  R.Note('Start this route, copy its token, then open a browser tab for each publisher or viewer.');
  FRoutes.Add(R);
  FList.Items.Add(R.Config.Name);
  FList.ItemIndex:=FRoutes.Count - 1;
  SelectRoute(nil);
end;

procedure TGatewayForm.RemoveRoute(Sender: TObject);
var
  I: Integer;
begin
  if (FActive.Worker <> nil) OR (FRoutes.Count = 1) then
    Exit;
  I:=FList.ItemIndex;
  FActive:=nil;
  FList.Items.Delete(I);
  FRoutes.Delete(I);
  if I >= FRoutes.Count then
    Dec(I);
  FList.ItemIndex:=I;
  SelectRoute(nil);
end;

procedure TGatewayForm.SelectRoute(Sender: TObject);
begin
  if FList.ItemIndex < 0 then
    Exit;
  FActive:=FRoutes[FList.ItemIndex];
  FLoading:=True;
  try
    with FActive.Config do
    begin
      FName.Text:=FActive.Config.Name;
      FPort.Text:=IntToStr(Port);
      FInput.ItemIndex:=Ord(Input);
      FOutput.ItemIndex:=Ord(FActive.Config.Output);
      FSource.Text:=InputValue;
      FTarget.Text:=OutputValue;
      FUser.Text:=UserName;
      FPassword.Text:=Password;
      FAudio.Checked:=Audio;
    end;
  finally
    FLoading:=False;
  end;
  RefreshControls;
  RefreshMonitor;
end;

procedure TGatewayForm.EditRoute(Sender: TObject);
var
  C: TGatewayConfig;
begin
  if FLoading OR (FActive = nil) OR (FActive.Worker <> nil) then
    Exit;
  C:=FActive.Config;
  C.Name:=Trim(FName.Text);
  C.Port:=StrToIntDef(FPort.Text, 0);
  C.Input:=TGatewayInput(FInput.ItemIndex);
  C.Output:=TGatewayOutput(FOutput.ItemIndex);
  if C.Input <> giBrowser then
    C.InputValue:=Trim(FSource.Text);
  if C.Output <> goBrowser then
    C.OutputValue:=Trim(FTarget.Text);
  C.UserName:=FUser.Text;
  C.Password:=FPassword.Text;
  C.Audio:=FAudio.Checked;
  FLoading:=True;
  try
    if Sender = FInput then
    begin
      C.UserName:='';
      C.Password:='';
      FUser.Clear;
      FPassword.Clear;
      C.Audio:=(C.Input = giBrowser) OR ((C.Input = giObs) AND HasAudioBridge);
      FAudio.Checked:=C.Audio;
      case C.Input of
        giObs: C.InputValue:=IntToStr(C.Port + 1);
        giRtsp: C.InputValue:='rtsp://127.0.0.1:8554/live/test';
        else C.InputValue:='';
      end;
      FSource.Text:=C.InputValue;
    end;
    if Sender = FOutput then
    begin
      case C.Output of
        goBrowser: C.OutputValue:='';
        goRtmp: C.OutputValue:='rtmp://127.0.0.1:' + IntToStr(C.Port + 2) + '/live/browser';
        goRtsp: C.OutputValue:='rtsp://127.0.0.1:8554/live/return';
        goRtp: C.OutputValue:='5004';
      end;
      FTarget.Text:=C.OutputValue;
    end;
    FActive.Config:=C;
    FActive.Current:=Default(TGatewaySnapshot);
    FillChar(FActive.History, SizeOf(FActive.History), 0);
    FList.Invalidate;
    RefreshControls;
    RefreshMonitor;
  finally
    FLoading:=False;
  end;
end;

procedure TGatewayForm.RefreshControls;
const
  InputTitles: array[TGatewayInput] of string = ('WHIP endpoint', 'OBS listener port', 'RTSP address / TCP', 'Input SDP file');
  OutputTitles: array[TGatewayOutput] of string = ('WHEP endpoint', 'RTMP destination', 'RTSP destination / TCP', 'First RTP port on 127.0.0.1');
var
  Editable, Online, Obs, Loading: Boolean;
  C: TGatewayConfig;
begin
  C:=FActive.Config;
  Editable:=(FActive.Worker = nil) AND NOT FClosing;
  Online:=FActive.Current.Ready AND NOT FActive.Stopping AND NOT Editable;
  Obs:=C.Input = giObs;
  FHeading.Caption:=C.Path;
  FInputTitle.Caption:=InputTitles[C.Input];
  FOutputTitle.Caption:=OutputTitles[C.Output];
  Loading:=FLoading;
  FLoading:=True;
  try
    if C.Input = giBrowser then
      FSource.Text:=C.Address + 'whip/' + C.Path;
    if C.Output = goBrowser then
      FTarget.Text:=C.Address + 'whep/' + C.Path;
  finally
    FLoading:=Loading;
  end;
  FSource.ReadOnly:=NOT Editable OR (C.Input = giBrowser);
  FTarget.ReadOnly:=NOT Editable OR (C.Output = goBrowser);
  FName.ReadOnly:=NOT Editable;
  FPort.ReadOnly:=NOT Editable;
  FUser.ReadOnly:=NOT Editable;
  FPassword.ReadOnly:=NOT Editable;
  FSelect.Visible:=C.Input = giRtp;
  FSelect.Enabled:=Editable;
  if FSelect.Visible then
    FSource.Width:=Px(342)
  else
    FSource.Width:=Px(394);
  FUser.Visible:=C.Input = giRtsp;
  FPassword.Visible:=FUser.Visible;
  FHelp.Visible:=NOT FUser.Visible;
  case C.Input of
    giBrowser: FHelp.Caption:='Use Publish in one tab and Watch in another.';
    giObs: FHelp.Caption:='OBS server   rtmp://127.0.0.1:' + C.InputValue + '/live';
    giRtp: FHelp.Caption:='Loopback only. Send from each SDP port + 2.';
  end;
  FInput.Enabled:=Editable;
  FOutput.Enabled:=Editable;
  FAudio.Enabled:=Editable AND NOT (Obs AND NOT HasAudioBridge);
  FAudio.Caption:=IfThen(Obs AND NOT HasAudioBridge, 'Video only   /   AAC converter unavailable', 'Include Opus audio in the browser');
  FStart.Enabled:=Editable;
  FStop.Enabled:=(FActive.Worker <> nil) AND NOT FActive.Stopping;
  FAdd.Enabled:=(FRoutes.Count < 16) AND NOT FClosing;
  FRemove.Enabled:=Editable AND (FRoutes.Count > 1);
  FBrowse.Enabled:=NOT AnyRunning AND NOT FClosing;
  FProviderLabel.Caption:=IfThen(FileExists(FDll), ExtractFileName(FDll), 'Select datachannel.dll');
  FProviderLabel.Hint:=FDll;
  FProviderLabel.ShowHint:=True;
  FUrl.Caption:=C.Address;
  FOpen.Enabled:=Online;
  FToken.Enabled:=Online;
  FCopy.Enabled:=Online;
  if Obs then
    FCopy.Caption:='Copy OBS key'
  else
    FCopy.Caption:='Copy page URL';
  FSDP.Visible:=C.Output = goRtp;
  FSDP.Enabled:=Online AND (FActive.Current.SDP <> '');
end;

procedure TGatewayForm.StartRoute(Sender: TObject);
var
  C: TGatewayConfig;
  Other: TDeskRoute;
  HTML: string;
begin
  if FActive.Worker <> nil then
    Exit;
  try
    C:=FActive.Config;
    C.Validate;
    for Other IN FRoutes do
      if (Other <> FActive) AND ((Other.Config.Port = C.Port) OR SameText(Other.Config.Name, C.Name)) then
        raise Exception.Create('Each route needs a unique name and browser port.');
    if NOT FileExists(FPage) then
      raise Exception.Create('Place WebRtcGateway.html beside StreamDesk.exe.');
    HTML:=TFile.ReadAllText(FPage, TEncoding.UTF8);
    if NOT HTML.Contains('/*route-config*/null') then
      raise Exception.Create('Update WebRtcGateway.html to the Stream Desk version.');
    if FProvider = nil then
      FProvider:=LoadDataChannel(FDll);
    FActive.Current:=Default(TGatewaySnapshot);
    FActive.LastPoint:=0;
    FillChar(FActive.History, SizeOf(FActive.History), 0);
    FActive.Worker:=TGatewayWorker.Create(C, HTML, FProvider);
    FActive.Worker.Start;
    FActive.Note('Starting ' + C.Path + ' on port ' + IntToStr(C.Port));
  except
    on E: Exception do
    begin
      FActive.Current.Error:=E.Message;
      FActive.Note(E.Message);
    end;
  end;
  RefreshControls;
  RefreshMonitor;
end;

procedure TGatewayForm.StopRoute(Sender: TObject);
begin
  if FActive.Worker = nil then
    Exit;
  FActive.Stopping:=True;
  FActive.Worker.Terminate;
  RefreshControls;
  RefreshMonitor;
end;

procedure TGatewayForm.ActionClick(Sender: TObject);
var
  C: TGatewayConfig;
begin
  C:=FActive.Config;
  if Sender = FOpen then
  begin
    if ShellExecute(Handle, 'open', PChar(C.Address), nil, nil, SW_SHOWNORMAL) <= 32 then
      FActive.Note('Could not launch the default browser. Open the displayed address manually.');
    Exit;
  end;
  if Sender = FToken then
  begin
    Clipboard.AsText:=C.Token;
    FActive.Note('Token copied. Paste it into the browser page.');
  end else if (Sender = FCopy) AND (C.Input = giObs) then
  begin
    Clipboard.AsText:=C.StreamKey;
    FActive.Note('Stream key copied for OBS custom RTMP.');
  end else if Sender = FSDP then
  begin
    Clipboard.AsText:=FActive.Current.SDP;
    FActive.Note('RTP session description copied.');
  end else
  begin
    Clipboard.AsText:=C.Address;
    FActive.Note('Browser address copied.');
  end;
  RefreshMonitor;
end;

procedure TGatewayForm.Browse(Sender: TObject);
var
  Dialog: TOpenDialog;
begin
  Dialog:=TOpenDialog.Create(Self);
  try
    Dialog.Options:=[ofFileMustExist, ofNoChangeDir, ofPathMustExist];
    if Sender = FBrowse then
    begin
      Dialog.Title:='Choose a trusted x64 libdatachannel 0.25.0 library';
      Dialog.Filter:='WebRTC provider (*.dll)|*.dll';
    end else
      Dialog.Filter:='Session descriptions (*.sdp)|*.sdp|All files|*.*';
    if Dialog.Execute then
      if Sender = FBrowse then
      begin
        FProvider:=nil;
        FDll:=Dialog.FileName;
        RefreshControls;
      end else
        FSource.Text:=Dialog.FileName;
  finally
    Dialog.Free;
  end;
end;

procedure TGatewayForm.RefreshMonitor;
var
  I: Integer;
  Item: TListItem;
  Row: TPeerRow;
  S: TGatewaySnapshot;
begin
  S:=FActive.Current;
  FBadge.Font.Color:=Ocean;
  FBadge.Caption:=FActive.Status;
  if S.Error <> '' then
  begin
    FBadge.Font.Color:=$003024BD;
    FBadge.Caption:=S.Error;
  end else if S.Ready then
    FBadge.Caption:=FActive.Status + '     /     ' + S.Destination;
  FBadge.ShowHint:=True;
  FBadge.Hint:=FBadge.Caption;
  FNote.Caption:=S.Codecs;
  if S.Ready then
  begin
    FValues[0].Caption:=FormatFloat('#,##0', S.Rate) + ' kb/s';
    FValues[1].Caption:=FormatFloat('#,##0', S.Frames);
    FValues[2].Caption:=IntToStr(S.Viewers);
    FValues[3].Caption:='-';
    if S.RTT >= 0 then
      FValues[3].Caption:=IntToStr(S.RTT) + ' ms';
    FNote.Caption:=S.Codecs + '     /     ' + IntToStr(S.Gaps) + ' gaps     /     ' +
      IntToStr(S.Rejected) + ' rejected';
  end else
    for I:=0 to 3 do
      FValues[I].Caption:='-';
  FPeers.Items.BeginUpdate;
  try
    while FPeers.Items.Count > Length(S.Peers) do
      FPeers.Items.Delete(FPeers.Items.Count - 1);
    for I:=0 to High(S.Peers) do
    begin
      Row:=S.Peers[I];
      if I >= FPeers.Items.Count then
        Item:=FPeers.Items.Add
      else
        Item:=FPeers.Items[I];
      Item.Caption:=Row.Role;
      Item.SubItems.Clear;
      Item.SubItems.Add(Row.State);
      Item.SubItems.Add(Row.Media);
      Item.SubItems.Add(Row.Packets);
      Item.SubItems.Add(Row.Loss);
      Item.SubItems.Add(Row.RTT);
      Item.SubItems.Add(Row.Repairs);
    end;
  finally
    FPeers.Items.EndUpdate;
  end;
  if NOT FLog.Items.Equals(FActive.Log) then
    FLog.Items.Assign(FActive.Log);
  FList.Invalidate;
  FGraph.Invalidate;
end;

procedure TGatewayForm.Tick(Sender: TObject);
var
  R: TDeskRoute;
  Prev: TGatewaySnapshot;
  Changed: Boolean;
  TickMS: UInt64;
begin
  Changed:=False;
  TickMS:=GetTickCount64;
  for R IN FRoutes do
    if R.Worker <> nil then
    begin
      Prev:=R.Current;
      R.Current:=R.Worker.Snapshot;
      if R.Worker.Finished then
      begin
        R.Current:=R.Worker.Snapshot;
        FreeAndNil(R.Worker);
        R.Stopping:=False;
        if R.Current.Error <> '' then
          R.Note(R.Current.Error)
        else
          R.Note('Stopped. Route resources released.');
        R.Current.Ready:=False;
        R.Current.Live:=False;
        R.Current.Peers:=nil;
        R.Current.SDP:='';
        Changed:=True;
      end else
      begin
        if Prev.Ready <> R.Current.Ready then
        begin
          R.Note('Browser page ready at ' + R.Config.Address);
          Changed:=True;
        end;
        if Prev.Live <> R.Current.Live then
          R.Note(IfThen(R.Current.Live, 'Receiving ' + R.Current.Codecs, 'Media stopped'));
        if Prev.Viewers <> R.Current.Viewers then
          R.Note('Connected viewers   ' + IntToStr(R.Current.Viewers));
        if Prev.Destination <> R.Current.Destination then
          R.Note(R.Current.Destination);
        if Prev.Rejected <> R.Current.Rejected then
          R.Note('Session rejected. Check the token, stream and codec settings.');
        if Prev.SDP <> R.Current.SDP then
          Changed:=True;
        if R.Current.Ready AND (TickMS - R.LastPoint >= 1000) then
        begin
          Move(R.History[1], R.History[0], SizeOf(R.History) - SizeOf(Integer));
          R.History[High(R.History)]:=R.Current.Rate;
          R.LastPoint:=TickMS;
        end;
      end;
    end;
  if Changed then
    RefreshControls;
  if Changed OR AnyRunning then
    RefreshMonitor;
  if FClosing AND NOT AnyRunning then
  begin
    FTimer.Enabled:=False;
    Close;
  end;
end;

procedure TGatewayForm.CloseDesk(Sender: TObject; var CanClose: Boolean);
var
  R: TDeskRoute;
begin
  CanClose:=NOT AnyRunning;
  if CanClose then
    Exit;
  FClosing:=True;
  for R IN FRoutes do
    if R.Worker <> nil then
    begin
      R.Stopping:=True;
      R.Worker.Terminate;
    end;
  RefreshControls;
end;

procedure TGatewayForm.DrawRoute(Control: TWinControl; Index: Integer; Rect: TRect; State: TOwnerDrawState);
var
  R: TDeskRoute;
  C: TCanvas;
  Dot: TColor;
  Bounds: TRect;
  Line: string;
begin
  if (Index < 0) OR (Index >= FRoutes.Count) then
    Exit;
  R:=FRoutes[Index];
  C:=FList.Canvas;
  C.Brush.Color:=Navy;
  if odSelected IN State then
    C.Brush.Color:=$00544933;
  C.FillRect(Rect);
  Dot:=Muted;
  if R.Current.Error <> '' then
    Dot:=$00818AF6
  else if R.Current.Live then
    Dot:=Mint
  else if R.Worker <> nil then
    Dot:=$0057B8FA;
  C.Pen.Color:=Dot;
  C.Brush.Color:=Dot;
  C.Ellipse(Px(12), Rect.Top + Px(17), Px(21), Rect.Top + Px(26));
  C.Brush.Style:=bsClear;
  C.Font.Assign(Font);
  C.Font.Style:=[fsBold];
  C.Font.Color:=clWhite;
  Bounds:=Rect;
  Bounds.Left:=Px(31);
  Inc(Bounds.Top, Px(10));
  Dec(Bounds.Right, Px(8));
  Line:=R.Config.Path;
  DrawText(C.Handle, PChar(Line), -1, Bounds, DT_SINGLELINE OR DT_END_ELLIPSIS OR DT_NOPREFIX);
  C.Font.Style:=[];
  C.Font.Color:=Dim;
  C.Font.Size:=9;
  Inc(Bounds.Top, Px(21));
  Line:=R.Status;
  if R.Current.Live then
    Line:=Line + '   /   ' + IntToStr(R.Current.Viewers) + ' watching';
  DrawText(C.Handle, PChar(Line), -1, Bounds, DT_SINGLELINE OR DT_END_ELLIPSIS);
  C.Brush.Style:=bsSolid;
end;

procedure TGatewayForm.DrawGraph(Sender: TObject);
var
  I, Peak, X, Y, W, H: Integer;
  C: TCanvas;
begin
  if FActive = nil then
    Exit;
  C:=FGraph.Canvas;
  W:=FGraph.Width - 1;
  H:=FGraph.Height - 3;
  Peak:=1;
  for I IN FActive.History do
    if I > Peak then
      Peak:=I;
  C.Pen.Color:=$00EBE8DE;
  for I:=0 to 3 do
  begin
    C.MoveTo(0, 1 + I * H DIV 3);
    C.LineTo(W, 1 + I * H DIV 3);
  end;
  C.Pen.Color:=Ocean;
  C.Pen.Width:=Px(2);
  for I:=0 to High(FActive.History) do
  begin
    X:=MulDiv(W, I, High(FActive.History));
    Y:=H + 1 - MulDiv(H, FActive.History[I], Peak);
    if I = 0 then
      C.MoveTo(X, Y)
    else
      C.LineTo(X, Y);
  end;
  C.Pen.Width:=1;
end;

{$IFDEF STREAMDESK_TEST}
procedure TGatewayForm.TestRoutes;
var
  Original: TDeskRoute;

  procedure WaitReady(Ready: Boolean);
  var
    Deadline: UInt64;
  begin
    Deadline:=GetTickCount64 + 4000;
    repeat
      Tick(nil);
      if FActive.Current.Error <> '' then
        raise Exception.Create(FActive.Current.Error);
      if (Ready AND FActive.Current.Ready) OR (NOT Ready AND (FActive.Worker = nil)) then
        Exit;
      Sleep(10);
    until GetTickCount64 >= Deadline;
    raise Exception.Create('Route transition timed out');
  end;

begin
  WaitReady(True);
  Original:=FActive;
  FAdd.Click;
  FPort.Text:=IntToStr(Original.Config.Port);
  FStart.Click;
  if (FActive.Worker <> nil) OR (FActive.Current.Error = '') then
    raise Exception.Create('Duplicate browser port accepted');
  FPort.Text:=IntToStr(Original.Config.Port + 10);
  FStart.Click;
  WaitReady(True);
  FStop.Click;
  WaitReady(False);
  FStart.Click;
  WaitReady(True);
  FStop.Click;
  WaitReady(False);
  FRemove.Click;
  if (FActive <> Original) OR NOT FActive.Current.Ready OR NOT FOpen.Enabled then
    raise Exception.Create('Second route affected the first route');
end;

procedure TGatewayForm.TestStart(const Config: TGatewayConfig; const LibraryPath: string);
begin
  FDll:=LibraryPath;
  FActive.Config.Token:=Config.Token;
  FName.Text:=Config.Name;
  FPort.Text:=IntToStr(Config.Port);
  FInput.ItemIndex:=Ord(Config.Input);
  EditRoute(FInput);
  FOutput.ItemIndex:=Ord(Config.Output);
  EditRoute(FOutput);
  if Config.Input <> giBrowser then
    FSource.Text:=Config.InputValue;
  if Config.Output <> goBrowser then
    FTarget.Text:=Config.OutputValue;
  FAudio.Checked:=Config.Audio;
  EditRoute(FAudio);
  FStart.Click;
end;
{$ENDIF}

end.
