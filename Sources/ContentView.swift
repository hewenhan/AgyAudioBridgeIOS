import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var server = AudioBridgeServer()
    @State private var portText: String = "\(AudioBridgeServer.defaultPort)"
    @State private var feedbackText: String = ""
    @State private var feedbackIsError: Bool = false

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
                logsCard
            }
            .padding(16)
        }
        .background(bgColor.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            portText = "\(server.listenPort)"
            server.refreshIPs()
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("AgyAudioBridge · iOS")
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(.white)
            Text("原生兼容 agy ANTIGRAVITY_MIC (JETSKI-AUDIO/1) · VoiceProcessingIO 硬件 AEC")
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
            // Mic level bar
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
}
