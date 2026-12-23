unit TRTMP.Transport.Datagram;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$H+}
{$ENDIF}

interface

uses
  SysUtils, TRTMP.Transport;

type
  TDatagramStatus = (dsReceived, dsTimeout, dsTruncated, dsInterrupted, dsClosed, dsUnreachable);
  TDatagramEndpoint = TRtmpSocketEndpoint;

  // One receive owner. Interrupt and Close may be called from another thread.
  IDatagramSocket = interface
    ['{7422BCDA-DF39-4B84-9E31-81ECFC2064B2}']
    function LocalEndpoint: TDatagramEndpoint;
    procedure SendTo(const Destination: TDatagramEndpoint; const Data: TBytes);
    function ReceiveFrom(out Source: TDatagramEndpoint; out Data: TBytes;
      Capacity: Integer; TimeoutMS: Cardinal): TDatagramStatus;
    procedure Interrupt;
    procedure Close;
  end;

  IDatagramFactory = interface
    ['{84330DFF-F622-4053-B092-BE5FA913821B}']
    function Bind(const Local: TDatagramEndpoint): IDatagramSocket;
  end;

implementation

end.
