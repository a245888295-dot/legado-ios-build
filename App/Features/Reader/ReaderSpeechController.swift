@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer
import SwiftUI
import UniformTypeIdentifiers

private final class IncrementalAudioResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.legado.tts.stream-loader")
    private let contentType: String?
    private let expectedLength: Int64
    private var data = Data()
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var finished = false
    private var failure: Error?
    private var consumeTask: Task<Void, Never>?

    init(stream: HttpTTSAudioStream) {
        contentType = stream.contentType
        expectedLength = stream.expectedContentLength ?? 0
        super.init()
        consumeTask = Task { [weak self] in
            do {
                for try await chunk in stream.chunks {
                    guard let self else { return }
                    self.queue.async { [weak self] in
                        self?.data.append(chunk)
                        self?.processPendingRequests()
                    }
                }
                self?.queue.async { [weak self] in
                    self?.finished = true
                    self?.processPendingRequests()
                }
            } catch {
                self?.queue.async { [weak self] in
                    self?.failure = error
                    self?.finished = true
                    self?.processPendingRequests()
                }
            }
        }
    }

    deinit { consumeTask?.cancel() }

    func cancel() {
        consumeTask?.cancel()
        queue.async { [weak self] in
            guard let self, !finished else { return }
            failure = CancellationError()
            finished = true
            processPendingRequests()
        }
    }

    func install(on asset: AVURLAsset) {
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        pending.append(loadingRequest)
        processPendingRequests()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        pending.removeAll { $0 === loadingRequest }
    }

    private func processPendingRequests() {
        pending.removeAll { request in
            if let info = request.contentInformationRequest {
                info.contentType = contentType.flatMap { UTType(mimeType: $0)?.identifier }
                info.contentLength = expectedLength
                info.isByteRangeAccessSupported = false
            }
            if let failure {
                request.finishLoading(with: failure)
                return true
            }
            guard let dataRequest = request.dataRequest else {
                if finished { request.finishLoading(); return true }
                return false
            }
            let offset = max(Int(dataRequest.currentOffset), Int(dataRequest.requestedOffset))
            if offset < data.count {
                let requestedEnd = Int(dataRequest.requestedOffset) + dataRequest.requestedLength
                let end = min(data.count, requestedEnd)
                if end > offset { dataRequest.respond(with: data.subdata(in: offset..<end)) }
            }
            let deliveredEnd = max(Int(dataRequest.currentOffset), Int(dataRequest.requestedOffset))
            let requestedEnd = Int(dataRequest.requestedOffset) + dataRequest.requestedLength
            if deliveredEnd >= requestedEnd || finished {
                request.finishLoading()
                return true
            }
            return false
        }
    }
}

@MainActor
final class ReaderSpeechController: NSObject, ObservableObject, @preconcurrency AVSpeechSynthesizerDelegate, @preconcurrency AVAudioPlayerDelegate {
    @Published private(set) var isSpeaking = false
    @Published private(set) var isPaused = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var completionCount = 0
    @Published private(set) var currentSegmentIndex = 0
    /// 离线朗读当前句在章节正文中的 UTF-16 起始位置，用来让页面/文字精确跟随声音。
    @Published private(set) var currentSpokenOffset = 0
    private let synthesizer = AVSpeechSynthesizer()
    private let httpService = HttpTTSService()
    private var audioPlayer: AVAudioPlayer?
    private var streamPlayer: AVPlayer?
    private var streamLoader: IncrementalAudioResourceLoader?
    private var streamCompletionToken: NSObjectProtocol?
    private var httpTask: Task<Void, Never>?
    private var httpPrefetchTasks: [Task<Void, Never>] = []
    private var httpSegments: [String] = []
    private var httpSegmentIndex = 0
    private var httpEngine: HttpTTS?
    private var systemSegments: [String] = []
    private var systemSegmentIndex = 0
    private var offlineSegments: [String] = []
    private var offlineParagraphIndex: [Int] = []
    private var offlineSegmentPositions: [Int] = []
    private var offlineSegmentIndex = 0
    private var offlineActive = false
    private var offlineTask: Task<Void, Never>?
    private var offlinePrefetchTasks: [Task<Void, Never>] = []
    private var offlineVoiceID = OfflineTTSVoiceCatalog.defaultVoiceID
    /// 下一句提前合成好的数据与它对应的序号（只提前拿数据，不提前创建播放器）。
    private var offlineNextDataTask: Task<Data, Error>?
    private var offlineNextSegmentIndex = -1
    private var offlineRetryCount = 0
    private var segmentIndexOffset = 0
    private var followsSystemRate = true
    private var speechRate = 5
    private var readByPage = false
    private var streamsHTTPAudio = true
    private var voiceIdentifier = ""
    private var continuesAcrossChapters = false
    private var notificationTokens: [NSObjectProtocol] = []
    nonisolated(unsafe) private var remoteCommandTargets: [(MPRemoteCommand, Any)] = []
    private var resumesAfterInterruption = false
    private var isChangingSystemSegment = false
    private var ignoresAudioFocus = false
    private var pausesForPhoneCalls = false
    private var mediaButtonPerNext = false
    private var bookName = ""
    private var chapterTitle = ""
    private var author = ""
    var onNextChapter: (() -> Void)?
    var onPreviousChapter: (() -> Void)?
    var onRemoteStop: (() -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
        observeAudioSession()
        installRemoteCommands()
    }

    deinit {
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        remoteCommandTargets.forEach { command, target in command.removeTarget(target) }
    }

    func toggle(text: String, continuesAcrossChapters: Bool = false) {
        if isSpeaking || isPaused {
            stop()
            return
        }
        speak(text, continuesAcrossChapters: continuesAcrossChapters)
    }

    func toggleHTTP(engine: HttpTTS, text: String, continuesAcrossChapters: Bool = false) {
        if isSpeaking || isPaused {
            stop()
            return
        }
        speakHTTP(engine: engine, text: text, continuesAcrossChapters: continuesAcrossChapters)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .word)
        audioPlayer?.stop()
        audioPlayer = nil
        streamPlayer?.pause()
        streamLoader?.cancel()
        streamPlayer = nil
        streamLoader = nil
        if let streamCompletionToken {
            NotificationCenter.default.removeObserver(streamCompletionToken)
            self.streamCompletionToken = nil
        }
        httpTask?.cancel()
        httpTask = nil
        httpPrefetchTasks.forEach { $0.cancel() }
        httpPrefetchTasks.removeAll()
        httpSegments = []
        httpSegmentIndex = 0
        httpEngine = nil
        offlineTask?.cancel()
        offlineTask = nil
        offlineNextDataTask?.cancel()
        offlineNextDataTask = nil
        offlineNextSegmentIndex = -1
        offlinePrefetchTasks.forEach { $0.cancel() }
        offlinePrefetchTasks.removeAll()
        offlineSegments = []
        offlineParagraphIndex = []
        offlineSegmentPositions = []
        offlineSegmentIndex = 0
        offlineActive = false
        offlineRetryCount = 0
        systemSegments = []
        systemSegmentIndex = 0
        segmentIndexOffset = 0
        continuesAcrossChapters = false
        isSpeaking = false
        isPaused = false
        updateNowPlaying()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func configure(
        followsSystemRate: Bool,
        speechRate: Int,
        readByPage: Bool,
        streamsHTTPAudio: Bool = true,
        voiceIdentifier: String = "",
        ignoresAudioFocus: Bool = false,
        pausesForPhoneCalls: Bool = false,
        mediaButtonPerNext: Bool = false,
        bookName: String = "",
        chapterTitle: String = "",
        author: String = "",
        offlineVoiceID: Int = OfflineTTSVoiceCatalog.defaultVoiceID
    ) {
        self.followsSystemRate = followsSystemRate
        self.speechRate = min(max(speechRate, 0), 45)
        self.readByPage = readByPage
        self.streamsHTTPAudio = streamsHTTPAudio
        self.voiceIdentifier = voiceIdentifier
        self.offlineVoiceID = offlineVoiceID
        self.ignoresAudioFocus = ignoresAudioFocus
        self.pausesForPhoneCalls = pausesForPhoneCalls
        self.mediaButtonPerNext = mediaButtonPerNext
        self.bookName = bookName
        self.chapterTitle = chapterTitle
        self.author = author
    }

    func speak(_ text: String, continuesAcrossChapters: Bool = false, segmentIndexOffset: Int = 0) {
        stop()
        errorMessage = nil
        activateAudioSession()
        self.continuesAcrossChapters = continuesAcrossChapters
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        systemSegments = segments(for: text)
        guard !systemSegments.isEmpty else { return }
        systemSegmentIndex = 0
        self.segmentIndexOffset = max(segmentIndexOffset, 0)
        playCurrentSystemSegment()
    }

    func speakHTTP(
        engine: HttpTTS,
        text: String,
        continuesAcrossChapters: Bool = false,
        segmentIndexOffset: Int = 0
    ) {
        stop()
        errorMessage = nil
        activateAudioSession()
        self.continuesAcrossChapters = continuesAcrossChapters
        httpEngine = engine
        httpSegments = segments(for: text)
        guard !httpSegments.isEmpty else { return }
        httpSegmentIndex = 0
        self.segmentIndexOffset = max(segmentIndexOffset, 0)
        isSpeaking = true
        playCurrentHTTPSegment()
        prefetchHTTP(engine: engine, texts: Array(httpSegments.dropFirst()))
    }

    func prefetchHTTP(engine: HttpTTS, text: String, limit: Int = 10) {
        let values = Array(segments(for: text).prefix(max(limit, 0)))
        prefetchHTTP(engine: engine, texts: values)
    }

    // MARK: - 离线引擎（sherpa-onnx + Kokoro）

    func toggleOffline(
        text: String,
        continuesAcrossChapters: Bool = false,
        segmentIndexOffset: Int = 0
    ) {
        if isSpeaking || isPaused {
            stop()
            return
        }
        speakOffline(
            text: text,
            continuesAcrossChapters: continuesAcrossChapters,
            segmentIndexOffset: segmentIndexOffset
        )
    }

    func speakOffline(
        text: String,
        continuesAcrossChapters: Bool = false,
        segmentIndexOffset: Int = 0,
        paragraphOffsets: [Int] = []
    ) {
        stop()
        errorMessage = nil
        activateAudioSession()
        self.continuesAcrossChapters = continuesAcrossChapters
        let split = splitOfflineSegments(for: text, paragraphOffsets: paragraphOffsets)
        offlineSegments = split.chunks
        offlineParagraphIndex = split.paragraphs
        offlineSegmentPositions = split.positions
        guard !offlineSegments.isEmpty else { return }
        offlineSegmentIndex = 0
        offlineActive = true
        offlineNextDataTask = nil
        offlineNextSegmentIndex = -1
        self.segmentIndexOffset = max(segmentIndexOffset, 0)
        isSpeaking = true
        isPaused = false
        // 先把模型在后台读进内存，首句不用等加载。
        OfflineTTSService.shared.warmUp()
        playCurrentOfflineSegment()
    }

    func pauseOrResumeOffline(text: String, continuesAcrossChapters: Bool = false) {
        if audioPlayer != nil {
            pauseOrResume(text: text, continuesAcrossChapters: continuesAcrossChapters)
        } else if isSpeaking {
            offlineTask?.cancel()
            offlineTask = nil
            isSpeaking = false
            isPaused = true
            updateNowPlaying()
        } else if isPaused, offlineActive {
            isPaused = false
            isSpeaking = true
            playCurrentOfflineSegment()
        } else {
            speakOffline(text: text, continuesAcrossChapters: continuesAcrossChapters)
        }
    }

    /// 预取接下来的句子，避免播放到下一句时才现算。
    func prefetchOffline(text: String, limit: Int = 4) {
        let split = splitOfflineSegments(for: text)
        prefetchOfflineTexts(Array(split.chunks.prefix(max(limit, 0))))
    }

    private var offlineSpeechSpeed: Float {
        followsSystemRate ? 1.0 : OfflineTTSService.speed(forSpeechRate: speechRate)
    }

    private func prefetchOfflineTexts(_ texts: [String]) {
        guard !texts.isEmpty else { return }
        let sid = offlineVoiceID
        let speed = offlineSpeechSpeed
        let task = Task { [weak self] in
            guard self != nil else { return }
            await OfflineTTSService.shared.prefetch(texts: texts, sid: sid, speed: speed)
        }
        offlinePrefetchTasks.append(task)
        if offlinePrefetchTasks.count > 6 {
            let overflow = offlinePrefetchTasks.count - 6
            offlinePrefetchTasks.prefix(overflow).forEach { $0.cancel() }
            offlinePrefetchTasks.removeFirst(overflow)
        }
    }

    private func playCurrentOfflineSegment() {
        guard offlineActive, offlineSegments.indices.contains(offlineSegmentIndex) else {
            stop()
            return
        }
        let index = offlineSegmentIndex
        let text = offlineSegments[index]
        let sid = offlineVoiceID
        let speed = offlineSpeechSpeed

        // 当前句正在合成（暂停后继续）时，保留已经为“下一句”准备好的数据，别白算。
        let prepared: Task<Data, Error>?
        if offlineNextSegmentIndex == index, let task = offlineNextDataTask {
            prepared = task
            offlineNextDataTask = nil
            offlineNextSegmentIndex = -1
        } else {
            prepared = nil
            if offlineNextSegmentIndex != index + 1 {
                offlineNextDataTask?.cancel()
                offlineNextDataTask = nil
                offlineNextSegmentIndex = -1
            }
        }

        offlineTask?.cancel()
        isSpeaking = true
        isPaused = false
        offlineTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await self.offlineAudioData(text: text, sid: sid, speed: speed, prepared: prepared)
                try Task.checkCancellation()
                try self.playBufferedHTTPAudio(data)
                guard !Task.isCancelled else { return }
                self.markOfflineSegmentStarted(index)
                self.isPaused = false
                self.updateNowPlaying()
                if !self.isSpeaking { throw CocoaError(.fileReadCorruptFile) }
                self.prepareFollowingOfflineSegment()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                // 合成/解码偶发失败时再试一次，避免一句话失败就让整章朗读停住。
                do {
                    let retry = try await OfflineTTSService.shared.wav(text: text, sid: sid, speed: speed)
                    try Task.checkCancellation()
                    try self.playBufferedHTTPAudio(retry)
                    self.markOfflineSegmentStarted(index)
                    self.isPaused = false
                    self.updateNowPlaying()
                    if !self.isSpeaking { throw CocoaError(.fileReadCorruptFile) }
                    self.prepareFollowingOfflineSegment()
                } catch is CancellationError {
                    return
                } catch {
                    self.errorMessage = error.localizedDescription
                    self.stop()
                }
            }
        }
    }

    private func offlineAudioData(
        text: String,
        sid: Int,
        speed: Float,
        prepared: Task<Data, Error>?
    ) async throws -> Data {
        if let prepared {
            return try await withTaskCancellationHandler {
                try await prepared.value
            } onCancel: {
                prepared.cancel()
            }
        }
        return try await OfflineTTSService.shared.wav(text: text, sid: sid, speed: speed)
    }

    /// 声音真正开始播放时才更新“读到哪了”，文字和翻页不会提前跑。
    private func markOfflineSegmentStarted(_ index: Int) {
        guard offlineSegments.indices.contains(index) else { return }
        offlineRetryCount = 0
        if offlineParagraphIndex.indices.contains(index) {
            let paragraph = segmentIndexOffset + offlineParagraphIndex[index]
            if currentSegmentIndex != paragraph { currentSegmentIndex = paragraph }
        }
        if offlineSegmentPositions.indices.contains(index) {
            let position = offlineSegmentPositions[index]
            if currentSpokenOffset != position { currentSpokenOffset = position }
        }
    }

    /// 当前句开始播放后：优先合成下一句（只拿 WAV 数据），再往后预取几句。
    private func prepareFollowingOfflineSegment() {
        let next = offlineSegmentIndex + 1
        guard offlineSegments.indices.contains(next) else { return }
        let text = offlineSegments[next]
        let sid = offlineVoiceID
        let speed = offlineSpeechSpeed

        offlinePrefetchTasks.forEach { $0.cancel() }
        offlinePrefetchTasks.removeAll()

        if offlineNextSegmentIndex != next || offlineNextDataTask == nil {
            offlineNextDataTask?.cancel()
            offlineNextSegmentIndex = next
            offlineNextDataTask = Task(priority: .userInitiated) {
                try await OfflineTTSService.shared.wav(text: text, sid: sid, speed: speed)
            }
        }
        let further = Array(offlineSegments.dropFirst(next + 1).prefix(6))
        prefetchOfflineTexts(further)
    }

    /// 按标点切句并合并成 40~48 字左右的小段，首句更短，出声更快。
    private func splitOfflineSegments(
        for text: String,
        paragraphOffsets: [Int] = []
    ) -> (chunks: [String], paragraphs: [Int], positions: [Int]) {
        // 始终按换行拆段落：离线朗读不按“页”切，避免页尾停播与页间不同步。
        let paragraphs = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var chunks: [String] = []
        var owners: [Int] = []
        var positions: [Int] = []

        for (paragraphIndex, paragraph) in paragraphs.enumerated() {
            var localChunks: [String] = []
            var buffer = ""
            func flush() {
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { localChunks.append(trimmed) }
                buffer = ""
            }
            for sentence in Self.sentences(in: paragraph) {
                // 第一句尽量短（≤16 字），让首声尽快出来；之后 44 字左右一段，减少切段次数。
                let isFirstChunk = chunks.isEmpty && localChunks.isEmpty && buffer.isEmpty
                let limit = isFirstChunk ? 16 : 44
                if buffer.count + sentence.count <= limit {
                    buffer += sentence
                    continue
                }
                flush()
                if isFirstChunk && sentence.count > limit {
                    // 只把开头切出一小段用于快速出声，剩下的文字仍按正常长度合并，避免整段被切碎。
                    let characters = Array(sentence)
                    var cutIndex = min(16, characters.count)
                    let breakMarks: Set<Character> = ["，", ",", "、", "：", ":"]
                    if let mark = characters[0..<cutIndex].lastIndex(where: { breakMarks.contains($0) }) {
                        cutIndex = mark + 1
                    }
                    let head = String(characters[0..<cutIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !head.isEmpty { localChunks.append(head) }
                    let rest = String(characters[cutIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if rest.count <= 80 {
                        buffer = rest
                    } else {
                        for piece in Self.splitLongSentence(rest, limit: 60) {
                            localChunks.append(piece)
                        }
                    }
                } else if sentence.count <= 80 {
                    buffer = sentence
                } else {
                    for piece in Self.splitLongSentence(sentence, limit: 60) {
                        localChunks.append(piece)
                    }
                }
            }
            flush()

            let base = paragraphOffsets.indices.contains(paragraphIndex) ? paragraphOffsets[paragraphIndex] : 0
            var searchStart = paragraph.startIndex
            for chunk in localChunks {
                let found = paragraph.range(of: chunk, range: searchStart..<paragraph.endIndex)
                let utf16Offset: Int
                if let found {
                    utf16Offset = paragraph.utf16.distance(from: paragraph.startIndex, to: found.lowerBound)
                    searchStart = found.upperBound
                } else {
                    utf16Offset = paragraph.utf16.distance(from: paragraph.startIndex, to: searchStart)
                }
                chunks.append(chunk)
                owners.append(paragraphIndex)
                positions.append(base + utf16Offset)
            }
        }
        return (chunks, owners, positions)
    }

    private static let offlineSentenceTerminators: Set<Character> = [
        "。", "！", "？", "；", "…", "!", "?", ";", "~", "～", "｡", "､"
    ]
    private static let offlineClosingMarks: Set<Character> = [
        "”", "’", "」", "』", "）", ")", "】", "》", "」", "\"", "…"
    ]

    private static func sentences(in text: String) -> [String] {
        var result: [String] = []
        var current = ""
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            current.append(character)
            index += 1
            if offlineSentenceTerminators.contains(character) {
                while index < characters.count, offlineClosingMarks.contains(characters[index]) {
                    current.append(characters[index])
                    index += 1
                }
                result.append(current)
                current = ""
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func splitLongSentence(_ sentence: String, limit: Int) -> [String] {
        var pieces: [String] = []
        var buffer = ""
        let commas: Set<Character> = ["，", "、", ",", ":", "：", "—"]
        for character in sentence {
            buffer.append(character)
            guard buffer.count >= limit else { continue }
            if let cut = buffer.lastIndex(where: { commas.contains($0) }), cut > buffer.startIndex {
                pieces.append(String(buffer[...cut]))
                buffer = String(buffer[buffer.index(after: cut)...])
            } else {
                pieces.append(buffer)
                buffer = ""
            }
        }
        if !buffer.isEmpty { pieces.append(buffer) }
        return pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    func pauseOrResume(text: String, continuesAcrossChapters: Bool = false) {
        if isPaused {
            resumePlayback()
        } else if isSpeaking {
            pausePlayback()
        } else {
            speak(text, continuesAcrossChapters: continuesAcrossChapters)
        }
    }

    func pauseOrResumeHTTP(engine: HttpTTS, text: String, continuesAcrossChapters: Bool = false) {
        if audioPlayer != nil {
            pauseOrResume(text: text, continuesAcrossChapters: continuesAcrossChapters)
        } else if isSpeaking {
            httpTask?.cancel()
            isSpeaking = false
            isPaused = true
        } else if isPaused, httpEngine != nil {
            isPaused = false
            isSpeaking = true
            playCurrentHTTPSegment()
        } else {
            speakHTTP(engine: engine, text: text, continuesAcrossChapters: continuesAcrossChapters)
        }
    }

    private func segments(for text: String) -> [String] {
        let values = readByPage ? [text] : text.components(separatedBy: .newlines)
        return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: ignoresAudioFocus ? [.mixWithOthers] : [])
        try? session.setActive(true)
    }

    private func pausePlayback() {
        if let audioPlayer, audioPlayer.isPlaying {
            audioPlayer.pause()
        } else if let streamPlayer {
            streamPlayer.pause()
        } else if synthesizer.isSpeaking {
            synthesizer.pauseSpeaking(at: .word)
        } else if httpTask != nil {
            httpTask?.cancel()
            httpTask = nil
        } else {
            return
        }
        isPaused = true
        isSpeaking = false
        updateNowPlaying()
    }

    private func resumePlayback() {
        activateAudioSession()
        if let audioPlayer {
            isSpeaking = audioPlayer.play()
        } else if let streamPlayer {
            streamPlayer.play()
            isSpeaking = true
        } else if synthesizer.isPaused {
            synthesizer.continueSpeaking()
            isSpeaking = true
        } else if httpEngine != nil, httpSegments.indices.contains(httpSegmentIndex) {
            isSpeaking = true
            playCurrentHTTPSegment()
        } else {
            return
        }
        isPaused = false
        updateNowPlaying()
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in self?.handleAudioInterruption(type: type, options: options) }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in self?.handleRouteChange(reason: reason) }
        })
    }

    private func handleAudioInterruption(type raw: UInt?, options rawOptions: UInt) {
        guard let raw,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            if ignoresAudioFocus && !pausesForPhoneCalls { return }
            resumesAfterInterruption = isSpeaking
            if isSpeaking { pausePlayback() }
        case .ended:
            if ignoresAudioFocus && !pausesForPhoneCalls { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            if resumesAfterInterruption, options.contains(.shouldResume) { resumePlayback() }
            resumesAfterInterruption = false
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reason raw: UInt?) {
        guard let raw,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        if isSpeaking { pausePlayback() }
    }

    private func installRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.stopCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        addRemoteTarget(center.playCommand) { $0.resumePlayback() }
        addRemoteTarget(center.pauseCommand) { $0.pausePlayback() }
        addRemoteTarget(center.togglePlayPauseCommand) { controller in
            controller.isPaused ? controller.resumePlayback() : controller.pausePlayback()
        }
        addRemoteTarget(center.stopCommand) { controller in
            controller.stop()
            controller.onRemoteStop?()
        }
        addRemoteTarget(center.nextTrackCommand) { $0.skipForward(usesChapterPreference: true) }
        addRemoteTarget(center.previousTrackCommand) { $0.skipBackward(usesChapterPreference: true) }
    }

    private func addRemoteTarget(_ command: MPRemoteCommand, action: @escaping @MainActor (ReaderSpeechController) -> Void) {
        let target = command.addTarget { [weak self] _ in
            guard self != nil else { return .noSuchContent }
            Task { @MainActor [weak self] in
                guard let self else { return }
                action(self)
            }
            return .success
        }
        remoteCommandTargets.append((command, target))
    }

    func nextSegment() {
        guard isSpeaking || isPaused else { return }
        skipForward(usesChapterPreference: false)
    }

    func previousSegment() {
        guard isSpeaking || isPaused else { return }
        skipBackward(usesChapterPreference: false)
    }

    private func playCurrentSystemSegment() {
        guard systemSegments.indices.contains(systemSegmentIndex) else {
            finishNaturally()
            return
        }
        let utterance = AVSpeechUtterance(string: systemSegments[systemSegmentIndex])
        let selectedVoice = voiceIdentifier.isEmpty ? nil : AVSpeechSynthesisVoice(identifier: voiceIdentifier)
        utterance.voice = selectedVoice ?? AVSpeechSynthesisVoice(language: "zh-CN")
        let multiplier = followsSystemRate ? 1 : Float(speechRate + 5) / 10
        utterance.rate = min(
            max(AVSpeechUtteranceDefaultSpeechRate * multiplier, AVSpeechUtteranceMinimumSpeechRate),
            AVSpeechUtteranceMaximumSpeechRate
        )
        utterance.pitchMultiplier = 1
        synthesizer.speak(utterance)
        currentSegmentIndex = segmentIndexOffset + systemSegmentIndex
        isSpeaking = true
        isPaused = false
        updateNowPlaying()
    }

    private func skipForward(usesChapterPreference: Bool) {
        if usesChapterPreference && mediaButtonPerNext {
            onNextChapter?()
        } else if httpEngine != nil, httpSegmentIndex + 1 < httpSegments.count {
            stopCurrentHTTPPlayback()
            httpSegmentIndex += 1
            playCurrentHTTPSegment()
        } else if offlineActive, offlineSegmentIndex + 1 < offlineSegments.count {
            stopCurrentOfflinePlayback()
            offlineSegmentIndex += 1
            playCurrentOfflineSegment()
        } else if !systemSegments.isEmpty, systemSegmentIndex + 1 < systemSegments.count {
            changeSystemSegment(to: systemSegmentIndex + 1)
        } else {
            onNextChapter?()
        }
    }

    private func skipBackward(usesChapterPreference: Bool) {
        if usesChapterPreference && mediaButtonPerNext {
            onPreviousChapter?()
        } else if httpEngine != nil, httpSegmentIndex > 0 {
            stopCurrentHTTPPlayback()
            httpSegmentIndex -= 1
            playCurrentHTTPSegment()
        } else if offlineActive, offlineSegmentIndex > 0 {
            stopCurrentOfflinePlayback()
            offlineSegmentIndex -= 1
            playCurrentOfflineSegment()
        } else if !systemSegments.isEmpty, systemSegmentIndex > 0 {
            changeSystemSegment(to: systemSegmentIndex - 1)
        } else {
            onPreviousChapter?()
        }
    }

    private func stopCurrentHTTPPlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
        streamPlayer?.pause()
        streamLoader?.cancel()
        streamPlayer = nil
        streamLoader = nil
        if let streamCompletionToken {
            NotificationCenter.default.removeObserver(streamCompletionToken)
            self.streamCompletionToken = nil
        }
        httpTask?.cancel()
        httpTask = nil
    }

    private func stopCurrentOfflinePlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
        offlineTask?.cancel()
        offlineTask = nil
        offlineNextDataTask?.cancel()
        offlineNextDataTask = nil
        offlineNextSegmentIndex = -1
    }

    private func changeSystemSegment(to index: Int) {
        isChangingSystemSegment = true
        synthesizer.stopSpeaking(at: .immediate)
        systemSegmentIndex = index
        playCurrentSystemSegment()
        DispatchQueue.main.async { [weak self] in self?.isChangingSystemSegment = false }
    }

    private func updateNowPlaying() {
        guard isSpeaking || isPaused else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: chapterTitle,
            MPMediaItemPropertyAlbumTitle: bookName,
            MPMediaItemPropertyArtist: author,
            MPNowPlayingInfoPropertyPlaybackRate: isSpeaking ? 1 : 0
        ]
    }

    private func playCurrentHTTPSegment() {
        guard let engine = httpEngine, httpSegments.indices.contains(httpSegmentIndex) else {
            stop()
            return
        }
        let text = httpSegments[httpSegmentIndex]
        currentSegmentIndex = segmentIndexOffset + httpSegmentIndex
        let rate = speechRate + 5
        httpTask?.cancel()
        httpTask = Task { [weak self] in
            guard let self else { return }
            do {
                if streamsHTTPAudio {
                    let stream = try await httpService.audioStream(engine: engine, text: text, speechRate: rate)
                    try Task.checkCancellation()
                    if stream.isIncremental, stream.expectedContentLength ?? 0 > 0 {
                        playIncrementalHTTPStream(stream)
                    } else {
                        var data = Data()
                        for try await chunk in stream.chunks { data.append(chunk) }
                        try Task.checkCancellation()
                        try playBufferedHTTPAudio(data)
                    }
                } else {
                    let audio = try await httpService.audio(engine: engine, text: text, speechRate: rate)
                    try Task.checkCancellation()
                    try playBufferedHTTPAudio(audio.data)
                }
                isPaused = false
                updateNowPlaying()
                if !isSpeaking { throw CocoaError(.fileReadCorruptFile) }
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
                stop()
            }
        }
    }

    private func playBufferedHTTPAudio(_ data: Data) throws {
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        player.prepareToPlay()
        audioPlayer = player
        isSpeaking = player.play()
    }

    private func playIncrementalHTTPStream(_ stream: HttpTTSAudioStream) {
        let url = URL(string: "legado-tts-stream://audio/\(UUID().uuidString)")!
        let asset = AVURLAsset(url: url)
        let loader = IncrementalAudioResourceLoader(stream: stream)
        loader.install(on: asset)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        streamLoader = loader
        streamPlayer = player
        streamCompletionToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.incrementalPlayerDidFinish() }
        }
        player.play()
        isSpeaking = true
    }

    private func incrementalPlayerDidFinish() {
        stopCurrentHTTPPlayback()
        httpSegmentIndex += 1
        if httpSegmentIndex < httpSegments.count { playCurrentHTTPSegment() }
        else { finishNaturally() }
    }

    private func prefetchHTTP(engine: HttpTTS, texts: [String]) {
        guard !texts.isEmpty else { return }
        let rate = speechRate + 5
        let task = Task { [weak self] in
            guard let self else { return }
            for text in texts {
                guard !Task.isCancelled else { return }
                _ = try? await self.httpService.audio(engine: engine, text: text, speechRate: rate)
            }
        }
        httpPrefetchTasks.append(task)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        // 只认当前正在播的播放器；旧播放器的迟到回调不能把新一句的播放状态清掉。
        guard audioPlayer === player else { return }
        audioPlayer = nil
        guard flag else {
            if offlineActive, offlineRetryCount < 2 {
                offlineRetryCount += 1
                playCurrentOfflineSegment()
                return
            }
            errorMessage = offlineActive ? "离线语音播放失败" : "HTTP TTS 音频播放失败"
            stop()
            return
        }
        if offlineActive {
            offlineSegmentIndex += 1
            if offlineSegmentIndex < offlineSegments.count {
                playCurrentOfflineSegment()
            } else {
                finishNaturally()
            }
            return
        }
        httpSegmentIndex += 1
        if httpSegmentIndex < httpSegments.count {
            playCurrentHTTPSegment()
        } else {
            finishNaturally()
        }
    }

    private func finishNaturally() {
        let shouldContinue = continuesAcrossChapters
        stop()
        if shouldContinue { completionCount += 1 }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard !isChangingSystemSegment else { return }
        systemSegmentIndex += 1
        if systemSegmentIndex < systemSegments.count { playCurrentSystemSegment() }
        else { finishNaturally() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        guard !isChangingSystemSegment else { return }
        guard !synthesizer.isSpeaking else { return }
        isSpeaking = false
        isPaused = false
        updateNowPlaying()
    }
}
