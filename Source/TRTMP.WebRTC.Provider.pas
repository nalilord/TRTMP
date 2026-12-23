unit TRTMP.WebRTC.Provider;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Core.Media;

type
  EWebRtc = class(Exception);
  TWebRtcState = (wsNew, wsConnecting, wsConnected, wsDisconnected, wsFailed, wsClosed);
  TWebRtcIceServers = array of string;

  IWebRtcRestartPeer = interface
    ['{9E78E3A4-55F4-4CE1-B728-8C633D096472}']
    function RestartOffer(TimeoutMS: Cardinal): string;
  end;

  IWebRtcTricklePeer = interface
    ['{16BF2D92-8C70-4147-BDBE-3EDCCC985BC7}']
    function BeginOffer: string;
    function GatheredDescription(TimeoutMS: Cardinal): string;
  end;

  // Each peer has a single owner thread. Receive returns authenticated RTP
  // or RTCP. Send takes plaintext packets for protection by the provider.
  IWebRtcPeer = interface
    ['{DF245E5D-2C08-4E91-8033-51E08DC3B818}']
    procedure AddTrack(Kind: TMediaKind; const MediaSDP: string);
    procedure SetRemote(const SDP: string; Offer: Boolean);
    procedure AddCandidate(const Mid, Candidate: string);
    function LocalDescription(Offer: Boolean; TimeoutMS: Cardinal): string;
    function State: TWebRtcState;
    function Receive(Kind: TMediaKind; out Wire: TBytes): Boolean;
    function Send(Kind: TMediaKind; const Wire: TBytes): Boolean;
    procedure Close;
  end;

  IWebRtcProvider = interface
    ['{B01A5CB8-B066-4D53-B444-9ADFC86BE9BC}']
    function CreatePeer(const Servers: TWebRtcIceServers; RelayOnly: Boolean): IWebRtcPeer;
  end;

implementation

end.
