import SwiftUI
import UIKit

private struct VoiceprintScenario {
    let tag: String
    let sceneTitle: String
    let promptLine: String
}

private let kVoiceprintScenarios: [VoiceprintScenario] = [
    VoiceprintScenario(
        tag: "日常",
        sceneTitle: "场景 1/5 · 日常自然说（放松、正常语速）",
        promptLine: "今天天气不错，先帮我看看这段代码有没有什么问题。"
    ),
    VoiceprintScenario(
        tag: "轻声",
        sceneTitle: "场景 2/5 · 低沉 / 轻声（小声、放松气声）",
        promptLine: "稍微小声一点，晚上别吵到别人，你听得清吗。"
    ),
    VoiceprintScenario(
        tag: "急促",
        sceneTitle: "场景 3/5 · 快速 / 急促（语速快、咬字紧）",
        promptLine: "等一下先停，别改那个文件，直接帮我把服务重启一遍！"
    ),
    VoiceprintScenario(
        tag: "感叹",
        sceneTitle: "场景 4/5 · 吐槽 / 感叹（音调抬高、有起伏）",
        promptLine: "我靠，这什么情况啊？怎么又把游戏里的声音收进去了！"
    ),
    VoiceprintScenario(
        tag: "中英",
        sceneTitle: "场景 5/5 · 中英混说技术词（贴合写代码日常）",
        promptLine: "把 Android 端的 ONNX 模型和 Antigravity 的日志一起查一下。"
    ),
]

struct ContentView: View {
    @StateObject private var server = AudioBridgeServer()
    @State private var portText: String = "\(AudioBridgeServer.defaultPort)"
    @State private var feedbackText: String = ""
    @State private var feedbackIsError: Bool = false

    // Card 2: Voiceprint UI state
    @State private var vpNameText: String = "me"
    @State private var vpActionResult: String = ""
    @State private var vpActionColor: Color = Color(red: 0.35, green: 0.65, blue: 1.0)
    @State private var vpBusy: Bool = false
    @State private var vpCaptureProgress: Double = 0.0

    // 5-scenario guided wizard state
    @State private var wizardOpen: Bool = false
    @State private var wizardStep: Int = 0
    @State private var wizardTargetName: String = "me"
    @State private var wizardSlots: [VoiceprintEngine.Template?] = Array(repeating: nil, count: kVoiceprintScenarios.count)

    private let bgColor = Color(red: 0.05, green: 0.07, blue: 0.09)
    private let cardColor = Color(red: 0.09, green: 0.11, blue: 0.13)
    private let innerBoxColor = Color(red: 0.05, green: 0.07, blue: 0.09)
    private let accentBlue = Color(red: 0.35, green: 0.65, blue: 1.0)
    private let accentGreen = Color(red: 0.25, green: 0.73, blue: 0.31)
    private let accentRed = Color(red: 0.97, green: 0.32, blue: 0.29)
    private let accentYellow = Color(red: 0.89, green: 0.70, blue: 0.25)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerSection
                statusAndAddressCard
                audioAndServiceCard
                voiceprintCard
                logsCard
            }
            .padding(16)
        }
        .background(bgColor.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            portText = "\(server.listenPort)"
            server.refreshIPs()
            server.refreshVoiceprintState()
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("AgyAudioBridge · iOS")
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(.white)
            Text("JETSKI-AUDIO/1 · VoiceProcessingIO 硬件 AEC · 3D-Speaker CAM++ 端侧声纹门禁")
                .font(.system(size: 12))
                .foregroundColor(.gray)
        }
    }

    private var statusAndAddressCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 10, height: 10)
                Text(statusHeadline)
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundColor(statusDotColor)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("监听地址: \(server.displayAddress)  (\(server.lanEnabled ? "局域网 0.0.0.0" : "仅本机 127.0.0.1"))")
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .foregroundColor(accentGreen)

                Text(server.exportCommand)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundColor(accentBlue)
                    .textSelection(.enabled)

                HStack(spacing: 10) {
                    Button {
                        UIPasteboard.general.string = server.exportCommand
                        feedbackIsError = false
                        feedbackText = "已复制: \(server.exportCommand)"
                    } label: {
                        Text("复制配置命令")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color(red: 0.12, green: 0.44, blue: 0.92))
                            .foregroundColor(.white)
                            .cornerRadius(8)
                    }

                    Button {
                        server.refreshIPs()
                        feedbackIsError = false
                        let ipList = server.lanIPs.isEmpty ? "未检测到 Wi-Fi IP" : server.lanIPs.joined(separator: ", ")
                        feedbackText = "已刷新本机 IP: \(ipList)"
                    } label: {
                        Text("刷新 IP")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Color(white: 0.2))
                            .foregroundColor(.white)
                            .cornerRadius(8)
                    }
                }

                if !feedbackText.isEmpty {
                    Text(feedbackText)
                        .font(.system(size: 11.5))
                        .foregroundColor(feedbackIsError ? accentRed : accentGreen)
                } else {
                    Text("Wi-Fi IP: \(server.lanIPs.isEmpty ? "未连接" : server.lanIPs.joined(separator: ", ")) · 单端口双向录麦/播音")
                        .font(.system(size: 11.5))
                        .foregroundColor(.gray)
                }
            }
            .padding(12)
            .background(innerBoxColor)
            .cornerRadius(10)

            Toggle(isOn: Binding(
                get: { server.lanEnabled },
                set: { newVal in
                    let p = UInt16(portText.trimmingCharacters(in: .whitespaces)) ?? server.listenPort
                    server.saveAndApplyNetworkConfig(lan: newVal, port: p)
                    feedbackIsError = false
                    feedbackText = newVal ? "已切换为局域网 0.0.0.0 监听" : "已切换为仅本机 127.0.0.1"
                }
            )) {
                Text("允许局域网跨机连接 (0.0.0.0)")
                    .font(.system(size: 14))
                    .foregroundColor(.white)
            }
            .tint(accentGreen)

            HStack(spacing: 10) {
                Text("监听端口:")
                    .font(.system(size: 14))
                    .foregroundColor(.white)
                TextField("4714", text: $portText)
                    .keyboardType(.numberPad)
                    .font(.system(size: 14, design: .monospaced))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(innerBoxColor)
                    .cornerRadius(8)
                    .foregroundColor(.white)

                Button("应用端口") {
                    if let p = UInt16(portText.trimmingCharacters(in: .whitespaces)), p >= 1024 {
                        server.saveAndApplyNetworkConfig(lan: server.lanEnabled, port: p)
                        feedbackIsError = false
                        feedbackText = "端口已应用为 \(p)"
                    } else {
                        feedbackIsError = true
                        feedbackText = "端口需在 1024 ~ 65535 之间"
                        portText = "\(server.listenPort)"
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(white: 0.22))
                .foregroundColor(.white)
                .cornerRadius(8)
            }
        }
        .padding(14)
        .background(cardColor)
        .cornerRadius(12)
    }

    private var audioAndServiceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("实时麦克风电平")
                        .font(.system(size: 13))
                        .foregroundColor(.gray)
                    Spacer()
                    Text("RMS=\(server.micRms)  Peak=\(server.micPeak)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.gray)
                }
                ProgressView(value: min(1.0, Double(server.micRms) / 6000.0))
                    .tint(accentGreen)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("麦克风 : \(server.micActive ? "推流中" : "待命")  |  扬声器 : \(server.spkActive ? "播放中" : "待命")")
                Text("硬件AEC: \(server.aecAttached ? "VoiceProcessingIO 已挂载" : (server.aecEnabled ? "待命" : "已关闭"))")
                Text("当前路由: \(server.audioRoute.isEmpty ? "待启动" : server.audioRoute)")
                Text("累计   : Mic=\(server.micBytesSent / 1024) KB  Spk=\(server.spkBytesPlayed / 1024) KB  打断=\(server.spkClears)")
                Text("最近连接: \(server.lastClient.isEmpty ? "尚无客户端" : server.lastClient)")
            }
            .font(.system(size: 12.5, design: .monospaced))
            .foregroundColor(Color(white: 0.85))

            Toggle(isOn: Binding(
                get: { server.aecEnabled },
                set: { server.setAecEnabled($0) }
            )) {
                Text("硬件回声消除 & 降噪 (Apple VoiceProcessingIO)")
                    .font(.system(size: 14))
                    .foregroundColor(.white)
            }
            .tint(accentGreen)

            Toggle(isOn: Binding(
                get: { server.keepScreenAwake },
                set: { server.setKeepScreenAwake($0) }
            )) {
                Text("运行时保持屏幕常亮")
                    .font(.system(size: 14))
                    .foregroundColor(.white)
            }
            .tint(accentBlue)

            Button {
                if server.isRunning {
                    server.stop()
                } else {
                    server.startWithPermissionCheck()
                }
            } label: {
                Text(server.isRunning ? "停止 AudioBridge 服务" : "启动 AudioBridge 服务")
                    .font(.system(size: 16, weight: .bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(server.isRunning ? accentRed : accentGreen)
                    .foregroundColor(.white)
                    .cornerRadius(10)
            }

            Text("提示：服务启动后音频会话保持活跃，支持切后台与息屏持续通话；不用时请点停止以释放麦克风。")
                .font(.system(size: 11.5))
                .foregroundColor(.gray)
        }
        .padding(14)
        .background(cardColor)
        .cornerRadius(12)
    }

    // MARK: - Card 2: On-Device Voiceprint Gate

    private var voiceprintCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("端侧声纹门禁 (3D-Speaker CAM++ 多场景套组)")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(accentBlue)

            Text(vpStatusText)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundColor(vpStatusColor)

            Toggle(isOn: Binding(
                get: { server.vpEnabled },
                set: { server.setVpEnabled($0) }
            )) {
                Text("启用端侧声纹门禁（仅放行本人语音，过滤游戏/旁人）")
                    .font(.system(size: 13.5))
                    .foregroundColor(.white)
            }
            .tint(accentGreen)

            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: "相似度门槛: %.2f（越高越严，推荐 0.44 ~ 0.50）", server.vpThreshold))
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundColor(Color(white: 0.85))
                Slider(
                    value: Binding(
                        get: { Double(server.vpThreshold) },
                        set: { server.setVpThreshold(Float($0)) }
                    ),
                    in: 0.30...0.80,
                    step: 0.01
                )
                .tint(accentBlue)
            }

            HStack(spacing: 10) {
                Text("声纹名称:")
                    .font(.system(size: 13.5))
                    .foregroundColor(.white)
                TextField("me", text: $vpNameText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .font(.system(size: 14, design: .monospaced))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(innerBoxColor)
                    .cornerRadius(8)
                    .foregroundColor(.white)
            }

            HStack(spacing: 8) {
                Button {
                    openOrToggleWizard()
                } label: {
                    Text("套组录入 (5场景)")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color(red: 0.12, green: 0.44, blue: 0.92))
                        .foregroundColor(.white)
                        .cornerRadius(8)
                }
                .disabled(vpBusy)

                Button {
                    startQuickEnroll()
                } label: {
                    Text("单条快录 (4s)")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color(white: 0.22))
                        .foregroundColor(.white)
                        .cornerRadius(8)
                }
                .disabled(vpBusy)

                Button {
                    startVoiceprintTest()
                } label: {
                    Text("测一测")
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color(red: 0.16, green: 0.50, blue: 0.26))
                        .foregroundColor(.white)
                        .cornerRadius(8)
                }
                .disabled(vpBusy)
            }
            .opacity(vpBusy ? 0.55 : 1.0)

            if wizardOpen {
                wizardPanel
            }

            if vpBusy {
                ProgressView(value: min(1.0, max(0.0, vpCaptureProgress)))
                    .tint(accentBlue)
            }

            if !vpActionResult.isEmpty {
                Text(vpActionResult)
                    .font(.system(size: 12.5))
                    .foregroundColor(vpActionColor)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().background(Color(white: 0.22))

            VStack(alignment: .leading, spacing: 6) {
                Text("已录入声纹 (\(server.vpProfiles.count) 组 / \(server.vpTemplateCount) 模板)")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color(white: 0.85))

                if server.vpProfiles.isEmpty {
                    Text("（暂无声纹，推荐先点击上方「套组录入 (5场景)」）")
                        .font(.system(size: 12))
                        .foregroundColor(.gray)
                } else {
                    ForEach(server.vpProfiles) { prof in
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("• \(prof.name)  [\(prof.summaryTags())]")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundColor(.white)
                                Text(String(format: "  %.1fs · ", prof.activeSec) + prof.created)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundColor(.gray)
                            }
                            Spacer()
                            Button("删除") {
                                server.deleteVpProfile(prof.name)
                                vpActionColor = accentYellow
                                vpActionResult = "已删除声纹: \(prof.name)"
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(red: 0.45, green: 0.16, blue: 0.16))
                            .foregroundColor(.white)
                            .cornerRadius(6)
                            .disabled(vpBusy)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            if !server.vpLogs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("端侧门禁记录:")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(accentBlue)
                    ForEach(Array(server.vpLogs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Color(white: 0.78))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(innerBoxColor)
                .cornerRadius(8)
            }
        }
        .padding(14)
        .background(cardColor)
        .cornerRadius(12)
    }

    private var wizardPanel: some View {
        let filled = wizardSlots.compactMap { $0 }.count
        let sc = kVoiceprintScenarios[wizardStep]
        let slot = wizardSlots[wizardStep]

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("5 场景向导 · 目标「\(wizardTargetName)」 (\(filled)/\(kVoiceprintScenarios.count))")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(accentYellow)
                Spacer()
                Button("关闭向导") {
                    wizardOpen = false
                }
                .font(.system(size: 12))
                .foregroundColor(.gray)
                .disabled(vpBusy)
            }

            HStack(spacing: 6) {
                ForEach(0..<kVoiceprintScenarios.count, id: \.self) { idx in
                    let done = wizardSlots[idx] != nil
                    let selected = (idx == wizardStep)
                    Button {
                        wizardStep = idx
                    } label: {
                        Text("\(done ? "✓" : "")\(kVoiceprintScenarios[idx].tag)")
                            .font(.system(size: 11.5, weight: selected ? .bold : .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                selected
                                    ? accentBlue
                                    : (done ? Color(red: 0.14, green: 0.36, blue: 0.20) : Color(white: 0.18))
                            )
                            .foregroundColor(.white)
                            .cornerRadius(6)
                    }
                    .disabled(vpBusy)
                }
            }

            Text(sc.sceneTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(.white)

            Text("「\(sc.promptLine)」")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(Color(red: 0.86, green: 0.94, blue: 1.0))
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(red: 0.08, green: 0.12, blue: 0.18))
                .cornerRadius(8)

            if let existing = slot {
                Text(String(format: "当前场景已录入：%.1fs · RMS=%.0f（可再次点击重录）", existing.activeSec, existing.rms))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(accentGreen)
            } else {
                Text("按下方按钮后直接用对应语气念完上面这句话（3.8 秒）")
                    .font(.system(size: 11.5))
                    .foregroundColor(.gray)
            }

            Button {
                recordWizardStep()
            } label: {
                Text("🎙 录制「\(sc.tag)」 (3.8s)")
                    .font(.system(size: 14, weight: .bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(accentGreen)
                    .foregroundColor(.white)
                    .cornerRadius(8)
            }
            .disabled(vpBusy)
        }
        .padding(12)
        .background(innerBoxColor)
        .cornerRadius(10)
    }

    private var logsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("运行日志（仅内存保留最近 12 条）")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(accentBlue)

            if server.recentLogs.isEmpty {
                Text("暂无记录")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.gray)
            } else {
                ForEach(Array(server.recentLogs.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(Color(white: 0.75))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(cardColor)
        .cornerRadius(12)
    }

    // MARK: - Voiceprint Actions

    private func openOrToggleWizard() {
        let trimmed = vpNameText.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = trimmed.isEmpty ? "me" : trimmed
        if wizardOpen && wizardTargetName == target {
            wizardOpen = false
            return
        }
        wizardTargetName = target
        var slots: [VoiceprintEngine.Template?] = Array(repeating: nil, count: kVoiceprintScenarios.count)
        if let existing = server.vpProfiles.first(where: { $0.name == target }) {
            for (idx, sc) in kVoiceprintScenarios.enumerated() {
                if let matched = existing.templates.first(where: { $0.tag == sc.tag }) {
                    slots[idx] = matched
                }
            }
        }
        wizardSlots = slots
        wizardStep = slots.firstIndex(where: { $0 == nil }) ?? 0
        wizardOpen = true
        vpActionColor = accentBlue
        vpActionResult = "已打开 5 场景套组向导：按提示逐句念完，录满 5/5 自动保存。"
    }

    private func recordWizardStep() {
        guard !vpBusy else { return }
        let stepIdx = wizardStep
        let tag = kVoiceprintScenarios[stepIdx].tag
        let targetName = wizardTargetName

        server.requestMicPermission { granted in
            guard granted else {
                vpActionColor = accentRed
                vpActionResult = "❌ 未授予麦克风权限，请在系统设置中开启"
                return
            }
            vpBusy = true
            vpCaptureProgress = 0
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    server.vpEngine.ensureLoaded()
                    for c in stride(from: 2, through: 1, by: -1) {
                        DispatchQueue.main.async {
                            vpActionColor = accentYellow
                            vpActionResult = "准备录制场景「\(tag)」... \(c)"
                        }
                        Thread.sleep(forTimeInterval: 0.4)
                    }
                    let pcm = try server.captureLocalPCM(seconds: 3.8) { elapsed, rms in
                        DispatchQueue.main.async {
                            vpCaptureProgress = elapsed / 3.8
                            vpActionColor = accentBlue
                            vpActionResult = "🎙 录制场景「\(tag)」 " + String(format: "%.1f / 3.8s (RMS=%d)...", elapsed, rms)
                        }
                    }
                    DispatchQueue.main.async {
                        vpCaptureProgress = 1.0
                        vpActionColor = accentBlue
                        vpActionResult = "正在端侧提取「\(tag)」声纹特征..."
                    }
                    let tpl = try server.vpEngine.extractTemplate(tag: tag, rawPcm: pcm)

                    DispatchQueue.main.async {
                        wizardSlots[stepIdx] = tpl
                        let filled = wizardSlots.compactMap { $0 }.count
                        if filled == kVoiceprintScenarios.count {
                            let all = wizardSlots.compactMap { $0 }
                            do {
                                let prof = try server.vpEngine.enrollSet(name: targetName, templates: all)
                                server.refreshVoiceprintState()
                                vpActionColor = accentGreen
                                let secStr = String(format: "%.1f", prof.activeSec)
                                vpActionResult = "✅ 5 场景套组 '\(prof.name)' 已自动保存（累计 \(secStr)s）！现在点「测一测」换各种语气试试，不满意可点标签重录任意一句。"
                            } catch {
                                vpActionColor = accentRed
                                vpActionResult = "❌ 套组保存失败: \(error.localizedDescription)"
                            }
                        } else {
                            var next = stepIdx
                            for off in 1...kVoiceprintScenarios.count {
                                let cand = (stepIdx + off) % kVoiceprintScenarios.count
                                if wizardSlots[cand] == nil {
                                    next = cand
                                    break
                                }
                            }
                            wizardStep = next
                            vpActionColor = accentGreen
                            let statsStr = String(format: "%.1fs · RMS=%.0f", tpl.activeSec, tpl.rms)
                            vpActionResult = "✓ 场景「\(tag)」录入完成 (\(statsStr))，已切到下一句「\(kVoiceprintScenarios[next].tag)」(\(filled)/\(kVoiceprintScenarios.count))"
                        }
                        vpBusy = false
                    }
                } catch {
                    DispatchQueue.main.async {
                        vpActionColor = accentRed
                        vpActionResult = "❌ 场景「\(tag)」录制失败: \(error.localizedDescription)"
                        vpBusy = false
                    }
                }
            }
        }
    }

    private func startQuickEnroll() {
        guard !vpBusy else { return }
        let trimmed = vpNameText.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "me" : trimmed

        server.requestMicPermission { granted in
            guard granted else {
                vpActionColor = accentRed
                vpActionResult = "❌ 未授予麦克风权限，请在系统设置中开启"
                return
            }
            vpBusy = true
            vpCaptureProgress = 0
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    server.vpEngine.ensureLoaded()
                    for c in stride(from: 2, through: 1, by: -1) {
                        DispatchQueue.main.async {
                            vpActionColor = accentYellow
                            vpActionResult = "准备单条快录 '\(name)'，请自然说话... \(c)"
                        }
                        Thread.sleep(forTimeInterval: 0.45)
                    }
                    let pcm = try server.captureLocalPCM(seconds: 4.0) { elapsed, rms in
                        DispatchQueue.main.async {
                            vpCaptureProgress = elapsed / 4.0
                            vpActionColor = accentBlue
                            vpActionResult = String(format: "🎙 单条录音中 %.1f / 4.0s (RMS=%d)...", elapsed, rms)
                        }
                    }
                    DispatchQueue.main.async {
                        vpCaptureProgress = 1.0
                        vpActionColor = accentBlue
                        vpActionResult = "正在端侧提取 CAM++ 声纹特征..."
                    }
                    let prof = try server.vpEngine.enroll(name: name, rawPcm: pcm)
                    DispatchQueue.main.async {
                        server.refreshVoiceprintState()
                        vpActionColor = accentGreen
                        let statsStr = String(format: "%.2fs · RMS=%.0f", prof.activeSec, prof.rms)
                        vpActionResult = "✅ 声纹 '\(prof.name)' 单条录入成功！有效语音 \(statsStr)"
                        vpBusy = false
                    }
                } catch {
                    DispatchQueue.main.async {
                        vpActionColor = accentRed
                        vpActionResult = "❌ 录入失败: \(error.localizedDescription)"
                        vpBusy = false
                    }
                }
            }
        }
    }

    private func startVoiceprintTest() {
        guard !vpBusy else { return }
        if server.vpProfiles.isEmpty {
            vpActionColor = accentYellow
            vpActionResult = "请先点「套组录入 (5场景)」或「单条快录」录入声纹！"
            return
        }

        server.requestMicPermission { granted in
            guard granted else {
                vpActionColor = accentRed
                vpActionResult = "❌ 未授予麦克风权限，请在系统设置中开启"
                return
            }
            vpBusy = true
            vpCaptureProgress = 0
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let pcm = try server.captureLocalPCM(seconds: 1.6) { elapsed, rms in
                        DispatchQueue.main.async {
                            vpCaptureProgress = elapsed / 1.6
                            vpActionColor = accentBlue
                            vpActionResult = String(format: "🧪 测试收音中（换语气说话或放游戏音） %.1f / 1.6s (RMS=%d)...", elapsed, rms)
                        }
                    }
                    let res = server.vpEngine.score(pcm)
                    DispatchQueue.main.async {
                        server.refreshVoiceprintState()
                        vpActionColor = res.passed ? accentGreen : accentRed
                        let verdict = res.passed ? "✅ 放行 (本人)" : "🚫 拦截 (非本人)"
                        let detail = String(format: "相似度 %.3f (门槛 %.2f) · 端侧 %.0fms", res.similarity, res.threshold, res.inferMs)
                        vpActionResult = "\(verdict) 命中 '\(res.bestDisplay())' · \(detail)"
                        vpBusy = false
                    }
                } catch {
                    DispatchQueue.main.async {
                        vpActionColor = accentRed
                        vpActionResult = "❌ 测试失败: \(error.localizedDescription)"
                        vpBusy = false
                    }
                }
            }
        }
    }

    // MARK: - Computed Helpers

    private var statusDotColor: Color {
        if !server.bindError.isEmpty { return accentYellow }
        return server.isRunning ? accentGreen : accentRed
    }

    private var statusHeadline: String {
        if !server.bindError.isEmpty {
            return "服务告警: \(server.bindError)"
        }
        return server.isRunning ? "运行中 (JETSKI-AUDIO/1)" : "已停止"
    }

    private var vpStatusText: String {
        if server.vpReady {
            return "声纹引擎: ● 端侧就绪 (ONNX ARM64 · \(server.vpProfiles.count) 组 / \(server.vpTemplateCount) 模板)"
        } else if let err = server.vpModelError, !err.isEmpty {
            return "声纹引擎: ❌ 加载失败 (\(err))"
        } else {
            return "声纹引擎: ⏳ 正在加载内置 CAM++ 模型..."
        }
    }

    private var vpStatusColor: Color {
        if server.vpReady { return accentGreen }
        if server.vpModelError != nil { return accentRed }
        return accentYellow
    }
}
