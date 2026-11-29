import Foundation

/// Constant-delay FIFO lookahead voiceprint gate for 16kHz mono S16LE PCM streams.
///
/// Exact 1:1 port of Android AudioBridge v2.0 VoiceprintGate:
/// 1. Exact 1:1 signal length preservation: every 20ms input chunk pushes 1 frame into the FIFO
///    and pops 1 frame of the EXACT same length out (640B in -> 640B out).
/// 2. Non-mutating frame tagging: each 20ms frame keeps its original raw PCM intact for accurate
///    CAM++ scoring, plus an `allow` verdict. Non-user frames emit exact-length zero bytes.
/// 3. Decoupled lookahead (34 frames = 680ms) vs model context (up to 18 verified-allow history
///    frames = 360ms + pending queue frames, up to ~1.04s total).
/// 4. Async background scoring on a dedicated thread using NSCondition so the 20ms streaming
///    thread stays strictly non-blocking and jitter-free.
final class VoiceprintGate {
    private static let delayFrames = 34        // 680ms fixed FIFO lookahead
    private static let histFrames = 18         // 360ms verified-allow history for context
    private static let prerollFrames = 4       // 80ms leading consonant protection
    private static let tailHoldFrames = 4      // 80ms trailing consonant protection
    private static let scoreStepFrames = 10    // re-score every 200ms while voiced
    private static let minFirstVoiced = 16     // >= 320ms voiced before first check
    private static let headUrgentIdx = 6       // force final check when unjudged frame <= 120ms from exit

    private final class Frame {
        let raw: Data
        let voiced: Bool
        let seq: Int64
        var allow: Bool
        var judged: Bool

        init(raw: Data, voiced: Bool, seq: Int64, allow: Bool, judged: Bool) {
            self.raw = raw
            self.voiced = voiced
            self.seq = seq
            self.allow = allow
            self.judged = judged
        }
    }

    private let engine: VoiceprintEngine
    private let rate: Int
    private let channels: Int

    private let cond = NSCondition()
    private var queue: [Frame] = []
    private var verifiedHistory: [Frame] = []

    private var fifoActive: Bool = false
    private var closed: Bool = false
    private var scoreRequested: Bool = false
    private var scoreRunning: Bool = false
    private var nextSeq: Int64 = 1
    private var framesSinceScore: Int64 = 0
    private var lastAllowedVoicedSeq: Int64 = -1000
    private var lastRejectedLogMs: Int64 = 0
    private var scorerThread: Thread?

    init(engine: VoiceprintEngine, rate: Int = 16_000, channels: Int = 1) {
        self.engine = engine
        self.rate = rate
        self.channels = channels

        let thread = Thread { [weak self] in
            self?.scorerLoop()
        }
        thread.name = "VpFifoScorer"
        thread.qualityOfService = .userInitiated
        self.scorerThread = thread
        thread.start()
    }

    deinit {
        close()
    }

    func close() {
        cond.lock()
        closed = true
        cond.broadcast()
        cond.unlock()
        scorerThread?.cancel()
    }

    private func ensureFifoPreloadedLocked(chunkLen: Int) {
        if fifoActive { return }
        fifoActive = true
        let silence = Data(count: chunkLen)
        for _ in 0..<Self.delayFrames {
            queue.append(Frame(raw: silence, voiced: false, seq: 0, allow: false, judged: true))
        }
    }

    func process(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        if rate != 16_000 || channels != 1 {
            return data
        }

        let gateOn = engine.isGateActive()
        let chunk = Data(data)

        cond.lock()
        defer { cond.unlock() }

        // If gate has never been activated on this stream, zero-latency passthrough.
        if !gateOn && !fifoActive {
            return chunk
        }
        ensureFifoPreloadedLocked(chunkLen: chunk.count)

        let rms = VoiceprintEngine.pcmRms(chunk)
        let voiced = gateOn && (rms >= Double(engine.getVadRms()))
        let seq = nextSeq
        nextSeq += 1

        // When gate is turned off mid-stream, keep FIFO length constant and allow all frames.
        let incoming = Frame(
            raw: chunk,
            voiced: voiced,
            seq: seq,
            allow: !gateOn,
            judged: !gateOn || !voiced
        )
        queue.append(incoming)

        if gateOn {
            framesSinceScore += 1
            if shouldTriggerScoreLocked() {
                scoreRequested = true
                framesSinceScore = 0
                cond.broadcast()
            }

            // If the head frame is voiced, unjudged, and a score is currently in flight,
            // wait briefly (<= 35ms) so its verdict lands before pop.
            if let headPeek = queue.first, headPeek.voiced, !headPeek.judged {
                if !scoreRunning && !scoreRequested {
                    scoreRequested = true
                    cond.broadcast()
                }
                let deadline = Date().addingTimeInterval(0.035)
                while !closed && !headPeek.judged && Date() < deadline {
                    _ = cond.wait(until: deadline)
                }
            }
        }

        // Strictly 1-in, 1-out: signal length is ALWAYS identical to input length.
        let outFrame = queue.removeFirst()

        if outFrame.allow && outFrame.voiced {
            verifiedHistory.append(outFrame)
            if verifiedHistory.count > Self.histFrames {
                verifiedHistory.removeFirst(verifiedHistory.count - Self.histFrames)
            }
        } else if !outFrame.allow && outFrame.voiced {
            // Non-user voice detected: drop stale verified history so fresh user voice isn't mixed
            verifiedHistory.removeAll(keepingCapacity: true)
        }

        if outFrame.allow {
            return outFrame.raw
        }
        // Replace non-user audio with silence of the EXACT same byte length
        return Data(count: outFrame.raw.count)
    }

    private func shouldTriggerScoreLocked() -> Bool {
        var voicedCount = 0
        var unjudgedVoiced = 0
        var firstUnjudgedIdx = -1

        for (idx, f) in queue.enumerated() {
            if f.voiced {
                voicedCount += 1
                if !f.judged {
                    unjudgedVoiced += 1
                    if firstUnjudgedIdx < 0 {
                        firstUnjudgedIdx = idx
                    }
                }
            }
        }

        if unjudgedVoiced == 0 { return false }
        // Urgent trigger: an unjudged voiced frame is approaching the exit of the FIFO
        if firstUnjudgedIdx >= 0 && firstUnjudgedIdx <= Self.headUrgentIdx && voicedCount >= 10 {
            return true
        }
        // Regular cadence: score every ~200ms once we have >= 320ms of voiced speech
        return framesSinceScore >= Int64(Self.scoreStepFrames) && voicedCount >= Self.minFirstVoiced
    }

    private func scorerLoop() {
        while true {
            var pcmToScore = Data()
            var windowStartSeq: Int64 = 0
            var windowEndSeq: Int64 = 0

            cond.lock()
            while !closed && !scoreRequested {
                cond.wait()
            }
            if closed {
                cond.unlock()
                return
            }
            scoreRequested = false
            scoreRunning = true

            let qList = queue
            // Prefer from the first non-rejected (allow or unjudged) voiced frame so older
            // rejected game audio near the head cannot poison fresh user speech near the tail.
            var startIdx = -1
            var freshVoiced = 0
            for (i, f) in qList.enumerated() {
                if f.voiced && (f.allow || !f.judged) {
                    if startIdx < 0 { startIdx = i }
                    freshVoiced += 1
                }
            }
            // If fresh tail is too short (< 12 frames = 240ms), fall back to all voiced frames in queue
            if startIdx < 0 || freshVoiced < 12 {
                startIdx = -1
                var allVoiced = 0
                for (i, f) in qList.enumerated() {
                    if f.voiced {
                        if startIdx < 0 { startIdx = i }
                        allVoiced += 1
                    }
                }
                if startIdx < 0 || allVoiced < 10 {
                    scoreRunning = false
                    cond.broadcast()
                    cond.unlock()
                    continue
                }
            }

            var endIdx = qList.count - 1
            while endIdx > startIdx && !qList[endIdx].voiced {
                endIdx -= 1
            }

            windowStartSeq = qList[startIdx].seq
            windowEndSeq = qList[endIdx].seq

            pcmToScore.reserveCapacity(36_000)
            // Only prepend verified user history when this speech continues seamlessly (no rejected gap)
            let canUseHistory = !verifiedHistory.isEmpty
                && (windowStartSeq - lastAllowedVoicedSeq) <= 45
            if canUseHistory {
                for hf in verifiedHistory {
                    pcmToScore.append(hf.raw)
                }
            }
            for i in startIdx...endIdx {
                pcmToScore.append(qList[i].raw)
            }
            cond.unlock()

            var res: VoiceprintEngine.ScoreResult? = nil
            if pcmToScore.count >= 6400 { // >= 200ms
                res = engine.score(pcmToScore)
            }

            cond.lock()
            scoreRunning = false
            if let r = res {
                if r.passed {
                    let allowFrom = windowStartSeq - Int64(Self.prerollFrames)
                    let allowTo = windowEndSeq + Int64(Self.tailHoldFrames)
                    for f in queue {
                        if f.seq >= allowFrom && f.seq <= allowTo {
                            f.allow = true
                            f.judged = true
                        }
                    }
                    if windowEndSeq > lastAllowedVoicedSeq {
                        lastAllowedVoicedSeq = windowEndSeq
                    }
                    engine.addLog(
                        "ALLOW \(r.bestDisplay()) " + String(format: "sim=%.2f (%.0fms)", r.similarity, r.inferMs)
                    )
                } else {
                    for f in queue {
                        if f.seq >= windowStartSeq && f.seq <= windowEndSeq && !f.allow {
                            f.judged = true
                        }
                    }
                    let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
                    if nowMs - lastRejectedLogMs >= 800 {
                        lastRejectedLogMs = nowMs
                        engine.addLog(
                            "MUTE best=\(r.bestDisplay()) " + String(format: "sim=%.2f < %.2f (%.0fms)", r.similarity, r.threshold, r.inferMs)
                        )
                    }
                }
            }
            cond.broadcast()
            cond.unlock()
        }
    }
}
