program StreamDesk;

uses
  Vcl.Forms, Vcl.XPMan, GatewayForm in 'GatewayForm.pas',
  GatewayRuntime in 'GatewayRuntime.pas',
  GatewayHttp in 'GatewayHttp.pas';

begin
  Application.Initialize;
  Application.MainFormOnTaskbar:=True;
  Application.Title:='TRTMP Stream Desk';
  Application.CreateForm(TGatewayForm, GatewayFormInstance);
  Application.Run;
end.
