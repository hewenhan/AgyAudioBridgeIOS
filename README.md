# AgyAudioBridgeIOS

iOS native audio & on-device voiceprint bridge for Antigravity CLI (`agy`), implementing the bidirectional `JETSKI-AUDIO/1` (`ANTIGRAVITY_MIC`) TCP protocol with Apple `VoiceProcessingIO` hardware AEC/NS and on-device 3D-Speaker CAM++ speaker verification.

## Features (v2.0)
- **Single-port bidirectional `JETSKI-AUDIO/1` TCP server** (default `0.0.0.0:4714`):
  - Mic stream: `16kHz / mono / s16le` (`640 B / 20ms` chunks)
  - Speaker stream: dynamic sample rate (`rate=24000`, etc.) with `'A'` PCM frames and `'C'` instant barge-in clear
- **On-Device 3D-Speaker CAM++ Voiceprint Gate**:
  - Pure Swift Kaldi 80-dim Fbank + bundled `campplus_zh_en.onnx` via `onnxruntime-objc` (ARM64, 100% offline)
  - **Constant-delay FIFO lookahead gate** (`680ms` fixed delay, `360ms` verified history context, strict 1-in 1-out `640B` pacing, non-user frames replaced with exact-length silence)
  - **5-scenario guided enrollment wizard** (日常 / 轻声 / 急促 / 感叹 / 中英), single-clip quick enroll (4s), live test (1.6s), and persistent JSON store (`Documents/voiceprints.json`)
- **Hardware AEC & Noise Suppression**: shared `AVAudioEngine` + `VoiceProcessingIO` (`.playAndRecord`, `.voiceChat`, `.allowBluetooth`, `.defaultToSpeaker`)
- **Background & Lock-Screen Continuity**: `UIBackgroundModes: audio`
- **Status Telemetry**: read-only JSON endpoint on `:4716` (including `vpReady`, `vpEnabled`, `vpProfiles`, `vpTemplates`, `vpThreshold`, `vpLogs`)
- **Zero-Mac Cloud Build**: GitHub Actions (`macos-latest`) + `XcodeGen` + `CocoaPods` builds `AgyAudioBridge.ipa` and publishes `sidestore-source.json` automatically on every push.

## Quick Start
1. **Recommended (SideStore one-tap OTA updates, no USB needed after SideStore setup)**:
   - Open SideStore on iPhone → **Sources** → `+` → add:
     ```
     https://github.com/hewenhan/AgyAudioBridgeIOS/releases/download/latest/sidestore-source.json
     ```
   - Install **AudioBridge** directly inside SideStore; future pushes auto-update via one tap.
2. Or download `AgyAudioBridge.ipa` from [Releases (`latest`)](https://github.com/hewenhan/AgyAudioBridgeIOS/releases/tag/latest) or the **Actions** tab and sign manually.
3. Open **AudioBridge** on iPhone, grant Microphone & Local Network permissions, enroll your voiceprint via **套组录入 (5场景)**, and tap **启动 AudioBridge 服务**.
4. On your Linux/macOS host running `agy`:
   ```bash
   export ANTIGRAVITY_MIC=<iPhone-WiFi-IP>:4714
   ```
