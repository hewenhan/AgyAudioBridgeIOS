# AgyAudioBridgeIOS 项目上下文（`AGENTS.md`）

## 架构与协议
- **纯两层架构**：iOS 端 `AgyAudioBridge` 作为 TCP 服务端监听单端口（默认 `0.0.0.0:4714`，可切换为 `127.0.0.1:4714`）；客户端 `agy` 通过 `export ANTIGRAVITY_MIC=<iPhone-IP>:4714` 直连。
- **`JETSKI-AUDIO/1` 双向协议**：
  - 录麦：无握手头直连 → `160ms` 后持续推送 `16kHz / 1ch / s16le` PCM（每包 `640 B / 20ms`，启用声纹门禁时经恒定延迟 FIFO 过滤）。
  - 播音：发 `JETSKI-AUDIO/1 speaker rate=<Hz>\n` → 回 `\nJETSKI-AUDIO/1 OK\n` → 5 字节帧头（`1B 类型 + 4B u32 LE 长度 <= 1 MiB`），`'A'` 为 PCM、`'C'` 为即时打断清空。
- **状态接口**：`:4716` 只读 JSON（跟随监听地址，含运行态、路由、AEC、计数与声纹字段 `vpReady`/`vpEnabled`/`vpProfiles`/`vpTemplates`/`vpThreshold`/`vpLogs`）。

## 音频与端侧声纹管道（v2.0）
- **硬件音频**：单一共享 `AVAudioEngine` + `AVAudioPlayerNode` + `VoiceProcessingIO` 硬件回声消除与降噪；支持 `.playAndRecord` + `.voiceChat` + `[.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]` 及 `UIBackgroundModes: audio` 后台保活。
- **端侧声纹（`VoiceprintEngine.swift`）**：纯 Swift Kaldi 80 维 Fbank（Povey 窗 + 512 点 FFT + 句级 CMN + 自适应静音裁剪）+ 静态链接 `onnxruntime-objc` (`~> 1.20.0`) 运行内置 `Resources/campplus_zh_en.onnx`（3D-Speaker CAM++），支持 5 场景套组录入与 `Documents/voiceprints.json` 持久化。
- **恒定延迟 FIFO 门禁（`VoiceprintGate.swift`）**：固定 34 帧（680ms）前瞻队列 + 18 帧（360ms）已放行历史上下文，严格 1 进 1 出（`640B -> 640B`），后台线程异步打分，非本人帧替换为等长静音零字节。

## 构建与分发
- 由 `project.yml`（XcodeGen）、`Podfile`（CocoaPods `onnxruntime-objc`）与 `.github/workflows/build-ios.yml` 在 GitHub Actions `macos-latest` 自动产出未签名 `AgyAudioBridge.ipa` 及 SideStore 源 `sidestore-source.json`。
- 安装到 iPhone 需通过 SideStore / AltStore / Sideloadly / 开发者证书签名。
