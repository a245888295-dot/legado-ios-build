import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

/// 离线引擎设置页：模型导入 / 音色试听 / 缓存清理。
struct OfflineTTSView: View {
    @AppStorage("offlineTTSVoice") private var selectedVoiceID = OfflineTTSVoiceCatalog.defaultVoiceID
    @State private var isInstalled = OfflineTTSLocator.isInstalled
    @State private var isBundled = OfflineTTSLocator.hasBundledModel
    @State private var hasImported = OfflineTTSLocator.hasImportedModel
    @State private var installedPath = OfflineTTSLocator.locate()?.directory.path ?? ""
    @State private var cacheBytes: Int64 = 0
    @State private var showImporter = false
    @State private var isImporting = false
    @State private var message: String?
    @State private var errorMessage: String?

    private var selectedVoice: OfflineTTSVoice {
        OfflineTTSVoiceCatalog.voice(for: selectedVoiceID) ?? OfflineTTSVoiceCatalog.defaultVoice
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("模型状态")
                    Spacer()
                    Text(isInstalled ? (hasImported ? "已安装（手动导入）" : "已内置，可直接使用") : "未安装")
                        .foregroundStyle(isInstalled ? .green : .orange)
                }
                if hasImported {
                    Text(installedPath)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                } else if isBundled {
                    Text("模型随安装包内置，不占用额外存储，无需下载或导入。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if isImporting {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在复制模型文件…")
                    }
                }
            } header: {
                Text("Kokoro 离线引擎")
            } footer: {
                Text("模型完全离线运行，不联网、不消耗流量。已内置模型时可直接使用；进入阅读页会提前把模型读入内存，首次朗读只需等首句合成（通常不到 1 秒）。")
            }

            Section {
                if isBundled && !hasImported {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                        Text("使用 App 内置模型，无需下载或导入")
                    }
                } else {
                    Button {
                        showImporter = true
                    } label: {
                        Label("导入模型文件夹…", systemImage: "folder.badge.plus")
                    }
                    .disabled(isImporting)
                    if hasImported {
                        Button(role: .destructive) {
                            removeInstalledModel()
                        } label: {
                            Label("移除已导入的模型", systemImage: "trash")
                        }
                        .disabled(isImporting)
                    }
                    if !isBundled {
                        Link(destination: URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-int8-multi-lang-v1_1.tar.bz2")!) {
                            Label("下载 kokoro-int8-multi-lang-v1_1（约 147 MB）", systemImage: "arrow.down.circle")
                        }
                    }
                }
            } header: {
                Text("模型文件")
            } footer: {
                if !isBundled || hasImported {
                    Text("手动导入的模型会覆盖内置模型。步骤：下载 .tar.bz2 并解压出 kokoro-int8-multi-lang-v1_1 文件夹，传到手机后点“导入模型文件夹”选中它即可。")
                }
            }

            Section("发音音色") {
                NavigationLink(destination: OfflineTTSVoiceListView(selectedVoiceID: $selectedVoiceID)) {
                    HStack {
                        Text("当前音色")
                        Spacer()
                        Text(selectedVoice.friendlyName)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("共 \(OfflineTTSVoiceCatalog.voices.count) 个中文音色（\(OfflineTTSVoiceCatalog.femaleVoices.count) 女声 / \(OfflineTTSVoiceCatalog.maleVoices.count) 男声），按女声、男声分组；名字后是音色特点，均可点“试听”后再选。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Text("合成缓存")
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file))
                        .foregroundStyle(.secondary)
                }
                Button(role: .destructive) {
                    Task { await clearCache() }
                } label: {
                    Label("清空缓存", systemImage: "trash")
                }
                .disabled(cacheBytes == 0)
            } footer: {
                Text("最近朗读过的句子会缓存成 WAV（上限 64 MB），再次朗读同一段文字时直接复用，不再重新合成。")
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("离线朗读")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await refreshCacheSize()
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { await importModel(from: url) }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好", role: .cancel) { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private func refreshState() {
        let installation = OfflineTTSLocator.locate()
        isInstalled = installation != nil
        isBundled = OfflineTTSLocator.hasBundledModel
        hasImported = OfflineTTSLocator.hasImportedModel
        installedPath = installation?.directory.path ?? ""
        if OfflineTTSVoiceCatalog.voice(for: selectedVoiceID) == nil {
            selectedVoiceID = OfflineTTSVoiceCatalog.defaultVoiceID
        }
    }

    @MainActor
    private func refreshCacheSize() async {
        refreshState()
        cacheBytes = await OfflineTTSService.shared.cacheSize()
    }

    @MainActor
    private func clearCache() async {
        await OfflineTTSService.shared.clearCache()
        cacheBytes = await OfflineTTSService.shared.cacheSize()
    }

    @MainActor
    private func removeInstalledModel() {
        do {
            try FileManager.default.removeItem(at: OfflineTTSLocator.importDirectory)
            refreshState()
            message = "已移除导入的模型。"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func importModel(from url: URL) async {
        isImporting = true
        errorMessage = nil
        defer { isImporting = false }

        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        do {
            let source = try Self.locateModelDirectory(in: url)
            let destination = OfflineTTSLocator.importDirectory
            let failure = await Task.detached(priority: .userInitiated) { () -> String? in
                let manager = FileManager.default
                do {
                    try manager.createDirectory(
                        at: OfflineTTSLocator.applicationSupportRoot,
                        withIntermediateDirectories: true
                    )
                    if manager.fileExists(atPath: destination.path) {
                        try manager.removeItem(at: destination)
                    }
                    try manager.copyItem(at: source, to: destination)
                    return OfflineTTSLocator.isInstalled ? nil : "模型文件不完整，请确认导入的是解压后的 kokoro 文件夹。"
                } catch {
                    return error.localizedDescription
                }
            }.value

            refreshState()
            if let failure {
                errorMessage = failure
            } else {
                message = "模型已导入，可以在朗读设置里选择“离线引擎（Kokoro）”。"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 兼容“选中模型文件夹本身”和“选中它的上一层文件夹”两种情况。
    private static func locateModelDirectory(in url: URL) throws -> URL {
        let manager = FileManager.default
        let markers = ["model.onnx", "model.int8.onnx"]
        if markers.contains(where: { manager.fileExists(atPath: url.appendingPathComponent($0).path) }) {
            return url
        }
        let children = (try? manager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        for child in children {
            if markers.contains(where: { manager.fileExists(atPath: child.appendingPathComponent($0).path) }) {
                return child
            }
        }
        throw OfflineTTSError.modelMissing
    }
}

/// 音色列表 + 试听。
struct OfflineTTSVoiceListView: View {
    @Binding var selectedVoiceID: Int
    @State private var previewingID: Int?
    @State private var previewTask: Task<Void, Never>?
    @State private var player: AVAudioPlayer?
    @State private var errorMessage: String?

    var body: some View {
        List {
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            Section("女声（\(OfflineTTSVoiceCatalog.femaleVoices.count)）") {
                ForEach(OfflineTTSVoiceCatalog.femaleVoices) { voice in
                    voiceRow(voice)
                }
            }
            Section("男声（\(OfflineTTSVoiceCatalog.maleVoices.count)）") {
                ForEach(OfflineTTSVoiceCatalog.maleVoices) { voice in
                    voiceRow(voice)
                }
            }
        }
        .navigationTitle("中文音色")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            previewTask?.cancel()
            player?.stop()
            player = nil
        }
    }

    @ViewBuilder
    private func voiceRow(_ voice: OfflineTTSVoice) -> some View {
        HStack {
            Button {
                selectedVoiceID = voice.id
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(voice.friendlyName)
                        Text("编号 \(voice.name)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if selectedVoiceID == voice.id {
                        Image(systemName: "checkmark")
                            .foregroundStyle(.tint)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                audition(voice)
            } label: {
                if previewingID == voice.id {
                    ProgressView()
                } else {
                    Text("试听")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(previewingID != nil || !OfflineTTSLocator.isInstalled)
        }
    }

    private func audition(_ voice: OfflineTTSVoice) {
        previewTask?.cancel()
        player?.stop()
        player = nil
        guard OfflineTTSLocator.isInstalled else {
            errorMessage = OfflineTTSError.modelMissing.errorDescription
            return
        }
        errorMessage = nil
        previewingID = voice.id
        OfflineTTSService.shared.warmUp()
        previewTask = Task { @MainActor in
            do {
                let data = try await OfflineTTSService.shared.wav(
                    text: "你好，这是离线朗读的试听，希望这个声音你听着舒服。",
                    sid: voice.id,
                    speed: 1.0
                )
                try Task.checkCancellation()
                let player = try AVAudioPlayer(data: data)
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
                try? AVAudioSession.sharedInstance().setActive(true)
                self.player = player
                player.prepareToPlay()
                player.play()
            } catch is CancellationError {
                previewingID = nil
                return
            } catch {
                errorMessage = error.localizedDescription
            }
            previewingID = nil
        }
    }
}
