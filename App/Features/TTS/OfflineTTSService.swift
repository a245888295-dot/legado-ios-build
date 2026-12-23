import Foundation
import CryptoKit

#if canImport(SherpaOnnx)
import SherpaOnnx
#endif

/// 离线 TTS 的错误类型。
enum OfflineTTSError: LocalizedError, Sendable {
    case emptyText
    case modelMissing
    case modelLoadFailed(String)
    case runtimeUnavailable
    case emptyAudio
    case saveFailed

    var errorDescription: String? {
        switch self {
        case .emptyText:
            "朗读文本为空"
        case .modelMissing:
            "未找到离线语音模型。请在 朗读设置 → 离线引擎 中导入 Kokoro 模型。"
        case .modelLoadFailed(let reason):
            "离线语音模型加载失败：\(reason)"
        case .runtimeUnavailable:
            "当前构建未集成 sherpa-onnx，无法使用离线语音。"
        case .emptyAudio:
            "离线语音合成结果为空"
        case .saveFailed:
            "离线语音写入音频文件失败"
        }
    }
}

// MARK: - 音色

struct OfflineTTSVoice: Identifiable, Hashable, Sendable {
    /// Kokoro 的 speaker id（sid）
    let id: Int
    /// 官方音色名，例如 zf_001
    let name: String
    /// 女声 / 男声
    let gender: String

    var displayName: String { "\(name) · \(gender)" }

    /// 给用户的简短名称：zf_001 -> 女声 01，zm_009 -> 男声 09。
    var friendlyName: String {
        let digits = name.split(separator: "_").last.map(String.init) ?? name
        let number = Int(digits).map { String(format: "%02d", $0) } ?? digits
        let prefix = name.hasPrefix("zm_") ? "男声" : "女声"
        return "\(prefix) \(number)"
    }
}

/// Kokoro multi-lang v1.1 的中文音色表（官方 sid → name 映射，见 sherpa-onnx 文档）。
enum OfflineTTSVoiceCatalog {
    static let voices: [OfflineTTSVoice] = {
        let female: [(Int, String)] = [
            (3, "zf_001"), (4, "zf_002"), (5, "zf_003"), (6, "zf_004"), (7, "zf_005"),
            (8, "zf_006"), (9, "zf_007"), (10, "zf_008"), (11, "zf_017"), (12, "zf_018"),
            (13, "zf_019"), (14, "zf_021"), (15, "zf_022"), (16, "zf_023"), (17, "zf_024"),
            (18, "zf_026"), (19, "zf_027"), (20, "zf_028"), (21, "zf_032"), (22, "zf_036"),
            (23, "zf_038"), (24, "zf_039"), (25, "zf_040"), (26, "zf_042"), (27, "zf_043"),
            (28, "zf_044"), (29, "zf_046"), (30, "zf_047"), (31, "zf_048"), (32, "zf_049"),
            (33, "zf_051"), (34, "zf_059"), (35, "zf_060"), (36, "zf_067"), (37, "zf_070"),
            (38, "zf_071"), (39, "zf_072"), (40, "zf_073"), (41, "zf_074"), (42, "zf_075"),
            (43, "zf_076"), (44, "zf_077"), (45, "zf_078"), (46, "zf_079"), (47, "zf_083"),
            (48, "zf_084"), (49, "zf_085"), (50, "zf_086"), (51, "zf_087"), (52, "zf_088"),
            (53, "zf_090"), (54, "zf_092"), (55, "zf_093"), (56, "zf_094"), (57, "zf_099")
        ]
        let male: [(Int, String)] = [
            (58, "zm_009"), (59, "zm_010"), (60, "zm_011"), (61, "zm_012"), (62, "zm_013"),
            (63, "zm_014"), (64, "zm_015"), (65, "zm_016"), (66, "zm_020"), (67, "zm_025"),
            (68, "zm_029"), (69, "zm_030"), (70, "zm_031"), (71, "zm_033"), (72, "zm_034"),
            (73, "zm_035"), (74, "zm_037"), (75, "zm_041"), (76, "zm_045"), (77, "zm_050"),
            (78, "zm_052"), (79, "zm_053"), (80, "zm_054"), (81, "zm_055"), (82, "zm_056"),
            (83, "zm_057"), (84, "zm_058"), (85, "zm_061"), (86, "zm_062"), (87, "zm_063"),
            (88, "zm_064"), (89, "zm_065"), (90, "zm_066"), (91, "zm_068"), (92, "zm_069"),
            (93, "zm_080"), (94, "zm_081"), (95, "zm_082"), (96, "zm_089"), (97, "zm_091"),
            (98, "zm_095"), (99, "zm_096"), (100, "zm_097"), (101, "zm_098"), (102, "zm_100")
        ]
        return female.map { OfflineTTSVoice(id: $0.0, name: $0.1, gender: "女声") }
            + male.map { OfflineTTSVoice(id: $0.0, name: $0.1, gender: "男声") }
    }()

    /// 默认音色：zf_001。
    static let defaultVoiceID = 3

    static var defaultVoice: OfflineTTSVoice {
        voice(for: defaultVoiceID) ?? voices[0]
    }

    static func voice(for id: Int) -> OfflineTTSVoice? {
        voices.first { $0.id == id }
    }
}

// MARK: - 模型位置

struct OfflineTTSInstallation: Sendable {
    let directory: URL
    let model: URL
    let voices: URL
    let tokens: URL
    let dataDirectory: URL?
    let dictDirectory: URL?
    let lexicons: [URL]
    let ruleFSTs: [URL]
}

/// 解析模型目录。查找顺序：应用内导入目录 → 应用内扁平目录 → App 包内置目录。
enum OfflineTTSLocator {
    static let modelFolderName = "kokoro-multi-lang-v1_1"

    /// Application Support/Legado/offlineTTS
    static var applicationSupportRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Legado/offlineTTS", isDirectory: true)
    }

    /// 运行时导入模型时的目标目录。
    static var importDirectory: URL {
        applicationSupportRoot.appendingPathComponent(modelFolderName, isDirectory: true)
    }

    static var candidateDirectories: [URL] {
        var values: [URL] = [importDirectory]
        values.append(contentsOf: subdirectories(of: applicationSupportRoot))
        values.append(applicationSupportRoot)
        if let resourceURL = Bundle.main.resourceURL {
            let offlineRoot = resourceURL.appendingPathComponent("offlineTTS", isDirectory: true)
            values.append(offlineRoot.appendingPathComponent(modelFolderName, isDirectory: true))
            values.append(contentsOf: subdirectories(of: offlineRoot))
            values.append(offlineRoot)
            values.append(resourceURL.appendingPathComponent(modelFolderName, isDirectory: true))
        }
        return values
    }

    /// 枚举给定目录下的一级子目录（用于兼容解压后名字不同的模型文件夹）。
    private static func subdirectories(of directory: URL) -> [URL] {
        let manager = FileManager.default
        guard let children = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return children.filter { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }
    }

    static func locate() -> OfflineTTSInstallation? {
        for directory in candidateDirectories {
            if let value = installation(in: directory) { return value }
        }
        return nil
    }

    static var isInstalled: Bool { locate() != nil }

    static func installation(in directory: URL) -> OfflineTTSInstallation? {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }

        let modelCandidates = ["model.onnx", "model.int8.onnx"]
            .map { directory.appendingPathComponent($0) }
        guard let model = modelCandidates.first(where: { manager.fileExists(atPath: $0.path) }) else {
            return nil
        }
        let voices = directory.appendingPathComponent("voices.bin")
        let tokens = directory.appendingPathComponent("tokens.txt")
        guard manager.fileExists(atPath: voices.path),
              manager.fileExists(atPath: tokens.path) else { return nil }

        let contents = (try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        let lexicons = contents
            .filter { $0.pathExtension.lowercased() == "txt" && $0.lastPathComponent.lowercased().hasPrefix("lexicon") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let ruleFSTs = contents
            .filter { $0.pathExtension.lowercased() == "fst" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let dataDirectory = directory.appendingPathComponent("espeak-ng-data", isDirectory: true)
        let dictDirectory = directory.appendingPathComponent("dict", isDirectory: true)
        let hasData = manager.fileExists(atPath: dataDirectory.path)
        let hasDict = manager.fileExists(atPath: dictDirectory.path)

        return OfflineTTSInstallation(
            directory: directory,
            model: model,
            voices: voices,
            tokens: tokens,
            dataDirectory: hasData ? dataDirectory : nil,
            dictDirectory: hasDict ? dictDirectory : nil,
            lexicons: lexicons,
            ruleFSTs: ruleFSTs
        )
    }

    /// 目录里缺少哪些关键文件（用于界面提示）。
    static func missingRequirements(in directory: URL) -> [String] {
        let manager = FileManager.default
        if installation(in: directory) != nil { return [] }
        var missing: [String] = []
        let hasModel = ["model.onnx", "model.int8.onnx"]
            .contains { manager.fileExists(atPath: directory.appendingPathComponent($0).path) }
        if !hasModel { missing.append("model.onnx（或 model.int8.onnx）") }
        if !manager.fileExists(atPath: directory.appendingPathComponent("voices.bin").path) { missing.append("voices.bin") }
        if !manager.fileExists(atPath: directory.appendingPathComponent("tokens.txt").path) { missing.append("tokens.txt") }
        if !manager.fileExists(atPath: directory.appendingPathComponent("espeak-ng-data").path) { missing.append("espeak-ng-data/") }
        return missing
    }
}

// MARK: - 缓存

actor OfflineTTSAudioCache {
    static let shared = OfflineTTSAudioCache()

    private let directory: URL
    private let maximumBytes: Int64

    init(directory: URL? = nil, maximumBytes: Int64 = 64 * 1_024 * 1_024) {
        self.directory = directory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Legado/offlineTTS_cache", isDirectory: true)
        self.maximumBytes = maximumBytes
    }

    func data(for key: String) -> Data? {
        let url = directory.appendingPathComponent(key + ".wav")
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    func store(_ data: Data, for key: String) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(key + ".wav"), options: .atomic)
            trimIfNeeded()
        } catch { }
    }

    func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    func totalBytes() -> Int64 {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        return files.reduce(Int64(0)) { total, url in
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else {
                return total
            }
            return total + Int64(values.fileSize ?? 0)
        }
    }

    private func trimIfNeeded() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }
        var entries: [(URL, Int64, Date)] = files.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            return (url, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.1 }
        guard total > maximumBytes else { return }
        entries.sort { $0.2 < $1.2 }
        for entry in entries where total > maximumBytes {
            try? FileManager.default.removeItem(at: entry.0)
            total -= entry.1
        }
    }
}

// MARK: - 引擎

/// 把 sherpa-onnx 的 Kokoro 调用包成最小的同步接口；必须在 OfflineTTSHolder 的串行队列里使用。
final class OfflineTTSEngine {
    #if canImport(SherpaOnnx)
    private let wrapper: SherpaOnnxOfflineTtsWrapper

    init(installation: OfflineTTSInstallation) throws {
        let lexicon = installation.lexicons.map(\.path).joined(separator: ",")
        let rules = installation.ruleFSTs.map(\.path).joined(separator: ",")
        // 合成是纯 CPU 计算，尽量用满可用核心（上限 6 防止低端机过度发热）。
        let threads = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 6))
        let kokoro = sherpaOnnxOfflineTtsKokoroModelConfig(
            model: installation.model.path,
            voices: installation.voices.path,
            tokens: installation.tokens.path,
            dataDir: installation.dataDirectory?.path ?? "",
            dictDir: installation.dictDirectory?.path ?? "",
            lexicon: lexicon
        )
        let modelConfig = sherpaOnnxOfflineTtsModelConfig(
            kokoro: kokoro,
            numThreads: threads,
            debug: 0
        )
        var config = sherpaOnnxOfflineTtsConfig(
            model: modelConfig,
            ruleFsts: rules,
            maxNumSentences: 1
        )
        let wrapper = SherpaOnnxOfflineTtsWrapper(config: &config)
        guard wrapper.tts != nil else {
            throw OfflineTTSError.modelLoadFailed(installation.model.lastPathComponent)
        }
        self.wrapper = wrapper
    }

    var sampleRate: Int { Int(wrapper.sampleRate) }

    /// 同步合成并返回 WAV 数据。直接取浮点采样裁静音、做音量归一化后编码为 16-bit PCM，
    /// 不再落临时文件。
    func wav(text: String, sid: Int, speed: Float) throws -> Data {
        let audio = wrapper.generate(text: text, sid: sid, speed: speed)
        guard audio.n > 0 else { throw OfflineTTSError.emptyAudio }
        let samples = audio.samples
        guard !samples.isEmpty else { throw OfflineTTSError.emptyAudio }
        let rate = Int(audio.sampleRate)
        return OfflineTTSAudioProcessor.wavData(samples: samples, sampleRate: rate > 0 ? rate : 24_000)
    }
    #else
    init(installation: OfflineTTSInstallation) throws {
        throw OfflineTTSError.runtimeUnavailable
    }

    var sampleRate: Int { 24_000 }

    func wav(text: String, sid: Int, speed: Float) throws -> Data {
        throw OfflineTTSError.runtimeUnavailable
    }
    #endif
}

/// 把 sherpa-onnx 输出的浮点采样处理为可直接播放的 WAV：
/// 1. 裁掉句首/句尾多余静音（句间停顿更短）；
/// 2. 峰值归一化到接近满幅（解决 Kokoro 合成振幅偏小、音量听感低的问题）；
/// 3. 编码为 16-bit 单声道 PCM WAV。
enum OfflineTTSAudioProcessor {
    static func normalizeAndTrim(samples: [Float], sampleRate: Int) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let threshold: Float = 0.004
        var first = 0
        while first < samples.count, abs(samples[first]) < threshold { first += 1 }
        guard first < samples.count else { return samples }
        var last = samples.count - 1
        while last > first, abs(samples[last]) < threshold { last -= 1 }

        let keepPadding = max(Int(Float(sampleRate) * 0.05), 0) // 头尾各保留 50ms，避免截断辅音
        let start = max(first - keepPadding, 0)
        let end = min(last + keepPadding, samples.count - 1)
        var output = Array(samples[start...end])

        var peak: Float = 0
        for value in output {
            let magnitude = abs(value)
            if magnitude > peak { peak = magnitude }
        }
        guard peak > 0.0001 else { return output }
        // 目标峰值 0.95（约 -0.45 dBFS）；单句最多放大 12 倍（约 +22 dB），避免把底噪一起拉起来。
        let gain = min(0.95 / peak, 12.0)
        if gain > 1.02 || gain < 0.98 {
            for index in output.indices {
                let scaled = output[index] * gain
                output[index] = max(-1.0, min(1.0, scaled))
            }
        }
        return output
    }

    static func wavData(samples: [Float], sampleRate: Int) -> Data {
        let processed = normalizeAndTrim(samples: samples, sampleRate: sampleRate)
        guard !processed.isEmpty else { return Data() }
        let channelCount: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataBytes = UInt32(processed.count * 2)
        var data = Data(capacity: 44 + Int(dataBytes))

        data.append(contentsOf: Array("RIFF".utf8))
        appendLE(&data, UInt32(36) + dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendLE(&data, UInt32(16))
        appendLE(&data, UInt16(1)) // PCM
        appendLE(&data, channelCount)
        appendLE(&data, UInt32(sampleRate))
        appendLE(&data, UInt32(sampleRate) * UInt32(channelCount) * UInt32(bitsPerSample / 8))
        appendLE(&data, channelCount * (bitsPerSample / 8))
        appendLE(&data, bitsPerSample)
        data.append(contentsOf: Array("data".utf8))
        appendLE(&data, dataBytes)

        var pcm = [UInt8](repeating: 0, count: Int(dataBytes))
        for (index, sample) in processed.enumerated() {
            let clamped = max(-1.0, min(1.0, sample))
            let value = Int16(clamped * 32_767.0)
            let bits = UInt16(bitPattern: value).littleEndian
            pcm[index * 2] = UInt8(truncatingIfNeeded: bits)
            pcm[index * 2 + 1] = UInt8(truncatingIfNeeded: bits >> 8)
        }
        data.append(contentsOf: pcm)
        return data
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}

/// 串行队列 + 模型实例的持有者，保证 generate 不在主线程、且不并发访问 wrapper。
private final class OfflineTTSHolder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.legado.tts.offline", qos: .userInitiated)
    private var engine: OfflineTTSEngine?
    private var loadedDirectory: URL?

    func generate(installation: OfflineTTSInstallation, text: String, sid: Int, speed: Float) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            queue.async { [self] in
                do {
                    if engine == nil || loadedDirectory != installation.directory {
                        engine = nil
                        loadedDirectory = nil
                        engine = try OfflineTTSEngine(installation: installation)
                        loadedDirectory = installation.directory
                    }
                    guard let engine else {
                        throw OfflineTTSError.modelLoadFailed("engine unavailable")
                    }
                    let data = try engine.wav(text: text, sid: sid, speed: speed)
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func preload(installation: OfflineTTSInstallation) {
        queue.async { [self] in
            guard engine == nil || loadedDirectory != installation.directory else { return }
            do {
                engine = try OfflineTTSEngine(installation: installation)
                loadedDirectory = installation.directory
            } catch {
                // 加载失败交给后续 generate 抛错，界面会显示原因。
            }
        }
    }

    func unload() {
        queue.async { [self] in
            engine = nil
            loadedDirectory = nil
        }
    }
}

// MARK: - 服务

actor OfflineTTSService {
    static let shared = OfflineTTSService()

    private let cache = OfflineTTSAudioCache.shared
    private let holder = OfflineTTSHolder()
    private var idleUnloadTask: Task<Void, Never>?
    private var synthesizingKeys: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Data, Error>]] = [:]

    nonisolated static var isInstalled: Bool { OfflineTTSLocator.isInstalled }

    /// 把阅读器的 speechRate(0...45) 映射为 Kokoro 的 speed 倍率。
    static func speed(forSpeechRate rate: Int) -> Float {
        let clamped = Float(min(max(rate, 0), 45))
        return min(max(0.55 + 0.032 * clamped, 0.5), 2.0)
    }

    /// 提前在后台加载模型，避免用户点下朗读后第一句要等模型读盘。
    nonisolated func warmUp() {
        guard let installation = OfflineTTSLocator.locate() else { return }
        holder.preload(installation: installation)
    }

    /// 合成一句话，返回 WAV 数据。命中缓存时不加载模型。
    func wav(text: String, sid: Int, speed: Float) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OfflineTTSError.emptyText }
        guard let installation = OfflineTTSLocator.locate() else { throw OfflineTTSError.modelMissing }

        let key = Self.cacheKey(
            text: trimmed,
            sid: sid,
            speed: speed,
            model: installation.model.lastPathComponent
        )
        if let cached = await cache.data(for: key) { return cached }

        // 同一句正在合成时（预取与播放同时请求），等待复用同一次结果，避免重复计算。
        if synthesizingKeys.contains(key) {
            return try await withCheckedThrowingContinuation { continuation in
                waiters[key, default: []].append(continuation)
            }
        }
        synthesizingKeys.insert(key)

        do {
            let data = try await holder.generate(
                installation: installation,
                text: trimmed,
                sid: sid,
                speed: speed
            )
            await cache.store(data, for: key)
            synthesizingKeys.remove(key)
            let pending = waiters.removeValue(forKey: key) ?? []
            pending.forEach { $0.resume(returning: data) }
            scheduleIdleUnload()
            return data
        } catch {
            synthesizingKeys.remove(key)
            let pending = waiters.removeValue(forKey: key) ?? []
            pending.forEach { $0.resume(throwing: error) }
            throw error
        }
    }

    /// 顺序预取若干句，命中缓存时很快返回。
    func prefetch(texts: [String], sid: Int, speed: Float) async {
        for text in texts {
            guard !Task.isCancelled else { return }
            _ = try? await wav(text: text, sid: sid, speed: speed)
        }
    }

    func clearCache() async {
        await cache.clear()
    }

    func cacheSize() async -> Int64 {
        await cache.totalBytes()
    }

    /// 释放模型占用的内存；下次合成会自动重新加载。
    func unload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        holder.unload()
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.unload()
        }
    }

    private static func cacheKey(text: String, sid: Int, speed: Float, model: String) -> String {
        let input = "kokoro-v2-normalized|\(model)|\(sid)|\(String(format: "%.2f", speed))|\(text)"
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
