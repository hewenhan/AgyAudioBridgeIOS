# AgyAudioBridgeIOS 项目上下文（`AGENTS.md`）

## 架构与协议
- **纯两层架构**：iOS 端 `AgyAudioBridge` 作为 TCP 服务端监听单端口（默认 `0.0.0.0:4714`，可切换为 `127.0.0.1:4714`）；客户端 `agy` 通过 `export ANTIGRAVITY_MIC=<iPhone-IP>:4714` 直连。
- **`JETSKI-AUDIO/1` 双向协议**：
  - 录麦：无握手头直连 → `160ms` 后持续推送 `16kHz / 1ch / s16le` PCM（每包 `640 B / 20ms`）。
  - 播音：发 `JETSKI-AUDIO/1 speaker rate=<Hz>\n` → 回 `\nJETSKI-AUDIO/1 OK\n` → 5 字节帧头（`1B 类型 + 4B u32 LE 长度 <= 1 MiB`），`'A'` 为 PCM、`'C'` 为即时打断清空。
- **状态接口**：`:4716` 只读 JSON（跟随监听地址，含运行态、路由、AEC 与计数）。

## 音频管道
- 单一共享 `AVAudioEngine` + `AVAudioPlayerNode` + `inputNode.setVoiceProcessingEnabled(true)`（`VoiceProcessingIO` 硬件回声消除与降噪）。
- `AVAudioSession` 使用 `.playAndRecord` + `.voiceChat` + `[.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]`，支持外放/有线/AirPods 自动路由及 `UIBackgroundModes: audio` 后台保活。

## 构建与分发
- 由 `project.yml`（XcodeGen）与 `.github/workflows/build-ios.yml` 在 GitHub Actions `macos-latest` 自动产出未签名 `AgyAudioBridge-iOS-unsigned.ipa`。
- 安装到 iPhone 需通过 SideStore / AltStore / Sideloadly / 开发者证书签名。
