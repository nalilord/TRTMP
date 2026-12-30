#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN_SOCKET_TESTS=1
RUN_DELPHI=1
RUN_FFMPEG=1
RUN_SFML=1
RUN_SOAK=0

usage() {
  cat <<'EOF'
Usage: ./smoke-test.sh [options]

Options:
  --skip-socket   Build everything, but skip socket-based runtime tests.
  --skip-delphi   Skip Delphi Win64 compile checks.
  --skip-ffmpeg   Skip optional FFmpeg decoder/preview checks.
  --skip-sfml     Skip optional SFML preview builds.
  --with-soak     Run the configurable 60-second FFmpeg ingest soak.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-socket)
      RUN_SOCKET_TESTS=0
      ;;
    --skip-delphi)
      RUN_DELPHI=0
      ;;
    --skip-ffmpeg)
      RUN_FFMPEG=0
      RUN_SFML=0
      ;;
    --skip-sfml)
      RUN_SFML=0
      ;;
    --with-soak)
      RUN_SOAK=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'Unknown option: %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

cd "$ROOT"

printf '== Code style ==\n'
Tools/check-code-style.sh
Tools/check-unit-names.sh

build_fpc_examples=(
  Tests/MediaRouteLifetimeSmoke.pas
  Tests/MediaBridgeSmoke.pas
  Tests/RtpPacketSmoke.pas
  Tests/RtpSessionSmoke.pas
  Tests/DatagramSmoke.pas
  Tests/RtspProtocolSmoke.pas
  Examples/RtspRelayConsole.pas
  Examples/RtspServerConsole.pas
  Examples/RtpLoopbackConsole.pas
  Tests/WebRtcSignalingSmoke.pas
  Tests/WebRtcClientProbe.pas
  Tests/WebRtcProviderProbe.pas
  Tests/WebRtcLifetimeSmoke.pas
  Tests/ControlCancellationSmoke.pas
  Examples/WebRtcGatewayConsole.pas
  Examples/RtmpAmf0Smoke.pas
  Examples/RtmpFlvSmoke.pas
  Examples/RtmpCodecInteropProbe.pas
  Examples/RtmpCodecRelayProbe.pas
  Examples/RtmpGatewayConsole.pas
  Examples/RtmpGraphGatewayConsole.pas
  Examples/RtmpIngestConsole.pas
  Examples/RtmpRestreamConsole.pas
  Examples/RtmpPlayConsole.pas
  Examples/RtmpApiErgonomicsSmoke.pas
  Examples/RtmpBufferSmoke.pas
  Examples/RtmpChunkReassemblerSmoke.pas
  Examples/RtmpAnalyzerSmoke.pas
  Examples/RtmpAnalyzerEnhancedSmoke.pas
  Examples/RtmpClientSmoke.pas
  Tests/RtmpClientDrainSmoke.pas
  Tests/RtmpTransportBufferSmoke.pas
  Examples/RtmpClientReconnectSmoke.pas
  Examples/RtmpClientRejectSmoke.pas
  Examples/RtmpClientTimestampSmoke.pas
  Examples/RtmpExtendedTimestampSmoke.pas
  Examples/RtmpDeliveryAccountingSmoke.pas
  Examples/RtmpClientReconnectLiveEdgeSmoke.pas
  Examples/RtmpServerHardeningSmoke.pas
  Examples/RtmpServerCommandFlowSmoke.pas
  Examples/RtmpServerPublishEventSmoke.pas
  Examples/RtmpServerLatencyStatsSmoke.pas
  Examples/RtmpServerSmallBudgetSmoke.pas
  Examples/RtmpRelayPolicySmoke.pas
  Examples/RtmpPipelineSmoke.pas
  Examples/RtmpLiveSourceSwitcherSmoke.pas
  Examples/RtmpPlayReconnectSmoke.pas
  Examples/RtmpTlsTransportSmoke.pas
)

runtime_local=(
  ./Bin/linux/MediaRouteLifetimeSmoke
  ./Bin/linux/MediaBridgeSmoke
  ./Bin/linux/RtpPacketSmoke
  ./Bin/linux/RtpSessionSmoke
  ./Bin/linux/RtspProtocolSmoke
  ./Bin/linux/WebRtcSignalingSmoke
  ./Bin/linux/RtmpAmf0Smoke
  ./Bin/linux/RtmpFlvSmoke
  ./Bin/linux/RtmpApiErgonomicsSmoke
  ./Bin/linux/RtmpBufferSmoke
  ./Bin/linux/RtmpChunkReassemblerSmoke
  ./Bin/linux/RtmpAnalyzerSmoke
  ./Bin/linux/RtmpAnalyzerEnhancedSmoke
  ./Bin/linux/RtmpClientDrainSmoke
)

runtime_socket=(
  ./Bin/linux/ControlCancellationSmoke
  ./Bin/linux/DatagramSmoke
  ./Bin/linux/RtmpTransportBufferSmoke
  ./Bin/linux/RtmpClientSmoke
  ./Bin/linux/RtmpClientReconnectSmoke
  ./Bin/linux/RtmpClientRejectSmoke
  ./Bin/linux/RtmpClientTimestampSmoke
  ./Bin/linux/RtmpExtendedTimestampSmoke
  ./Bin/linux/RtmpDeliveryAccountingSmoke
  ./Bin/linux/RtmpClientReconnectLiveEdgeSmoke
  ./Bin/linux/RtmpServerHardeningSmoke
  ./Bin/linux/RtmpServerCommandFlowSmoke
  ./Bin/linux/RtmpServerPublishEventSmoke
  ./Bin/linux/RtmpServerLatencyStatsSmoke
  ./Bin/linux/RtmpServerSmallBudgetSmoke
  ./Bin/linux/RtmpRelayPolicySmoke
  ./Bin/linux/RtmpPipelineSmoke
  ./Bin/linux/RtmpLiveSourceSwitcherSmoke
  ./Bin/linux/RtmpPlayReconnectSmoke
)

printf '== FPC build matrix ==\n'
for project in "${build_fpc_examples[@]}"; do
  printf 'BUILD %s\n' "$project"
  ./build-fpc.sh "$project"
done

if [[ "$RUN_FFMPEG" -eq 1 ]]; then
  printf '== Optional FFmpeg builds ==\n'
  ./build-fpc.sh Tests/AudioConverterSmoke.pas --with-ffmpeg
  ./build-fpc.sh Examples/RtmpDecoderSmoke.pas --with-ffmpeg
  ./build-fpc.sh Examples/RtmpEnhancedDecoderProbe.pas --with-ffmpeg
  ./build-fpc.sh Examples/RtmpEnhancedPreviewProbe.pas --with-ffmpeg
  ./build-fpc.sh Examples/RtmpPreviewCallbackConsole.pas --with-ffmpeg
  if [[ "$RUN_SFML" -eq 1 ]]; then
    ./build-fpc.sh Examples/RtmpSfmlRenderDemo.pas --with-ffmpeg --with-sfml-linux
    ./build-fpc.sh Examples/RtmpLivePreview.pas --with-ffmpeg --with-sfml-linux
  fi
fi

printf '== Local runtime smokes ==\n'
for exe in "${runtime_local[@]}"; do
  printf 'RUN %s\n' "$exe"
  "$exe"
done

if [[ "$RUN_FFMPEG" -eq 1 ]]; then
  printf 'RUN ./Bin/linux/RtmpDecoderSmoke\n'
  ./Bin/linux/RtmpDecoderSmoke
  bash Tests/audio-converter-smoke.sh
fi

if [[ "$RUN_SOCKET_TESTS" -eq 1 ]]; then
  printf '== Socket runtime smokes ==\n'
  for exe in "${runtime_socket[@]}"; do
    printf 'RUN %s\n' "$exe"
    "$exe"
  done
  printf 'RUN Tests/tls-transport-smoke.sh\n'
  Tests/tls-transport-smoke.sh
  if [[ "$RUN_FFMPEG" -eq 1 ]]; then
    printf 'RUN Tests/ffmpeg-rtmps-integration.sh\n'
    Tests/ffmpeg-rtmps-integration.sh
    if [[ "$RUN_SOAK" -eq 1 ]]; then
      printf 'RUN Tests/ffmpeg-ingest-soak.sh\n'
      Tests/ffmpeg-ingest-soak.sh
    fi
  fi
else
  printf '== Socket runtime smokes skipped ==\n'
fi

if [[ "$RUN_DELPHI" -eq 1 ]]; then
  printf '== Delphi Win64 compile checks ==\n'
  ./build-delphi.sh Tests/MediaRouteLifetimeSmoke.pas Win64
  ./build-delphi.sh Tests/MediaBridgeSmoke.pas Win64
  ./build-delphi.sh Tests/RtpPacketSmoke.pas Win64
  ./build-delphi.sh Tests/RtpSessionSmoke.pas Win64
  ./build-delphi.sh Tests/DatagramSmoke.pas Win64
  ./build-delphi.sh Tests/RtspProtocolSmoke.pas Win64
  ./build-delphi.sh Examples/RtspRelayConsole.pas Win64
  ./build-delphi.sh Examples/RtspServerConsole.pas Win64
  ./build-delphi.sh Examples/RtpLoopbackConsole.pas Win64
  ./build-delphi.sh Tests/WebRtcSignalingSmoke.pas Win64
  ./build-delphi.sh Tests/WebRtcClientProbe.pas Win64
  ./build-delphi.sh Tests/WebRtcProviderProbe.pas Win64
  ./build-delphi.sh Tests/WebRtcLifetimeSmoke.pas Win64
  ./build-delphi.sh Tests/ControlCancellationSmoke.pas Win64
  ./build-delphi.sh Examples/WebRtcGatewayConsole.pas Win64
  ./build-delphi.sh Examples/StreamDesk.dpr Win64
  ./build-delphi.sh Tests/StreamDeskSmoke.dpr Win64 -DSTREAMDESK_TEST
  ./build-delphi.sh Examples/RtmpAmf0Smoke.pas Win64
  ./build-delphi.sh Examples/RtmpFlvSmoke.pas Win64
  ./build-delphi.sh Examples/RtmpCodecInteropProbe.pas Win64
  ./build-delphi.sh Examples/RtmpCodecRelayProbe.pas Win64
  ./build-delphi.sh Examples/RtmpAnalyzerEnhancedSmoke.pas Win64
  ./build-delphi.sh Examples/RtmpApiErgonomicsSmoke.pas Win64
  ./build-delphi.sh Examples/RtmpClientSmoke.pas Win64
  ./build-delphi.sh Tests/RtmpClientDrainSmoke.pas Win64
  ./build-delphi.sh Tests/RtmpTransportBufferSmoke.pas Win64
  ./build-delphi.sh Examples/RtmpExtendedTimestampSmoke.pas Win64
  ./build-delphi.sh Examples/RtmpDeliveryAccountingSmoke.pas Win64
  ./build-delphi.sh Examples/RtmpPlayReconnectSmoke.pas Win64
  ./build-delphi.sh Examples/RtmpGatewayConsole.pas Win64
  ./build-delphi.sh Examples/RtmpGraphGatewayConsole.pas Win64
  ./build-delphi.sh Examples/RtmpPlayConsole.pas Win64
  ./build-delphi.sh Examples/RtmpTlsTransportSmoke.pas Win64
  if [[ "$RUN_SOCKET_TESTS" -eq 1 ]]; then
    printf 'RUN Tests/tls-schannel-smoke.sh\n'
    Tests/tls-schannel-smoke.sh
  fi
  if [[ "$RUN_FFMPEG" -eq 1 ]]; then
    ./build-delphi.sh Examples/RtmpDecoderSmoke.pas Win64 --with-ffmpeg
    ./build-delphi.sh Tests/AudioConverterSmoke.pas Win64 --with-ffmpeg
    ./build-delphi.sh Examples/RtmpEnhancedDecoderProbe.pas Win64 --with-ffmpeg
    ./build-delphi.sh Examples/RtmpEnhancedPreviewProbe.pas Win64 --with-ffmpeg
    ./build-delphi.sh Examples/RtmpPreviewCallbackConsole.pas Win64 --with-ffmpeg
    if [[ "$RUN_SFML" -eq 1 ]]; then
      ./build-delphi.sh Examples/RtmpLivePreview.pas Win64 --with-ffmpeg --with-sfml
    fi
  fi
else
  printf '== Delphi Win64 compile checks skipped ==\n'
fi

printf 'Smoke test matrix completed successfully.\n'
