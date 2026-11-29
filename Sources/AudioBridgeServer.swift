import AVFoundation
import Combine
import Foundation
import Network
import UIKit

/// Native Antigravity CLI (`agy mic-serve` / JETSKI-AUDIO/1) bidirectional TCP audio server for iOS.
///
/// Single TCP port (default 4714) serves BOTH:
/// 1. Mic recording: client connects and sends nothing -> after 160ms hello timeout, streams
///    16kHz mono s16le PCM processed through Apple's VoiceProcessingIO hardware AEC/NS.
/// 2. Speaker playback: client sends "JETSKI-AUDIO/1 speaker rate=<Hz>\n" -> server replies
///    "\nJETSKI-AUDIO/1 OK\n" and reads binary frames:
///      - 5B header: 1B ASCII type ('A' = PCM chunk, 'C' = instant barge-in clear) + 4B uint32 LE len
///      - payload bytes (len <= 1 MiB)
final class AudioBridgeServer: ObservableObject {
    static let protoPrefix = "JETSKI-AUDIO/1"
    static let speakerPrefix = "JETSKI-AUDIO/1 speaker"
    static let replyOK = Data("\nJETSKI-AUDIO/1 OK\n".utf8)
    static let defaultPort: UInt16 = 4714
    static let statusPort: UInt16 = 4716
    static let maxFrameBytes: Int = 1_048_576
    static let helloTimeoutSec: Double = 0.160

    private static let keyLanEnabled = "audiobridge_lan_enabled"
    private static let keyListenPort = "audiobridge_listen_port"
    private static let keyAecEnabled = "audiobridge_aec_enabled"
    private static let keyKeepScreenAwake = "audiobridge_keep_screen_awake"

    // Published UI state (always mutated on main thread)
    @Published var isRunning: Bool = false
    @Published var lanEnabled: Bool = true
    @Published var listenPort: UInt16 = AudioBridgeServer.defaultPort
    @Published var aecEnabled: Bool = true
    @Published var aecAttached: Bool = false
    @Published var keepScreenAwake: Bool = false
    @Published var bindError: String = ""
    @Published var lanIPs: [String] = []
    @Published var micActive: Bool = false
    @Published var spkActive: Bool = false
    @Published var micRms: Int = 0
    @Published var micPeak: Int = 0
    @Published var micBytesSent: Int64 = 0
    @Published var spkBytesPlayed: Int64 = 0
    @Published var spkClears: Int64 = 0
    @Published var lastClient: String = ""
    @Published var audioRoute: String = ""
    @Published var recentLogs: [String] = []

    // Published on-device voiceprint state (always mutated on main thread)
    @Published var vpReady: Bool = false
    @Published var vpModelError: String? = nil
    @Published var vpEnabled: Bool = true
    @Published var vpThreshold: Float = 0.46
    @Published var vpProfiles: [VoiceprintEngine.Profile] = []
    @Published var vpTemplateCount: Int = 0
    @Published var vpLogs: [String] = []

    let vpEngine = VoiceprintEngine.shared

    var displayHost: String {
        if !lanEnabled { return "127.0.0.1" }
        return lanIPs.first ?? "0.0.0.0"
    }

    var displayAddress: String {
        "\(displayHost):\(listenPort)"
    }

    var exportCommand: String {
        "export ANTIGRAVITY_MIC=\(displayAddress)"
    }

    private let serverQueue = DispatchQueue(label: "com.agyaudiobridge.server", qos: .userInteractive)
    private let audioEngine = AudioIOEngine()

    private var audioListener: NWListener?
    private var statusListener: NWListener?
    private var pendingSessions: [ObjectIdentifier: ClientSession] = [:]
    private var currentMicSession: ClientSession?
    private var currentMicGate: VoiceprintGate?
    private var currentSpkSession: ClientSession?
    private var serverGeneration: Int = 0

    // Thread-safe counters read by status endpoint and UI ticker
    private let stateLock = NSLock()
    private var rawMicBytes: Int64 = 0
    private var rawSpkBytes: Int64 = 0
    private var rawSpkClears: Int64 = 0
    private var rawMicRms: Int = 0
    private var rawMicPeak: Int = 0
    private var rawMicActive: Bool = false
    private var rawSpkActive: Bool = false
    private var rawRunning: Bool = false
    private var rawLastClient: String = ""
    private var rawBindError: String = ""
    private var rawAudioRoute: String = ""
    private var rawLogs: [String] = []

    private var uiTimer: Timer?
    private var lastVpProfileSig: String = ""

    init() {
        loadConfig()
        refreshIPs()
        vpEngine.preloadAsync()
        refreshVoiceprintState()

        audioEngine.onLog = { [weak self] msg in
            self?.addLog(msg)
        }
        audioEngine.onRouteChanged = { [weak self] route in
            guard let self = self else { return }
            self.stateLock.lock()
            self.rawAudioRoute = route
            self.stateLock.unlock()
            DispatchQueue.main.async {
                self.audioRoute = route
            }
        }
        audioEngine.setLevelHandler { [weak self] rms, peak in
            guard let self = self else { return }
            self.stateLock.lock()
            self.rawMicRms = rms
            self.rawMicPeak = peak
            self.stateLock.unlock()
        }

        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.syncPublishedStats()
        }
    }

    deinit {
        uiTimer?.invalidate()
        stop()
    }

    // MARK: - Config & Permissions

    private func loadConfig() {
        let ud = UserDefaults.standard
        if ud.object(forKey: Self.keyLanEnabled) != nil {
            lanEnabled = ud.bool(forKey: Self.keyLanEnabled)
        } else {
            lanEnabled = true // Default LAN on iOS since agy connects from another host
        }
        let savedPort = ud.integer(forKey: Self.keyListenPort)
        if savedPort >= 1024 && savedPort <= 65535 {
            listenPort = UInt16(savedPort)
        }
        if ud.object(forKey: Self.keyAecEnabled) != nil {
            aecEnabled = ud.bool(forKey: Self.keyAecEnabled)
        }
        if ud.object(forKey: Self.keyKeepScreenAwake) != nil {
            keepScreenAwake = ud.bool(forKey: Self.keyKeepScreenAwake)
        }
    }

    func saveAndApplyNetworkConfig(lan: Bool, port: UInt16) {
        let validPort = (port >= 1024) ? port : Self.defaultPort
        lanEnabled = lan
        listenPort = validPort
        let ud = UserDefaults.standard
        ud.set(lan, forKey: Self.keyLanEnabled)
        ud.set(Int(validPort), forKey: Self.keyListenPort)
        refreshIPs()

        if isRunning {
            addLog("Rebinding to \(lan ? "0.0.0.0" : "127.0.0.1"):\(validPort)")
            restartListeners()
        }
    }

    func setAecEnabled(_ enabled: Bool) {
        aecEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.keyAecEnabled)
        audioEngine.reconfigureVoiceProcessing(enabled)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.aecAttached = self.audioEngine.voiceProcessingActive
        }
    }

    func setKeepScreenAwake(_ enabled: Bool) {
        keepScreenAwake = enabled
        UserDefaults.standard.set(enabled, forKey: Self.keyKeepScreenAwake)
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = self.isRunning && enabled
        }
    }

    func refreshIPs() {
        let ips = NetworkUtils.localLanIPs()
        DispatchQueue.main.async {
            self.lanIPs = ips
        }
    }

    func requestMicPermission(completion: @escaping (Bool) -> Void) {
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            DispatchQueue.main.async {
                completion(granted)
            }
        }
    }

    func captureLocalPCM(seconds: Double, onProgress: ((Double, Int) -> Void)? = nil) throws -> Data {
        try audioEngine.captureLocalPCM(seconds: seconds, voiceProcessing: aecEnabled, onProgress: onProgress)
    }

    func setVpEnabled(_ enabled: Bool) {
        vpEngine.setEnabled(enabled)
        refreshVoiceprintState()
    }

    func setVpThreshold(_ thr: Float) {
        vpEngine.setThreshold(thr)
        refreshVoiceprintState()
    }

    func deleteVpProfile(_ name: String) {
        vpEngine.deleteProfile(name)
        refreshVoiceprintState()
    }

    func refreshVoiceprintState() {
        let ready = vpEngine.isModelReady()
        let err = vpEngine.getModelError()
        let en = vpEngine.isEnabled()
        let thr = vpEngine.getThreshold()
        let profs = vpEngine.listProfiles()
        let tplCount = vpEngine.getTotalTemplateCount()
        let logs = vpEngine.getRecentLogs()
        let sig = profs.map { "\($0.name):\($0.templates.count):\($0.created)" }.joined(separator: ";")

        DispatchQueue.main.async {
            if self.vpReady != ready { self.vpReady = ready }
            if self.vpModelError != err { self.vpModelError = err }
            if self.vpEnabled != en { self.vpEnabled = en }
            if abs(self.vpThreshold - thr) > 0.001 { self.vpThreshold = thr }
            if sig != self.lastVpProfileSig || self.vpProfiles.count != profs.count {
                self.lastVpProfileSig = sig
                self.vpProfiles = profs
            }
            if self.vpTemplateCount != tplCount { self.vpTemplateCount = tplCount }
            if self.vpLogs != logs { self.vpLogs = logs }
        }
    }

    // MARK: - Start / Stop

    func startWithPermissionCheck() {
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if granted {
                    self.start()
                } else {
                    self.setBindError("未授予麦克风权限，请在系统设置中开启")
                    self.addLog("Microphone permission denied")
                }
            }
        }
    }

    func start() {
        guard !isRunning else { return }
        refreshIPs()
        vpEngine.preloadAsync()

        do {
            try audioEngine.start(voiceProcessing: aecEnabled)
        } catch {
            setBindError("音频引擎启动失败: \(error.localizedDescription)")
            addLog("AudioIO start error: \(error.localizedDescription)")
            return
        }

        stateLock.lock()
        rawRunning = true
        rawBindError = ""
        stateLock.unlock()

        DispatchQueue.main.async {
            self.isRunning = true
            self.bindError = ""
            self.aecAttached = self.audioEngine.voiceProcessingActive
            UIApplication.shared.isIdleTimerDisabled = self.keepScreenAwake
        }

        restartListeners()
    }

    func stop() {
        stateLock.lock()
        rawRunning = false
        rawMicActive = false
        rawSpkActive = false
        rawMicRms = 0
        rawMicPeak = 0
        stateLock.unlock()

        serverQueue.async {
            self.serverGeneration += 1
            let pending = Array(self.pendingSessions.values)
            self.pendingSessions.removeAll()
            pending.forEach { $0.close() }
            self.currentMicSession?.close()
            self.currentMicSession = nil
            self.currentMicGate?.close()
            self.currentMicGate = nil
            self.currentSpkSession?.close()
            self.currentSpkSession = nil
            self.audioListener?.cancel()
            self.audioListener = nil
            self.statusListener?.cancel()
            self.statusListener = nil
        }

        audioEngine.setMicSink(nil)
        audioEngine.stop()
        addLog("Service stopped")

        DispatchQueue.main.async {
            self.isRunning = false
            self.micActive = false
            self.spkActive = false
            self.aecAttached = false
            self.micRms = 0
            self.micPeak = 0
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func restartListeners() {
        let lan = lanEnabled
        let port = listenPort

        serverQueue.async {
            self.serverGeneration += 1
            let gen = self.serverGeneration

            let pending = Array(self.pendingSessions.values)
            self.pendingSessions.removeAll()
            pending.forEach { $0.close() }
            self.currentMicSession?.close()
            self.currentMicSession = nil
            self.currentMicGate?.close()
            self.currentMicGate = nil
            self.currentSpkSession?.close()
            self.currentSpkSession = nil
            self.audioListener?.cancel()
            self.audioListener = nil
            self.statusListener?.cancel()
            self.statusListener = nil

            self.startAudioListenerLocked(gen: gen, lan: lan, port: port)
            self.startStatusListenerLocked(gen: gen, lan: lan)
        }
    }

    // MARK: - NWListener Management (serverQueue)

    private func makeListener(lan: Bool, port: UInt16) throws -> NWListener {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "AudioBridgeServer", code: -10, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(port)"])
        }

        if lan {
            return try NWListener(using: params, on: nwPort)
        } else {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: nwPort)
            return try NWListener(using: params)
        }
    }

    private func startAudioListenerLocked(gen: Int, lan: Bool, port: UInt16) {
        do {
            let listener = try makeListener(lan: lan, port: port)
            listener.stateUpdateHandler = { [weak self] state in
                guard let self = self, self.serverGeneration == gen else { return }
                switch state {
                case .ready:
                    self.setBindError("")
                    let host = lan ? "0.0.0.0" : "127.0.0.1"
                    self.addLog("Listening JETSKI-AUDIO/1 on \(host):\(port)")
                case .failed(let err):
                    self.setBindError(err.localizedDescription)
                    self.addLog("Audio listener failed: \(err.localizedDescription)")
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                guard let self = self, self.serverGeneration == gen else {
                    conn.cancel()
                    return
                }
                self.handleNewAudioConnectionLocked(conn)
            }
            listener.start(queue: serverQueue)
            self.audioListener = listener
        } catch {
            setBindError(error.localizedDescription)
            addLog("Bind :\(port) failed: \(error.localizedDescription)")
        }
    }

    private func startStatusListenerLocked(gen: Int, lan: Bool) {
        do {
            let listener = try makeListener(lan: lan, port: Self.statusPort)
            listener.newConnectionHandler = { [weak self] conn in
                guard let self = self, self.serverGeneration == gen else {
                    conn.cancel()
                    return
                }
                conn.start(queue: self.serverQueue)
                let payload = self.buildStatusJSON()
                conn.send(content: Data(payload.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
            listener.start(queue: serverQueue)
            self.statusListener = listener
        } catch {
            addLog("Status :\(Self.statusPort) bind failed: \(error.localizedDescription)")
        }
    }

    private func handleNewAudioConnectionLocked(_ conn: NWConnection) {
        let remoteDesc = "\(conn.endpoint)"
        stateLock.lock()
        rawLastClient = remoteDesc
        stateLock.unlock()

        let session = ClientSession(
            connection: conn,
            remote: remoteDesc,
            onMicActivated: { [weak self] sess in
                self?.serverQueue.async {
                    guard let self = self else { return }
                    self.pendingSessions.removeValue(forKey: ObjectIdentifier(sess))
                    if self.currentMicSession !== sess {
                        self.currentMicSession?.close()
                        self.currentMicSession = sess
                    }
                    self.stateLock.lock()
                    self.rawMicActive = true
                    self.stateLock.unlock()
                    self.currentMicGate?.close()
                    let gate = VoiceprintGate(engine: self.vpEngine, rate: 16_000, channels: 1)
                    self.currentMicGate = gate
                    self.audioEngine.setMicSink { [weak self, weak sess, weak gate] chunk in
                        guard let self = self, let sess = sess else { return }
                        let outChunk = gate?.process(chunk) ?? chunk
                        sess.sendMicChunk(outChunk)
                        self.stateLock.lock()
                        self.rawMicBytes += Int64(outChunk.count)
                        self.stateLock.unlock()
                    }
                    self.addLog("Mic stream started (\(sess.remote))")
                }
            },
            onSpeakerActivated: { [weak self] sess, rate in
                guard let self = self else { return }
                // Prepare speaker resampler synchronously before REPLY_OK / pipelined 'A' frames
                self.audioEngine.prepareSpeaker(rate: rate)
                self.serverQueue.async {
                    self.pendingSessions.removeValue(forKey: ObjectIdentifier(sess))
                    if self.currentSpkSession !== sess {
                        self.currentSpkSession?.close()
                        self.currentSpkSession = sess
                    }
                    self.stateLock.lock()
                    self.rawSpkActive = true
                    self.stateLock.unlock()
                    self.addLog("Speaker started rate=\(rate) (\(sess.remote))")
                }
            },
            onSpeakerPCM: { [weak self] pcm in
                guard let self = self else { return }
                self.audioEngine.enqueueSpeakerPCM(pcm)
                self.stateLock.lock()
                self.rawSpkBytes += Int64(pcm.count)
                self.stateLock.unlock()
            },
            onSpeakerClear: { [weak self] in
                guard let self = self else { return }
                self.audioEngine.clearSpeaker()
                self.stateLock.lock()
                self.rawSpkClears += 1
                self.stateLock.unlock()
                self.addLog("Speaker barge-in clear ('C')")
            },
            onClosed: { [weak self] sess in
                self?.serverQueue.async {
                    guard let self = self else { return }
                    self.pendingSessions.removeValue(forKey: ObjectIdentifier(sess))
                    if self.currentMicSession === sess {
                        self.currentMicSession = nil
                        self.audioEngine.setMicSink(nil)
                        self.currentMicGate?.close()
                        self.currentMicGate = nil
                        self.stateLock.lock()
                        self.rawMicActive = false
                        self.stateLock.unlock()
                        self.addLog("Mic stream closed")
                    }
                    if self.currentSpkSession === sess {
                        self.currentSpkSession = nil
                        self.stateLock.lock()
                        self.rawSpkActive = false
                        self.stateLock.unlock()
                        self.addLog("Speaker stream closed")
                    }
                }
            }
        )
        pendingSessions[ObjectIdentifier(session)] = session
        session.start()
    }

    // MARK: - Status JSON & Logging

    private func buildStatusJSON() -> String {
        stateLock.lock()
        let running = rawRunning
        let micA = rawMicActive
        let spkA = rawSpkActive
        let rms = rawMicRms
        let peak = rawMicPeak
        let mBytes = rawMicBytes
        let sBytes = rawSpkBytes
        let sClears = rawSpkClears
        let client = rawLastClient
        let bErr = rawBindError
        let route = rawAudioRoute
        let logsCopy = rawLogs
        stateLock.unlock()

        let ips = NetworkUtils.localLanIPs()
        let bindHost = lanEnabled ? "0.0.0.0" : "127.0.0.1"
        let dispHost = lanEnabled ? (ips.first ?? "0.0.0.0") : "127.0.0.1"

        let dict: [String: Any] = [
            "platform": "ios",
            "running": running,
            "protocol": Self.protoPrefix,
            "lanEnabled": lanEnabled,
            "bindHost": bindHost,
            "listenPort": Int(listenPort),
            "bindError": bErr,
            "displayAddr": "\(dispHost):\(listenPort)",
            "lanIps": ips,
            "lastClient": client,
            "audioRoute": route,
            "micActive": micA,
            "spkActive": spkA,
            "aecAvailable": true,
            "aecEnabled": aecEnabled,
            "aecAttached": audioEngine.voiceProcessingActive,
            "nsAvailable": true,
            "nsEnabled": aecEnabled,
            "nsAttached": audioEngine.voiceProcessingActive,
            "vpReady": vpEngine.isModelReady(),
            "vpEnabled": vpEngine.isEnabled(),
            "vpProfiles": vpEngine.listProfiles().count,
            "vpTemplates": vpEngine.getTotalTemplateCount(),
            "vpThreshold": Double((vpEngine.getThreshold() * 100.0).rounded() / 100.0),
            "micRms": rms,
            "micPeak": peak,
            "micBytes": mBytes,
            "spkBytes": sBytes,
            "spkClears": sClears,
            "vpLogs": vpEngine.getRecentLogs(),
            "logs": logsCopy,
        ]

        if let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
           let str = String(data: data, encoding: .utf8) {
            return str + "\n"
        }
        return "{\"running\":\(running)}\n"
    }

    private func setBindError(_ msg: String) {
        stateLock.lock()
        rawBindError = msg
        stateLock.unlock()
        DispatchQueue.main.async {
            self.bindError = msg
        }
    }

    private func addLog(_ msg: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let line = "[\(df.string(from: Date()))] \(msg)"

        stateLock.lock()
        rawLogs.append(line)
        if rawLogs.count > 12 {
            rawLogs.removeFirst(rawLogs.count - 12)
        }
        let snapshot = rawLogs
        stateLock.unlock()

        DispatchQueue.main.async {
            self.recentLogs = snapshot
        }
    }

    private func syncPublishedStats() {
        stateLock.lock()
        let micA = rawMicActive
        let spkA = rawSpkActive
        let rms = rawMicRms
        let peak = rawMicPeak
        let mBytes = rawMicBytes
        let sBytes = rawSpkBytes
        let sClears = rawSpkClears
        let client = rawLastClient
        stateLock.unlock()

        micActive = micA
        spkActive = spkA
        micRms = rms
        micPeak = peak
        micBytesSent = mBytes
        spkBytesPlayed = sBytes
        spkClears = sClears
        lastClient = client
        if isRunning {
            aecAttached = audioEngine.voiceProcessingActive
        }
        refreshVoiceprintState()
    }
}

// MARK: - Per-Connection JETSKI-AUDIO/1 State Machine

private final class ClientSession {
    private enum Mode {
        case undecided
        case mic
        case speaker
        case closed
    }

    let remote: String
    private let conn: NWConnection
    private let queue: DispatchQueue

    private var mode: Mode = .undecided
    private var helloTimeoutItem: DispatchWorkItem?
    private var rxBuffer = Data()
    private var inFlightMicSends: Int = 0
    private let maxInFlightMicSends: Int = 16

    private let onMicActivated: (ClientSession) -> Void
    private let onSpeakerActivated: (ClientSession, Int) -> Void
    private let onSpeakerPCM: (Data) -> Void
    private let onSpeakerClear: () -> Void
    private let onClosed: (ClientSession) -> Void

    init(
        connection: NWConnection,
        remote: String,
        onMicActivated: @escaping (ClientSession) -> Void,
        onSpeakerActivated: @escaping (ClientSession, Int) -> Void,
        onSpeakerPCM: @escaping (Data) -> Void,
        onSpeakerClear: @escaping () -> Void,
        onClosed: @escaping (ClientSession) -> Void
    ) {
        self.conn = connection
        self.remote = remote
        self.queue = DispatchQueue(label: "com.agyaudiobridge.client.\(UUID().uuidString.prefix(6))", qos: .userInteractive)
        self.onMicActivated = onMicActivated
        self.onSpeakerActivated = onSpeakerActivated
        self.onSpeakerPCM = onSpeakerPCM
        self.onSpeakerClear = onSpeakerClear
        self.onClosed = onClosed
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.beginHelloNegotiation()
            case .failed, .cancelled:
                self.closeInternal()
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    func close() {
        queue.async {
            self.closeInternal()
        }
    }

    func sendMicChunk(_ chunk: Data) {
        queue.async {
            guard self.mode == .mic else { return }
            // Drop frame if TCP backpressure builds up excessively rather than bloating memory
            if self.inFlightMicSends >= self.maxInFlightMicSends {
                return
            }
            self.inFlightMicSends += 1
            self.conn.send(content: chunk, completion: .contentProcessed { [weak self] err in
                guard let self = self else { return }
                self.inFlightMicSends = max(0, self.inFlightMicSends - 1)
                if err != nil {
                    self.closeInternal()
                }
            })
        }
    }

    private func beginHelloNegotiation() {
        guard mode == .undecided else { return }

        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.mode == .undecided else { return }
            self.activateMic()
        }
        helloTimeoutItem = timeout
        queue.asyncAfter(deadline: .now() + AudioBridgeServer.helloTimeoutSec, execute: timeout)
        receiveLoop()
    }

    private func receiveLoop() {
        guard mode != .closed else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self = self, self.mode != .closed else { return }

            if let data = data, !data.isEmpty {
                self.rxBuffer.append(data)
                switch self.mode {
                case .undecided:
                    self.tryParseHelloLine()
                case .speaker:
                    self.drainSpeakerFrames()
                case .mic:
                    self.rxBuffer.removeAll(keepingCapacity: false)
                case .closed:
                    return
                }
            }

            if isComplete || error != nil {
                if self.mode == .undecided && !self.rxBuffer.isEmpty {
                    self.tryParseHelloLine(force: true)
                }
                self.closeInternal()
                return
            }

            self.receiveLoop()
        }
    }

    private func tryParseHelloLine(force: Bool = false) {
        guard mode == .undecided else { return }
        if let nlIdx = rxBuffer.firstIndex(of: 0x0A) {
            let lineData = Data(rxBuffer[rxBuffer.startIndex..<nlIdx])
            rxBuffer.removeSubrange(rxBuffer.startIndex...nlIdx)
            dispatchHello(lineData)
        } else if rxBuffer.count >= 256 || force {
            let lineData = Data(rxBuffer)
            rxBuffer.removeAll()
            dispatchHello(lineData)
        }
    }

    private func dispatchHello(_ lineData: Data) {
        helloTimeoutItem?.cancel()
        helloTimeoutItem = nil

        let line = String(data: lineData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if line.hasPrefix(AudioBridgeServer.speakerPrefix) {
            let rate = parseSpeakerRate(line)
            mode = .speaker
            onSpeakerActivated(self, rate)
            conn.send(content: AudioBridgeServer.replyOK, completion: .contentProcessed { [weak self] err in
                if err != nil {
                    self?.closeInternal()
                }
            })
            drainSpeakerFrames()
        } else {
            activateMic()
        }
    }

    private func activateMic() {
        helloTimeoutItem?.cancel()
        helloTimeoutItem = nil
        rxBuffer.removeAll()
        mode = .mic
        onMicActivated(self)
    }

    private func parseSpeakerRate(_ line: String) -> Int {
        var rate = 24_000
        for tok in line.split(whereSeparator: { $0.isWhitespace }) {
            if tok.hasPrefix("rate="), let val = Int(tok.dropFirst(5)), val >= 8_000, val <= 96_000 {
                rate = val
            }
        }
        return rate
    }

    private func drainSpeakerFrames() {
        while mode == .speaker && rxBuffer.count >= 5 {
            let ftype = rxBuffer[rxBuffer.startIndex]
            let b1 = UInt32(rxBuffer[rxBuffer.startIndex + 1])
            let b2 = UInt32(rxBuffer[rxBuffer.startIndex + 2]) << 8
            let b3 = UInt32(rxBuffer[rxBuffer.startIndex + 3]) << 16
            let b4 = UInt32(rxBuffer[rxBuffer.startIndex + 4]) << 24
            let ulen = b1 | b2 | b3 | b4

            if ulen > UInt32(AudioBridgeServer.maxFrameBytes) {
                sendWireError("frame of \(ulen) bytes exceeds \(AudioBridgeServer.maxFrameBytes)")
                return
            }

            let flen = Int(ulen)
            guard rxBuffer.count >= 5 + flen else {
                return // wait for remaining payload bytes
            }

            let base = rxBuffer.startIndex
            let payload = flen > 0
                ? Data(rxBuffer[(base + 5)..<(base + 5 + flen)])
                : Data()
            rxBuffer.removeFirst(5 + flen)

            if ftype == 0x41 { // 'A'
                if !payload.isEmpty {
                    onSpeakerPCM(payload)
                }
            } else if ftype == 0x43 { // 'C'
                onSpeakerClear()
            } else {
                let desc: String
                if ftype >= 32 && ftype < 127, let scalar = UnicodeScalar(Int(ftype)) {
                    desc = String(Character(scalar))
                } else {
                    desc = String(format: "\\x%02x", ftype)
                }
                sendWireError("unknown frame type '\(desc)'")
                return
            }
        }
    }

    private func sendWireError(_ msg: String) {
        let clean = msg.replacingOccurrences(of: "\n", with: " ")
        let wire = "\n\(AudioBridgeServer.protoPrefix) ERR \(clean)\n"
        conn.send(content: Data(wire.utf8), completion: .contentProcessed { [weak self] _ in
            self?.closeInternal()
        })
    }

    private func closeInternal() {
        guard mode != .closed else { return }
        mode = .closed
        helloTimeoutItem?.cancel()
        helloTimeoutItem = nil
        rxBuffer.removeAll()
        conn.stateUpdateHandler = nil
        conn.cancel()
        onClosed(self)
    }
}
