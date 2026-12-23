# WebRTC provider evaluation

[Step 0](rtp-rtsp-webrtc-plan.md#step-0-prove-the-webrtc-backend) has a working
media probe. Keep libdatachannel as a candidate. The probe does not select a
production backend or implement HTTP signaling.

## Reproduce the probe

Build [WebRtcProviderProbe](../Tests/WebRtcProviderProbe.pas) with
`bash build-fpc.sh Tests/WebRtcProviderProbe.pas` or
`bash build-delphi.sh Tests/WebRtcProviderProbe.pas Win64`. Use a trusted,
absolute path to the exact [0.25.0 release](https://github.com/paullouisageneau/libdatachannel/releases/tag/v0.25.0).
The test uses the x64 C ABI and checks the 88-byte configuration record and
required exports. A different library with the same exports could have a
different ABI. Keep the binary outside source control.

Install Playwright Core 1.66.1 for Node 24 in a test directory and set
`NODE_PATH` to that directory's node_modules. Set `BROWSER_PATH` to an
H.264-capable Chromium browser. From the repository root, run one of these
commands using the native Node installation for the target system.

```text
node Tests/webrtc-provider-probe.cjs /absolute/path/Bin/linux/WebRtcProviderProbe /absolute/path/libdatachannel.so
node Tests/webrtc-provider-probe.cjs I:\Delphi\TRTMP\Bin\win64\WebRtcProviderProbe.exe C:\rtc\datachannel.dll
```

For Windows Edge with a Linux peer, pass `wsl.exe -d Gentoo --` before the
two absolute Linux paths. Run from a shared drive. The harness launches an
isolated browser, exchanges SDP in a disposable directory under Temp and
uses a synthetic tone and canvas without accessing a microphone or camera.
The Pascal test closes ten peers during offer setup, creates a fresh peer,
echoes raw RTP with remapped SSRCs, counts RTCP and closes during delivery.
The browser checks decoded frames, energy and the frequency of the return.

## Local results on 2026-12-23

| Target | Provider | Received Opus / H.264 / RTCP packets | Browser result at five seconds |
| --- | --- | --- | --- |
| Delphi 37 Win64 | Official x64 DLL | 300 / 121 / 26 | Edge decoded 100 frames and detected 445 Hz in the 440 Hz tone test |
| FPC 3.2.2 Linux x86-64 | Gentoo WSL release build | 299 / 121 / 26 | Edge decoded 100 frames and detected 445 Hz |

The Linux build used CMake with Ninja, Release, NO_TESTS, NO_EXAMPLES and
NO_WEBSOCKET enabled, bundled libjuice and libsrtp, system OpenSSL 3 and
the C++ runtime. The Windows test used the prebuilt release. Neither binary
is distributed here. Review MPL 2.0 and each bundled dependency's notices
before packaging. Missing library paths failed cleanly on both platforms.
As an incompatible-library check, the Linux probe rejected libm.so.6
and the Windows probe rejected version.dll at the first missing export.
The [gateway](webrtc-browser.md) rejected a mismatched fingerprint on
both systems. See the [client tests](webrtc-clients.md) for conditional
candidate updates and the isolated Linux TURN fixture.

## Decision still open

The [C API](https://libdatachannel.org/pages/reference.html) raw track path
leaves congestion response to the application. The echo probe is for local
testing. The gateway now includes an experimental [feedback and pacing
policy](rtp-engine.md#webrtc-feedback-policy). The [network tests](gateway-coverage.md)
exercise loss, duplicate suppression, consent expiry, forced TURN and
repeated teardown. The [optional Pion provider](webrtc-pion.md) adds
in-place ICE restart. Broader network qualification remains open. Keep the existing RTMP build independent.
