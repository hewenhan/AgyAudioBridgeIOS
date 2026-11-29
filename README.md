# AgyAudioBridgeIOS

iOS native audio bridge for Antigravity CLI (`agy`), implementing the bidirectional `JETSKI-AUDIO/1` (`ANTIGRAVITY_MIC`) TCP protocol with Apple `VoiceProcessingIO` hardware AEC/NS and background audio support.

## Features (v1.0)
- **Single-port bidirectional `JETSKI-AUDIO/1` TCP server** (default `0.0.0.0:4714`):
  - Mic stream: `16kHz / mono / s16le` (`640 B / 20ms` chunks)
  - Speaker stream: dynamic sample rate (`rate=24000`, etc.) with `'A'` PCM frames and `'C'` instant barge-in clear
- **Hardware AEC & Noise Suppression**: shared `AVAudioEngine` + `VoiceProcessingIO` (`.playAndRecord`, `.voiceChat`, `.allowBluetooth`, `.defaultToSpeaker`)
- **Background & Lock-Screen Continuity**: `UIBackgroundModes: audio`
- **Status Telemetry**: read-only JSON endpoint on `:4716`
- **Zero-Mac Cloud Build**: GitHub Actions (`macos-latest`) + `XcodeGen` builds `AgyAudioBridge-iOS-unsigned.ipa` automatically on every push.

## Quick Start
1. **Recommended (SideStore one-tap OTA updates, no USB needed after SideStore setup)**:
   - Open SideStore on iPhone → **Sources** → `+` → add:
     ```
     https://github.com/hewenhan/AgyAudioBridgeIOS/releases/download/latest/sidestore-source.json
     ```
   - Install **AudioBridge** directly inside SideStore; future pushes auto-update via one tap.
2. Or download `AgyAudioBridge.ipa` from [Releases (`latest`)](https://github.com/hewenhan/AgyAudioBridgeIOS/releases/tag/latest) or the **Actions** tab and sign manually.
3. Open **AudioBridge** on iPhone, grant Microphone & Local Network permissions, and tap **启动 AudioBridge 服务**.
4. On your Linux/macOS host running `agy`:
   ```bash
   export ANTIGRAVITY_MIC=<iPhone-WiFi-IP>:4714
   ```
