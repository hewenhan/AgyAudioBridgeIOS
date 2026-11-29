import AVFoundation
import Foundation

/// Full-duplex hardware-AEC audio engine built on a single shared AVAudioEngine + VoiceProcessingIO.
///
/// Running both capture (inputNode) and playback (AVAudioPlayerNode) inside the SAME AVAudioEngine
/// guarantees Apple's VoiceProcessingIO AudioUnit has an exact reference signal for acoustic echo
/// cancellation (AEC) and noise suppression (NS), while supporting seamless route changes across
/// built-in speaker, wired headsets, and AirPods/Bluetooth HFP.
final class AudioIOEngine: NSObject {
    static let micSampleRate: Double = 16_000.0
    static let micChunkBytes: Int = 640 // 20ms @ 16kHz mono s16le

    private let ioQueue = DispatchQueue(label: "com.agyaudiobridge.audioio", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()

    private var playerAttached = false
    private var isEngineRunning = false
    private var voiceProcessingRequested = true
    private(set) var voiceProcessingActive = false

    // Mic conversion state (accessed only on AVAudioEngine tap thread / ioQueue)
    private let micStateLock = NSLock()
    private var micConverter: AVAudioConverter?
    private var micTargetFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: AudioIOEngine.micSampleRate,
        channels: 1,
        interleaved: true
    )!
    private var micAccumulator = Data()
    private var micSink: ((Data) -> Void)?
    private var captureSink: ((Data, Int) -> Void)?
    private var levelHandler: ((Int, Int) -> Void)?
    private let captureSerializeLock = NSLock()

    // Speaker conversion state (accessed on ioQueue)
    private var mixerFormat: AVAudioFormat?
    private var speakerRate: Int = 24_000
    private var speakerSourceFormat: AVAudioFormat?
    private var speakerConverter: AVAudioConverter?
    private var speakerScheduledCount: Int = 0
    private let maxScheduledBuffers: Int = 180

    private var observersInstalled = false
    private var shouldRun = false

    var onLog: ((String) -> Void)?
    var onRouteChanged: ((String) -> Void)?

    deinit {
        stop()
        removeObservers()
    }

    func setMicSink(_ sink: ((Data) -> Void)?) {
        micStateLock.lock()
        micSink = sink
        if sink == nil && captureSink == nil {
            micAccumulator.removeAll(keepingCapacity: true)
        }
        micStateLock.unlock()
    }

    func setLevelHandler(_ handler: ((Int, Int) -> Void)?) {
        micStateLock.lock()
        levelHandler = handler
        micStateLock.unlock()
    }

    /// Capture local 16kHz mono s16le PCM for voiceprint enrollment / testing.
    ///
    /// If the shared AVAudioEngine is already running, taps directly into its converted 16kHz stream
    /// without restarting or disrupting any active TCP audio bridge session.
    /// If stopped, temporarily starts the engine, discards an 80ms warmup transient, records, and stops cleanly.
    func captureLocalPCM(
        seconds: Double,
        voiceProcessing: Bool,
        onProgress: ((Double, Int) -> Void)? = nil
    ) throws -> Data {
        captureSerializeLock.lock()
        defer { captureSerializeLock.unlock() }

        let targetBytes = max(640, Int(seconds * Self.micSampleRate * 2.0))
        let warmupBytes = 2_560 // 80ms hardware DSP startup transient discard

        var startedTemporarily = false
        var startError: Error?
        ioQueue.sync {
            if !self.isEngineRunning {
                self.voiceProcessingRequested = voiceProcessing
                self.installObserversIfNeeded()
                do {
                    try self.startEngineLocked()
                    startedTemporarily = true
                } catch {
                    startError = error
                }
            }
        }
        if let err = startError {
            throw err
        }

        let bufLock = NSLock()
        var captured = Data()
        captured.reserveCapacity(targetBytes + 1280)
        var skipped = 0
        var finished = false
        let doneSem = DispatchSemaphore(value: 0)

        micStateLock.lock()
        captureSink = { chunk, rms in
            bufLock.lock()
            if finished {
                bufLock.unlock()
                return
            }
            if skipped < warmupBytes {
                let needSkip = warmupBytes - skipped
                if chunk.count <= needSkip {
                    skipped += chunk.count
                    bufLock.unlock()
                    return
                } else {
                    skipped = warmupBytes
                    let rem = chunk.suffix(chunk.count - needSkip)
                    let take = min(rem.count, targetBytes - captured.count)
                    if take > 0 {
                        captured.append(rem.prefix(take))
                    }
                }
            } else {
                let take = min(chunk.count, targetBytes - captured.count)
                if take > 0 {
                    captured.append(chunk.prefix(take))
                }
            }
            let curBytes = captured.count
            let nowDone = curBytes >= targetBytes
            if nowDone {
                finished = true
            }
            bufLock.unlock()

            onProgress?(Double(curBytes) / 32_000.0, rms)
            if nowDone {
                doneSem.signal()
            }
        }
        micStateLock.unlock()

        defer {
            micStateLock.lock()
            captureSink = nil
            if micSink == nil {
                micAccumulator.removeAll(keepingCapacity: true)
            }
            micStateLock.unlock()

            if startedTemporarily {
                ioQueue.sync {
                    if !self.shouldRun && self.isEngineRunning {
                        self.stopEngineLocked(deactivateSession: true)
                    }
                }
            }
        }

        _ = doneSem.wait(timeout: .now() + seconds + 2.5)

        bufLock.lock()
        let result = captured
        bufLock.unlock()
        return result
    }

    func start(voiceProcessing: Bool) throws {
        var thrownError: Error?
        ioQueue.sync {
            self.voiceProcessingRequested = voiceProcessing
            self.shouldRun = true
            self.installObserversIfNeeded()
            do {
                try self.startEngineLocked()
            } catch {
                self.shouldRun = false
                thrownError = error
            }
        }
        if let err = thrownError {
            throw err
        }
    }

    func stop() {
        ioQueue.sync {
            self.shouldRun = false
            self.stopEngineLocked(deactivateSession: true)
        }
    }

    func reconfigureVoiceProcessing(_ enabled: Bool) {
        ioQueue.async {
            self.voiceProcessingRequested = enabled
            guard self.shouldRun else { return }
            self.stopEngineLocked(deactivateSession: false)
            do {
                try self.startEngineLocked()
            } catch {
                self.onLog?("Audio restart err: \(error.localizedDescription)")
            }
        }
    }

    func prepareSpeaker(rate: Int) {
        let clamped = max(8_000, min(96_000, rate))
        ioQueue.sync {
            self.speakerRate = clamped
            self.rebuildSpeakerConverterLocked()
            if self.isEngineRunning && !self.playerNode.isPlaying {
                self.playerNode.play()
            }
        }
    }

    func enqueueSpeakerPCM(_ data: Data) {
        guard !data.isEmpty else { return }
        ioQueue.async {
            guard self.isEngineRunning else { return }
            if !self.playerNode.isPlaying {
                self.playerNode.play()
            }
            if self.speakerScheduledCount >= self.maxScheduledBuffers {
                // Drop stale tail pressure instead of growing unbounded latency
                self.playerNode.stop()
                self.playerNode.play()
                self.speakerScheduledCount = 0
            }

            guard let srcFmt = self.speakerSourceFormat,
                  let dstFmt = self.mixerFormat,
                  let converter = self.speakerConverter else {
                return
            }

            let frameCount = UInt32(data.count / 2)
            guard frameCount > 0,
                  let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: frameCount) else {
                return
            }
            srcBuf.frameLength = frameCount
            if let int16Ptr = srcBuf.int16ChannelData?[0] {
                data.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        memcpy(int16Ptr, base, Int(frameCount) * 2)
                    }
                }
            }

            let ratio = dstFmt.sampleRate / srcFmt.sampleRate
            let outCapacity = max(64, UInt32(ceil(Double(frameCount) * ratio)) + 32)
            guard let dstBuf = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: outCapacity) else {
                return
            }

            var provided = false
            var convErr: NSError?
            let status = converter.convert(to: dstBuf, error: &convErr) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return srcBuf
            }

            guard status != .error, convErr == nil, dstBuf.frameLength > 0 else {
                return
            }

            self.speakerScheduledCount += 1
            self.playerNode.scheduleBuffer(dstBuf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.ioQueue.async {
                    guard let self = self else { return }
                    if self.speakerScheduledCount > 0 {
                        self.speakerScheduledCount -= 1
                    }
                }
            }
        }
    }

    /// Instant barge-in flush for JETSKI-AUDIO/1 'C' frame.
    func clearSpeaker() {
        ioQueue.async {
            guard self.isEngineRunning else { return }
            self.playerNode.stop()
            self.speakerScheduledCount = 0
            self.speakerConverter?.reset()
            self.playerNode.play()
        }
    }

    func currentRouteDescription() -> String {
        let route = AVAudioSession.sharedInstance().currentRoute
        let out = route.outputs.first?.portName ?? "Unknown"
        let inp = route.inputs.first?.portName ?? "Mic"
        return "\(inp) -> \(out)"
    }

    // MARK: - Internal Engine Lifecycle (ioQueue only)

    private func startEngineLocked() throws {
        if isEngineRunning { return }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]
        )
        try? session.setPreferredSampleRate(48_000.0)
        try? session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)

        let inputNode = engine.inputNode
        if voiceProcessingRequested {
            do {
                try inputNode.setVoiceProcessingEnabled(true)
                voiceProcessingActive = true
            } catch {
                voiceProcessingActive = false
                onLog?("VoiceProcessingIO unavailable: \(error.localizedDescription)")
            }
        } else {
            try? inputNode.setVoiceProcessingEnabled(false)
            voiceProcessingActive = false
        }

        if !playerAttached {
            engine.attach(playerNode)
            playerAttached = true
        }

        let hwOutRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let graphRate = hwOutRate > 0 ? hwOutRate : 48_000.0
        let playerFmt = AVAudioFormat(standardFormatWithSampleRate: graphRate, channels: 1)!
        mixerFormat = playerFmt

        engine.disconnectNodeOutput(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: playerFmt)
        rebuildSpeakerConverterLocked()

        let hwInFmt = inputNode.outputFormat(forBus: 0)
        guard hwInFmt.sampleRate > 0, hwInFmt.channelCount > 0 else {
            throw NSError(
                domain: "AudioIOEngine",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid hardware input format (sampleRate=0)"]
            )
        }

        guard let converter = AVAudioConverter(from: hwInFmt, to: micTargetFormat) else {
            throw NSError(
                domain: "AudioIOEngine",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create 16kHz mic AVAudioConverter"]
            )
        }

        micStateLock.lock()
        micConverter = converter
        micAccumulator.removeAll(keepingCapacity: true)
        micStateLock.unlock()

        inputNode.removeTap(onBus: 0)
        let tapFrames = AVAudioFrameCount(max(256, Int(hwInFmt.sampleRate * 0.02)))
        inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: hwInFmt) { [weak self] buffer, _ in
            self?.processMicBuffer(buffer)
        }

        engine.prepare()
        try engine.start()
        playerNode.play()
        isEngineRunning = true
        onRouteChanged?(currentRouteDescription())
        onLog?("AudioEngine started (VP=\(voiceProcessingActive), in=\(Int(hwInFmt.sampleRate))Hz, out=\(Int(graphRate))Hz)")
    }

    private func stopEngineLocked(deactivateSession: Bool) {
        if isEngineRunning {
            engine.inputNode.removeTap(onBus: 0)
            playerNode.stop()
            engine.stop()
            isEngineRunning = false
        }
        speakerScheduledCount = 0
        voiceProcessingActive = false

        micStateLock.lock()
        micConverter = nil
        micAccumulator.removeAll(keepingCapacity: false)
        micStateLock.unlock()

        if deactivateSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func rebuildSpeakerConverterLocked() {
        guard let dstFmt = mixerFormat else { return }
        guard let srcFmt = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(speakerRate),
            channels: 1,
            interleaved: true
        ) else { return }
        speakerSourceFormat = srcFmt
        speakerConverter = AVAudioConverter(from: srcFmt, to: dstFmt)
    }

    private func processMicBuffer(_ inputBuffer: AVAudioPCMBuffer) {
        guard inputBuffer.frameLength > 0 else { return }

        micStateLock.lock()
        guard let converter = micConverter else {
            micStateLock.unlock()
            return
        }
        let targetFmt = micTargetFormat
        let sink = micSink
        let capSink = captureSink
        let lvlHandler = levelHandler

        let ratio = targetFmt.sampleRate / inputBuffer.format.sampleRate
        let outCapacity = max(64, AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 16)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFmt, frameCapacity: outCapacity) else {
            micStateLock.unlock()
            return
        }

        var provided = false
        var convErr: NSError?
        let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error, convErr == nil, outBuf.frameLength > 0,
              let samples = outBuf.int16ChannelData?[0] else {
            micStateLock.unlock()
            return
        }

        let count = Int(outBuf.frameLength)
        let byteCount = count * 2

        // Compute RMS & peak for UI metering
        var sumSq: Double = 0
        var peak: Int = 0
        for i in 0..<count {
            let s = Int(samples[i])
            let a = abs(s)
            if a > peak { peak = a }
            sumSq += Double(s * s)
        }
        let rms = count > 0 ? Int(sqrt(sumSq / Double(count))) : 0

        var readyChunks: [Data] = []
        if sink != nil || capSink != nil {
            let raw = Data(bytes: samples, count: byteCount)
            micAccumulator.append(raw)
            while micAccumulator.count >= AudioIOEngine.micChunkBytes {
                let chunk = Data(micAccumulator.prefix(AudioIOEngine.micChunkBytes))
                micAccumulator.removeFirst(AudioIOEngine.micChunkBytes)
                readyChunks.append(chunk)
            }
        }
        micStateLock.unlock()

        lvlHandler?(rms, peak)
        if let sink = sink {
            for chunk in readyChunks {
                sink(chunk)
            }
        }
        if let capSink = capSink {
            for chunk in readyChunks {
                capSink(chunk, rms)
            }
        }
    }

    // MARK: - AVAudioSession Notifications

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    private func removeObservers() {
        guard observersInstalled else { return }
        observersInstalled = false
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }

        ioQueue.async {
            switch type {
            case .began:
                self.onLog?("Audio interruption began")
                self.stopEngineLocked(deactivateSession: false)
            case .ended:
                self.onLog?("Audio interruption ended")
                if self.shouldRun {
                    do {
                        try self.startEngineLocked()
                    } catch {
                        self.onLog?("Resume after interruption failed: \(error.localizedDescription)")
                    }
                }
            @unknown default:
                break
            }
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        ioQueue.async {
            let desc = self.currentRouteDescription()
            self.onRouteChanged?(desc)
            guard self.shouldRun else { return }
            // Re-sync engine if route change alters hardware sample rate
            let hwRate = self.engine.inputNode.outputFormat(forBus: 0).sampleRate
            if !self.engine.isRunning || hwRate <= 0 {
                self.stopEngineLocked(deactivateSession: false)
                try? self.startEngineLocked()
            }
        }
    }
}
