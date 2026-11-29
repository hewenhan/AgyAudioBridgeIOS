import Foundation
import onnxruntime_objc

/// On-device Alibaba 3D-Speaker CAM++ speaker verification engine
/// (pure Swift Kaldi Fbank + ONNX Runtime ARM64).
///
/// Supports multi-template (multi-scenario) enrollment sets with centroid + max-similarity scoring,
/// adaptive silence trimming, and JSON persistence to Documents/voiceprints.json.
final class VoiceprintEngine {
    static let shared = VoiceprintEngine()

    static let sampleRate: Int = 16_000
    static let winLen: Int = 400       // 25ms
    static let hopLen: Int = 160       // 10ms
    static let nFft: Int = 512
    static let nBins: Int = 257        // nFft / 2 + 1
    static let nMels: Int = 80

    private static let modelResource = "campplus_zh_en"
    private static let modelExtension = "onnx"
    private static let storeFileName = "voiceprints.json"

    struct Template {
        let tag: String
        let embedding: [Float]
        let activeSec: Double
        let rms: Double
    }

    struct Profile: Identifiable {
        var id: String { name }
        let name: String
        let centroid: [Float]
        let templates: [Template]
        let created: String
        let activeSec: Double
        let rms: Double

        func summaryTags() -> String {
            if templates.count <= 1 {
                return templates.first?.tag ?? "单条"
            }
            let tags = templates.map { $0.tag }.joined(separator: "/")
            return "\(templates.count)场景: \(tags)"
        }
    }

    struct ScoreResult {
        let similarity: Float
        let bestName: String?
        let bestTag: String?
        let passed: Bool
        let threshold: Float
        let inferMs: Float

        func bestDisplay() -> String {
            guard let name = bestName else { return "无" }
            guard let tag = bestTag, !tag.isEmpty, tag != "单条" else { return name }
            return "\(name)[\(tag)]"
        }
    }

    enum EngineError: LocalizedError {
        case modelNotReady(String)
        case speechTooShortOrQuiet(Double)
        case embeddingFailed
        case emptyTemplates

        var errorDescription: String? {
            switch self {
            case .modelNotReady(let err):
                return "声纹模型未就绪: \(err)"
            case .speechTooShortOrQuiet(let rms):
                return String(format: "有效语音太短或音量过低 (RMS=%.1f)，请对着设备清晰说出整句", rms)
            case .embeddingFailed:
                return "声纹提取失败，请重新录制"
            case .emptyTemplates:
                return "至少需要 1 条有效场景录音"
            }
        }
    }

    // Precomputed DSP tables
    private var poveyWindow = [Float](repeating: 0, count: VoiceprintEngine.winLen)
    private var melFilterbank = [[Float]](
        repeating: [Float](repeating: 0, count: VoiceprintEngine.nBins),
        count: VoiceprintEngine.nMels
    )
    private var bitRev = [Int](repeating: 0, count: VoiceprintEngine.nFft)
    private var fftCos = [Float](repeating: 0, count: VoiceprintEngine.nFft / 2)
    private var fftSin = [Float](repeating: 0, count: VoiceprintEngine.nFft / 2)

    // ONNX Runtime state
    private let loadLock = NSLock()
    private let inferLock = NSLock()
    private var ortEnv: ORTEnv?
    private var ortSession: ORTSession?
    private var inputName: String?
    private var outputName: String?
    private var rawModelReady: Bool = false
    private var rawModelError: String? = nil

    // Persistent config & profiles (protected by storeLock)
    private let storeLock = NSLock()
    private let storeURL: URL
    private var rawEnabled: Bool = true
    private var rawThreshold: Float = 0.46
    private var rawVadRms: Int = 85
    private var profileOrder: [String] = []
    private var profilesMap: [String: Profile] = [:]

    // Recent decision logs (max 8 entries, protected by logsLock)
    private let logsLock = NSLock()
    private var rawRecentLogs: [String] = []

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        self.storeURL = docs.appendingPathComponent(Self.storeFileName)
        initDspTables()
        loadStore()
    }

    // MARK: - Model Lifecycle

    func preloadAsync() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.ensureLoaded()
        }
    }

    func ensureLoaded() {
        loadLock.lock()
        defer { loadLock.unlock() }
        if rawModelReady { return }

        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            guard let modelPath = Bundle.main.path(
                forResource: Self.modelResource,
                ofType: Self.modelExtension
            ) else {
                throw NSError(
                    domain: "VoiceprintEngine",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Bundle missing \(Self.modelResource).\(Self.modelExtension)"]
                )
            }
            let env = try ORTEnv(loggingLevel: .warning)
            let opts = try ORTSessionOptions()
            try opts.setIntraOpNumThreads(2)
            try opts.setGraphOptimizationLevel(.all)
            let session = try ORTSession(env: env, modelPath: modelPath, sessionOptions: opts)
            let inNames = try session.inputNames()
            let outNames = try session.outputNames()
            guard let firstIn = inNames.first, let firstOut = outNames.first else {
                throw NSError(
                    domain: "VoiceprintEngine",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "ONNX model missing input/output names"]
                )
            }

            self.ortEnv = env
            self.ortSession = session
            self.inputName = firstIn
            self.outputName = firstOut
            self.rawModelReady = true
            self.rawModelError = nil

            let ms = Float(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
            addLog(String(format: "MODEL_READY (%.0fms)", ms))
        } catch {
            self.rawModelReady = false
            self.rawModelError = error.localizedDescription
            addLog("MODEL_ERR \(error.localizedDescription)")
        }
    }

    func isModelReady() -> Bool {
        loadLock.lock()
        let v = rawModelReady
        loadLock.unlock()
        return v
    }

    func getModelError() -> String? {
        loadLock.lock()
        let v = rawModelError
        loadLock.unlock()
        return v
    }

    // MARK: - Settings & Profiles

    func isEnabled() -> Bool {
        storeLock.lock()
        let v = rawEnabled
        storeLock.unlock()
        return v
    }

    func getThreshold() -> Float {
        storeLock.lock()
        let v = rawThreshold
        storeLock.unlock()
        return v
    }

    func getVadRms() -> Int {
        storeLock.lock()
        let v = rawVadRms
        storeLock.unlock()
        return v
    }

    func isGateActive() -> Bool {
        let ready = isModelReady()
        storeLock.lock()
        let active = rawEnabled && !profilesMap.isEmpty && ready
        storeLock.unlock()
        return active
    }

    func setEnabled(_ enabled: Bool) {
        storeLock.lock()
        rawEnabled = enabled
        saveStoreLocked()
        storeLock.unlock()
        addLog("GATE \(enabled ? "ON" : "OFF")")
    }

    func setThreshold(_ thr: Float) {
        let clamped = max(0.15, min(0.90, (thr * 100.0).rounded() / 100.0))
        storeLock.lock()
        rawThreshold = clamped
        saveStoreLocked()
        storeLock.unlock()
    }

    func listProfiles() -> [Profile] {
        storeLock.lock()
        let list = profileOrder.compactMap { profilesMap[$0] }
        storeLock.unlock()
        return list
    }

    func getTotalTemplateCount() -> Int {
        storeLock.lock()
        var n = 0
        for name in profileOrder {
            if let p = profilesMap[name] {
                n += max(1, p.templates.count)
            }
        }
        storeLock.unlock()
        return n
    }

    @discardableResult
    func deleteProfile(_ name: String) -> Bool {
        storeLock.lock()
        let removed = profilesMap.removeValue(forKey: name) != nil
        if removed {
            profileOrder.removeAll { $0 == name }
            saveStoreLocked()
        }
        storeLock.unlock()
        if removed {
            addLog("DELETE \(name)")
        }
        return removed
    }

    func getRecentLogs() -> [String] {
        logsLock.lock()
        let copy = rawRecentLogs
        logsLock.unlock()
        return copy
    }

    func addLog(_ msg: String) {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "HH:mm:ss"
        let ts = df.string(from: Date())
        logsLock.lock()
        rawRecentLogs.append("[\(ts)] \(msg)")
        if rawRecentLogs.count > 8 {
            rawRecentLogs.removeFirst(rawRecentLogs.count - 8)
        }
        logsLock.unlock()
    }

    // MARK: - Enrollment & Scoring

    func extractTemplate(tag: String, rawPcm: Data) throws -> Template {
        ensureLoaded()
        if !isModelReady() {
            throw EngineError.modelNotReady(getModelError() ?? "unknown")
        }
        let active = Self.stripSilenceAdaptive(rawPcm)
        let usePcm = (active.count >= 16_000) ? active : rawPcm // >= 0.5s voiced
        let rms = Self.pcmRms(usePcm)
        if usePcm.count < 12_800 || rms < 18.0 {
            throw EngineError.speechTooShortOrQuiet(rms)
        }
        guard let emb = embed(usePcm) else {
            throw EngineError.embeddingFailed
        }
        let activeSec = Double(usePcm.count) / 32_000.0
        return Template(tag: tag, embedding: emb, activeSec: activeSec, rms: rms)
    }

    func enroll(name: String, rawPcm: Data) throws -> Profile {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let tpl = try extractTemplate(tag: "单条", rawPcm: rawPcm)
        let ms = Float(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        let prof = saveTemplatesAsProfile(name: name, templates: [tpl])
        addLog("ENROLL \(name) " + String(format: "(%.1fs %.0fms)", prof.activeSec, ms))
        return prof
    }

    func enrollSet(name: String, templates: [Template]) throws -> Profile {
        guard !templates.isEmpty else {
            throw EngineError.emptyTemplates
        }
        let prof = saveTemplatesAsProfile(name: name, templates: templates)
        addLog("ENROLL_SET \(name) " + String(format: "(%d场景 %.1fs)", prof.templates.count, prof.activeSec))
        return prof
    }

    private func saveTemplatesAsProfile(name: String, templates: [Template]) -> Profile {
        let centroid = Self.computeCentroid(templates)
        var totalSec = 0.0
        var sumRms = 0.0
        for t in templates {
            totalSec += t.activeSec
            sumRms += t.rms
        }
        let avgRms = sumRms / Double(templates.count)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm"
        let ts = df.string(from: Date())

        let prof = Profile(
            name: name,
            centroid: centroid,
            templates: templates,
            created: ts,
            activeSec: totalSec,
            rms: avgRms
        )
        storeLock.lock()
        if profilesMap[name] == nil {
            profileOrder.append(name)
        }
        profilesMap[name] = prof
        rawEnabled = true
        saveStoreLocked()
        storeLock.unlock()
        return prof
    }

    func score(_ rawPcm: Data) -> ScoreResult {
        ensureLoaded()
        storeLock.lock()
        let snapshot = profileOrder.compactMap { profilesMap[$0] }
        let thr = rawThreshold
        storeLock.unlock()

        if snapshot.isEmpty || !isModelReady() {
            return ScoreResult(similarity: 1.0, bestName: nil, bestTag: nil, passed: true, threshold: thr, inferMs: 0)
        }

        let t0 = DispatchTime.now().uptimeNanoseconds
        let active = Self.stripSilenceAdaptive(rawPcm)
        let usePcm = (active.count >= 12_800) ? active : rawPcm // >= 0.4s voiced
        let embOpt = embed(usePcm)
        let ms = Float(DispatchTime.now().uptimeNanoseconds - t0) / 1e6

        guard let emb = embOpt else {
            return ScoreResult(similarity: -1.0, bestName: nil, bestTag: nil, passed: false, threshold: thr, inferMs: ms)
        }

        var bestSim: Float = -1.0
        var bestName: String? = nil
        var bestTag: String? = nil

        for p in snapshot {
            if !p.centroid.isEmpty {
                let cs = Self.dot(emb, p.centroid)
                if cs > bestSim {
                    bestSim = cs
                    bestName = p.name
                    bestTag = (p.templates.count > 1) ? "均值" : "单条"
                }
            }
            for t in p.templates {
                let s = Self.dot(emb, t.embedding)
                if s > bestSim {
                    bestSim = s
                    bestName = p.name
                    bestTag = t.tag
                }
            }
        }

        return ScoreResult(
            similarity: bestSim,
            bestName: bestName,
            bestTag: bestTag,
            passed: bestSim >= thr,
            threshold: thr,
            inferMs: ms
        )
    }

    func embed(_ pcmS16Le: Data) -> [Float]? {
        guard isModelReady(), pcmS16Le.count >= Self.winLen * 2 else { return nil }
        guard let fbank = extractKaldiFbank(pcmS16Le) else { return nil }
        let nFrames = fbank.count / Self.nMels
        guard nFrames > 0 else { return nil }

        let fbankData = fbank.withUnsafeBufferPointer { Data(buffer: $0) }

        inferLock.lock()
        defer { inferLock.unlock() }
        guard let session = ortSession, let inName = inputName, let outName = outputName else {
            return nil
        }

        do {
            let inputMutableData = NSMutableData(data: fbankData)
            let shape: [NSNumber] = [1, NSNumber(value: nFrames), NSNumber(value: Self.nMels)]
            let tensor = try ORTValue(
                tensorData: inputMutableData,
                elementType: .float,
                shape: shape
            )
            let outputs = try withExtendedLifetime(inputMutableData) {
                try session.run(
                    withInputs: [inName: tensor],
                    outputNames: Set([outName]),
                    runOptions: nil
                )
            }
            guard let outVal = outputs[outName] else { return nil }
            let outData = try outVal.tensorData() as Data
            let floatCount = outData.count / MemoryLayout<Float>.size
            guard floatCount > 0 else { return nil }

            var vec = [Float](repeating: 0, count: floatCount)
            outData.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    _ = vec.withUnsafeMutableBytes { dst in
                        memcpy(dst.baseAddress!, base, floatCount * MemoryLayout<Float>.size)
                    }
                }
            }
            return Self.l2Normalize(vec)
        } catch {
            return nil
        }
    }

    // MARK: - Pure Swift Kaldi Fbank + Radix-2 FFT

    private func extractKaldiFbank(_ pcm: Data) -> [Float]? {
        let nSamples = pcm.count / 2
        if nSamples < Self.winLen { return nil }
        let nFrames = 1 + (nSamples - Self.winLen) / Self.hopLen
        if nFrames < 10 { return nil }

        var pre = [Float](repeating: 0, count: nSamples)
        pcm.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let firstSample = Int16(bitPattern: UInt16(ptr[0]) | (UInt16(ptr[1]) << 8))
            var prev = Float(firstSample)
            pre[0] = prev * 0.03
            for i in 1..<nSamples {
                let s = Int16(bitPattern: UInt16(ptr[2 * i]) | (UInt16(ptr[2 * i + 1]) << 8))
                let cur = Float(s)
                pre[i] = cur - 0.97 * prev
                prev = cur
            }
        }

        var fbank = [Float](repeating: 0, count: nFrames * Self.nMels)
        var colMean = [Float](repeating: 0, count: Self.nMels)
        var re = [Float](repeating: 0, count: Self.nFft)
        var im = [Float](repeating: 0, count: Self.nFft)
        var power = [Float](repeating: 0, count: Self.nBins)

        for f in 0..<nFrames {
            let base = f * Self.hopLen
            var mean: Float = 0
            for i in 0..<Self.winLen {
                mean += pre[base + i]
            }
            mean /= Float(Self.winLen)

            for i in 0..<Self.winLen {
                re[i] = (pre[base + i] - mean) * poveyWindow[i]
                im[i] = 0
            }
            for i in Self.winLen..<Self.nFft {
                re[i] = 0
                im[i] = 0
            }

            fft512(&re, &im)

            for k in 0..<Self.nBins {
                power[k] = re[k] * re[k] + im[k] * im[k]
            }

            let outOff = f * Self.nMels
            for m in 0..<Self.nMels {
                let filt = melFilterbank[m]
                var energy: Float = 0
                for k in 0..<Self.nBins {
                    let w = filt[k]
                    if w > 0 {
                        energy += power[k] * w
                    }
                }
                let logE = logf(max(energy, 1e-10))
                fbank[outOff + m] = logE
                colMean[m] += logE
            }
        }

        // Utterance-level Cepstral Mean Normalization (CMN)
        let invFrames = 1.0 / Float(nFrames)
        for m in 0..<Self.nMels {
            colMean[m] *= invFrames
        }
        for f in 0..<nFrames {
            let outOff = f * Self.nMels
            for m in 0..<Self.nMels {
                fbank[outOff + m] -= colMean[m]
            }
        }
        return fbank
    }

    private func initDspTables() {
        for i in 0..<Self.winLen {
            let hann = 0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(Self.winLen - 1))
            poveyWindow[i] = Float(pow(hann, 0.85))
        }
        let bits = 9 // log2(512)
        for i in 0..<Self.nFft {
            var r = 0
            for b in 0..<bits {
                r = (r << 1) | ((i >> b) & 1)
            }
            bitRev[i] = r
        }
        for i in 0..<(Self.nFft / 2) {
            let ang = -2.0 * Double.pi * Double(i) / Double(Self.nFft)
            fftCos[i] = Float(cos(ang))
            fftSin[i] = Float(sin(ang))
        }

        let lowMel = Self.hzToMel(20.0)
        let highMel = Self.hzToMel(Double(Self.sampleRate) / 2.0)
        var melPts = [Double](repeating: 0, count: Self.nMels + 2)
        for i in 0..<(Self.nMels + 2) {
            melPts[i] = lowMel + (highMel - lowMel) * Double(i) / Double(Self.nMels + 1)
        }
        var fftMels = [Double](repeating: 0, count: Self.nBins)
        for k in 0..<Self.nBins {
            let hz = (Double(Self.sampleRate) / 2.0) * Double(k) / (Double(Self.nFft) / 2.0)
            fftMels[k] = Self.hzToMel(hz)
        }
        for m in 0..<Self.nMels {
            let ml = melPts[m]
            let mc = melPts[m + 1]
            let mr = melPts[m + 2]
            for k in 0..<Self.nBins {
                let fm = fftMels[k]
                let left = (fm - ml) / max(1e-6, mc - ml)
                let right = (mr - fm) / max(1e-6, mr - mc)
                melFilterbank[m][k] = Float(max(0.0, min(left, right)))
            }
        }
    }

    private func fft512(_ re: inout [Float], _ im: inout [Float]) {
        for i in 0..<Self.nFft {
            let j = bitRev[i]
            if i < j {
                re.swapAt(i, j)
                im.swapAt(i, j)
            }
        }
        var size = 2
        while size <= Self.nFft {
            let half = size >> 1
            let step = Self.nFft / size
            var i = 0
            while i < Self.nFft {
                var tw = 0
                for j in 0..<half {
                    let idx1 = i + j
                    let idx2 = idx1 + half
                    let wr = fftCos[tw]
                    let wi = fftSin[tw]
                    let tr = wr * re[idx2] - wi * im[idx2]
                    let ti = wr * im[idx2] + wi * re[idx2]
                    re[idx2] = re[idx1] - tr
                    im[idx2] = im[idx1] - ti
                    re[idx1] += tr
                    im[idx1] += ti
                    tw += step
                }
                i += size
            }
            size <<= 1
        }
    }

    private static func hzToMel(_ f: Double) -> Double {
        1127.0 * log(1.0 + f / 700.0)
    }

    private static func computeCentroid(_ templates: [Template]) -> [Float] {
        guard let first = templates.first else { return [] }
        let dim = first.embedding.count
        var avg = [Float](repeating: 0, count: dim)
        for t in templates {
            let limit = min(dim, t.embedding.count)
            for i in 0..<limit {
                avg[i] += t.embedding[i]
            }
        }
        return l2Normalize(avg)
    }

    private static func l2Normalize(_ v: [Float]) -> [Float] {
        var sum: Double = 0.0
        for x in v {
            sum += Double(x) * Double(x)
        }
        let norm = Float(sqrt(sum))
        if norm <= 0 { return [Float](repeating: 0, count: v.count) }
        return v.map { $0 / norm }
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        var s: Float = 0
        for i in 0..<n {
            s += a[i] * b[i]
        }
        return s
    }

    static func pcmRms(_ data: Data, offset: Int = 0, length: Int? = nil) -> Double {
        let len = length ?? (data.count - offset)
        let n = len / 2
        if n <= 0 || offset < 0 || offset + len > data.count { return 0.0 }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0.0 }
            var sumSq: Double = 0.0
            var i = 0
            while i + 1 < len {
                let s = Int16(bitPattern: UInt16(ptr[offset + i]) | (UInt16(ptr[offset + i + 1]) << 8))
                let d = Double(s)
                sumSq += d * d
                i += 2
            }
            return sqrt(sumSq / Double(n))
        }
    }

    /// Adaptive silence trimmer: adapts VAD energy threshold to utterance peak
    /// so soft whispers are preserved while dead silence frames are cleanly removed.
    static func stripSilenceAdaptive(_ pcm: Data) -> Data {
        let chunk = 640 // 20ms @ 16kHz mono
        let nChunks = pcm.count / chunk
        if nChunks <= 0 { return pcm }
        var rmsArr = [Double](repeating: 0, count: nChunks)
        var peakRms: Double = 0.0
        for i in 0..<nChunks {
            let r = pcmRms(pcm, offset: i * chunk, length: chunk)
            rmsArr[i] = r
            if r > peakRms { peakRms = r }
        }
        let thr = max(22.0, min(65.0, peakRms * 0.16))
        var flags = [Bool](repeating: false, count: nChunks)
        for i in 0..<nChunks {
            flags[i] = rmsArr[i] >= thr
        }
        var out = Data()
        out.reserveCapacity(pcm.count)
        pcm.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<nChunks {
                var keep = false
                let lo = max(0, i - 2)
                let hi = min(nChunks - 1, i + 2)
                for j in lo...hi {
                    if flags[j] {
                        keep = true
                        break
                    }
                }
                if keep {
                    out.append(base.advanced(by: i * chunk).assumingMemoryBound(to: UInt8.self), count: chunk)
                }
            }
        }
        return out
    }

    // MARK: - Persistence (Documents/voiceprints.json)

    private static func parseFloatArray(_ raw: Any?) -> [Float]? {
        guard let arr = raw as? [NSNumber], !arr.isEmpty else { return nil }
        return l2Normalize(arr.map { $0.floatValue })
    }

    private func loadStore() {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return }
        do {
            let data = try Data(contentsOf: storeURL)
            guard let root = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                return
            }
            storeLock.lock()
            defer { storeLock.unlock() }

            if let en = root["enabled"] as? Bool {
                rawEnabled = en
            }
            if let thr = root["threshold"] as? NSNumber {
                rawThreshold = thr.floatValue
            }
            if let vr = root["vad_rms"] as? NSNumber {
                rawVadRms = vr.intValue
                if rawVadRms == 120 { rawVadRms = 85 }
            }

            profileOrder.removeAll()
            profilesMap.removeAll()

            if let pObj = root["profiles"] as? [String: [String: Any]] {
                for name in pObj.keys.sorted() {
                    guard let item = pObj[name] else { continue }
                    let created = item["created"] as? String ?? ""
                    let activeSec = (item["active_sec"] as? NSNumber)?.doubleValue ?? 0
                    let rms = (item["rms"] as? NSNumber)?.doubleValue ?? 0

                    var tpls: [Template] = []
                    if let tplArr = item["templates"] as? [[String: Any]], !tplArr.isEmpty {
                        for (idx, tObj) in tplArr.enumerated() {
                            if let emb = Self.parseFloatArray(tObj["embedding"]) {
                                let tag = tObj["tag"] as? String ?? "场景\(idx + 1)"
                                let tSec = (tObj["active_sec"] as? NSNumber)?.doubleValue ?? 0
                                let tRms = (tObj["rms"] as? NSNumber)?.doubleValue ?? 0
                                tpls.append(Template(tag: tag, embedding: emb, activeSec: tSec, rms: tRms))
                            }
                        }
                        if !tpls.isEmpty {
                            let centroid = Self.parseFloatArray(item["embedding"]) ?? Self.computeCentroid(tpls)
                            profileOrder.append(name)
                            profilesMap[name] = Profile(
                                name: name,
                                centroid: centroid,
                                templates: tpls,
                                created: created,
                                activeSec: activeSec,
                                rms: rms
                            )
                        }
                    } else if let emb = Self.parseFloatArray(item["embedding"]) {
                        let single = Template(tag: "单条", embedding: emb, activeSec: activeSec, rms: rms)
                        profileOrder.append(name)
                        profilesMap[name] = Profile(
                            name: name,
                            centroid: emb,
                            templates: [single],
                            created: created,
                            activeSec: activeSec,
                            rms: rms
                        )
                    }
                }
            }
        } catch {
            // Ignore malformed file on startup
        }
    }

    private func saveStoreLocked() {
        var pObj: [String: Any] = [:]
        for name in profileOrder {
            guard let p = profilesMap[name] else { continue }
            var tplArr: [[String: Any]] = []
            for t in p.templates {
                tplArr.append([
                    "tag": t.tag,
                    "embedding": t.embedding.map { Double($0) },
                    "active_sec": t.activeSec,
                    "rms": t.rms,
                ])
            }
            pObj[p.name] = [
                "embedding": p.centroid.map { Double($0) },
                "templates": tplArr,
                "created": p.created,
                "active_sec": p.activeSec,
                "rms": p.rms,
            ]
        }
        let root: [String: Any] = [
            "enabled": rawEnabled,
            "threshold": Double(rawThreshold),
            "vad_rms": rawVadRms,
            "profiles": pObj,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted]) {
            try? data.write(to: storeURL, options: [.atomic])
        }
    }
}
