//
//  RealTimeSubtitleApp.swift
//  实时字幕 (Live Bilingual Subtitles for iPhone 16 Plus / iOS 18+)
//
//  使用前请在 Xcode 项目中完成以下 3 项配置：
//  1. Deployment Target 设为 iOS 18.0 或更高版本（iPhone 16 Plus 原生支持）
//  2. Target -> Info (Info.plist) 添加两项权限描述：
//     - Privacy - Speech Recognition Usage Description (NSSpeechRecognitionUsageDescription)
//     - Privacy - Microphone Usage Description (NSMicrophoneUsageDescription)
//  3. App 显示名称：在 Target -> General -> Display Name 中填写「实时字幕」
//  4. 离线翻译说明：首次翻译日语或英语时，系统会弹出离线语言包下载提示，
//     下载完成后即可完全在本地离线运行（需真机运行，Xcode 模拟器不支持 Translation 框架）。
//

import SwiftUI
import Speech
import AVFoundation
import AVKit
import Translation
import NaturalLanguage
import UniformTypeIdentifiers

// MARK: - App 入口
@main
struct RealTimeSubtitleApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - 支持的识别语言
enum SubtitleLanguage: String, CaseIterable, Identifiable {
    case chinese = "zh-CN"
    case japanese = "ja-JP"
    case english = "en-US"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .chinese: return "中文（默认）"
        case .japanese: return "日语 → 译中文"
        case .english: return "英语 → 译中文"
        }
    }

    var shortName: String {
        switch self {
        case .chinese: return "中文"
        case .japanese: return "日语"
        case .english: return "英语"
        }
    }

    var translationSourceLanguage: Locale.Language? {
        switch self {
        case .chinese: return nil
        case .japanese: return Locale.Language(identifier: "ja")
        case .english: return Locale.Language(identifier: "en")
        }
    }
}

// MARK: - 工作模式
enum CaptureMode: String, CaseIterable, Identifiable {
    case localVideo = "本地视频"
    case liveMic = "实时收音"

    var id: String { rawValue }
}

// MARK: - 带时间戳的字幕片段（用于本地视频同步）
struct TimedSubtitleLine: Identifiable, Equatable {
    let id = UUID()
    let startTime: TimeInterval
    let endTime: TimeInterval
    let text: String
}

// MARK: - 语音识别管理器
@MainActor
final class SpeechSubtitleManager: ObservableObject {
    @Published var selectedLanguage: SubtitleLanguage = .chinese
    @Published var currentSubtitle: String = ""
    @Published var translatedSubtitle: String = ""
    @Published var isListening: Bool = false
    @Published var isProcessingVideo: Bool = false
    @Published var statusMessage: String = "准备就绪"
    @Published var timedLines: [TimedSubtitleLine] = []

    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()

    private let languageRecognizer = NLLanguageRecognizer()

    /// 判断当前文本是否需要翻译成中文（非中文且为日语或英语时返回对应的源语言）
    func detectedSourceLanguageForTranslation(text: String) -> Locale.Language? {
        if let explicitSource = selectedLanguage.translationSourceLanguage {
            return explicitSource
        }
        // 即便在默认中文模式下，如果识别内容主要是日语或英语，也自动触发翻译
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return nil }
        languageRecognizer.reset()
        languageRecognizer.processString(trimmed)
        guard let dominant = languageRecognizer.dominantLanguage else { return nil }
        switch dominant {
        case .japanese:
            return Locale.Language(identifier: "ja")
        case .english:
            return Locale.Language(identifier: "en")
        default:
            return nil
        }
    }

    func requestPermissions() async -> Bool {
        let speechStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        guard speechStatus == .authorized else {
            statusMessage = "请在系统设置中开启语音识别权限"
            return false
        }

        let micGranted = await AVAudioApplication.requestRecordPermission()
        if !micGranted {
            statusMessage = "请在系统设置中开启麦克风权限"
            return false
        }
        return true
    }

    // MARK: - 模式 1：实时麦克风收音识别（适用于外放视频或跨设备观影）
    func startLiveMicRecognition() {
        stopAllRecognition()

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: selectedLanguage.rawValue)),
              recognizer.isAvailable else {
            statusMessage = "当前语言的语音识别服务不可用"
            return
        }
        self.speechRecognizer = recognizer

        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }
            self.recognitionRequest = request

            let inputNode = audioEngine.inputNode
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
                self?.recognitionRequest?.append(buffer)
            }

            audioEngine.prepare()
            try audioEngine.start()

            isListening = true
            statusMessage = recognizer.supportsOnDeviceRecognition
                ? "正在本地离线识别（\(selectedLanguage.shortName)）..."
                : "正在识别（\(selectedLanguage.shortName)）..."

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let result {
                        // 仅保留最新 2 句左右，避免字幕遮挡屏幕
                        let fullText = result.bestTranscription.formattedString
                        self.currentSubtitle = self.trimToRecentSubtitle(fullText)
                    }
                    if let error {
                        if self.isListening {
                            self.statusMessage = "识别中断：\(error.localizedDescription)"
                            self.stopAllRecognition()
                        }
                    }
                }
            }
        } catch {
            statusMessage = "启动收音失败：\(error.localizedDescription)"
            stopAllRecognition()
        }
    }

    // MARK: - 模式 2：本地视频音轨识别并生成同步字幕时间轴
    func transcribeLocalVideo(url: URL) {
        stopAllRecognition()
        timedLines = []
        currentSubtitle = ""
        translatedSubtitle = ""

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: selectedLanguage.rawValue)),
              recognizer.isAvailable else {
            statusMessage = "当前语言的语音识别不可用"
            return
        }
        self.speechRecognizer = recognizer

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        isProcessingVideo = true
        statusMessage = "正在本地解析视频语音（\(selectedLanguage.shortName)）..."

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let result {
                    self.timedLines = self.buildSubtitleLines(from: result.bestTranscription.segments)
                    if result.isFinal {
                        self.isProcessingVideo = false
                        self.statusMessage = "字幕生成完成（共 \(self.timedLines.count) 条），可直接播放"
                    }
                }
                if let error {
                    self.isProcessingVideo = false
                    self.statusMessage = "视频识别提示：\(error.localizedDescription)"
                }
            }
        }
    }

    func updateSubtitleForPlaybackTime(_ time: TimeInterval) {
        if let active = timedLines.first(where: { time >= $0.startTime && time <= $0.endTime + 0.4 }) {
            if currentSubtitle != active.text {
                currentSubtitle = active.text
            }
        } else if !timedLines.isEmpty {
            currentSubtitle = ""
            translatedSubtitle = ""
        }
    }

    func stopAllRecognition() {
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isListening = false
        isProcessingVideo = false
    }

    private func trimToRecentSubtitle(_ text: String, maxLength: Int = 55) -> String {
        guard text.count > maxLength else { return text }
        let startIndex = text.index(text.endIndex, offsetBy: -maxLength)
        return String(text[startIndex...]).trimmingCharacters(in: .whitespaces)
    }

    /// 将词级时间戳片段按停顿或长度分组为易读的字幕行
    private func buildSubtitleLines(from segments: [SFTranscriptionSegment]) -> [TimedSubtitleLine] {
        guard !segments.isEmpty else { return [] }
        var lines: [TimedSubtitleLine] = []
        var bufferText = ""
        var lineStart = segments[0].timestamp
        var lastEnd = segments[0].timestamp + segments[0].duration

        let needsSpace = (selectedLanguage == .english)

        for segment in segments {
            let gap = segment.timestamp - lastEnd
            let proposedLength = bufferText.count + segment.substring.count

            if !bufferText.isEmpty && (gap > 0.7 || proposedLength > 36) {
                lines.append(TimedSubtitleLine(
                    startTime: lineStart,
                    endTime: lastEnd,
                    text: bufferText.trimmingCharacters(in: .whitespaces)
                ))
                bufferText = ""
                lineStart = segment.timestamp
            }

            if bufferText.isEmpty {
                bufferText = segment.substring
            } else {
                bufferText += (needsSpace ? " " : "") + segment.substring
            }
            lastEnd = segment.timestamp + segment.duration
        }

        if !bufferText.isEmpty {
            lines.append(TimedSubtitleLine(
                startTime: lineStart,
                endTime: lastEnd,
                text: bufferText.trimmingCharacters(in: .whitespaces)
            ))
        }
        return lines
    }
}

// MARK: - 主界面
struct ContentView: View {
    @StateObject private var manager = SpeechSubtitleManager()
    @State private var captureMode: CaptureMode = .localVideo
    @State private var showFileImporter = false

    // 本地视频播放状态
    @State private var player: AVPlayer?
    @State private var localVideoURL: URL?
    @State private var timeObserverToken: Any?

    // Apple 原生本地翻译配置（iOS 18+）
    @State private var translationConfig: TranslationSession.Configuration?
    @State private var lastTranslatedSourceText: String = ""
    @State private var activeTranslationSource: Locale.Language?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                // 模式切换
                Picker("模式", selection: $captureMode) {
                    ForEach(CaptureMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .onChange(of: captureMode) { _, _ in
                    manager.stopAllRecognition()
                    manager.currentSubtitle = ""
                    manager.translatedSubtitle = ""
                }

                // 语言选择栏
                languageSelectorBar

                // 主显示区域（视频播放器或实时收音波形卡片）
                ZStack(alignment: .bottom) {
                    if captureMode == .localVideo {
                        videoPlayerArea
                    } else {
                        liveMicArea
                    }

                    // 悬浮双语字幕条
                    subtitleOverlay
                        .padding(.horizontal, 12)
                        .padding(.bottom, 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal)

                // 底部控制区
                controlBar
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            }
            .navigationTitle("实时字幕")
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie],
                allowsMultipleSelection: false
            ) { result in
                handleImportedVideo(result)
            }
            // 监听原文变化，若是日语/英语则触发本地离线翻译
            .onChange(of: manager.currentSubtitle) { _, newText in
                triggerTranslationIfNeeded(for: newText)
            }
            .onChange(of: manager.selectedLanguage) { _, _ in
                manager.translatedSubtitle = ""
                lastTranslatedSourceText = ""
                if captureMode == .localVideo, let url = localVideoURL {
                    manager.transcribeLocalVideo(url: url)
                } else if manager.isListening {
                    manager.startLiveMicRecognition()
                }
            }
            // iOS 18+ 本地离线翻译任务
            .translationTask(translationConfig) { session in
                let sourceText = manager.currentSubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !sourceText.isEmpty, sourceText != lastTranslatedSourceText else { return }
                do {
                    let response = try await session.translate(sourceText)
                    await MainActor.run {
                        manager.translatedSubtitle = response.targetText
                        lastTranslatedSourceText = sourceText
                    }
                } catch {
                    // 忽略快速刷新导致的取消错误；若缺少语言包系统会自动提示下载
                }
            }
            .task {
                _ = await manager.requestPermissions()
            }
        }
    }

    // MARK: - 语言选择条
    private var languageSelectorBar: some View {
        HStack(spacing: 8) {
            ForEach(SubtitleLanguage.allCases) { lang in
                Button {
                    manager.selectedLanguage = lang
                } label: {
                    Text(lang.displayName)
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                        .background(
                            manager.selectedLanguage == lang
                                ? Color.accentColor
                                : Color(.secondarySystemBackground)
                        )
                        .foregroundStyle(manager.selectedLanguage == lang ? .white : .primary)
                        .clipShape(Capsule())
                }
            }
        }
        .padding(.horizontal)
    }

    // MARK: - 本地视频播放区
    private var videoPlayerArea: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text("从「文件」导入视频即可本地识别双语字幕")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("选择本地视频") {
                        showFileImporter = true
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.secondarySystemBackground))
            }
        }
    }

    // MARK: - 实时收音视图
    private var liveMicArea: some View {
        VStack(spacing: 16) {
            Image(systemName: manager.isListening ? "waveform.circle.fill" : "mic.circle")
                .font(.system(size: 64))
                .foregroundStyle(manager.isListening ? Color.green : Color.secondary)
                .symbolEffect(.pulse, isActive: manager.isListening)

            Text(manager.statusMessage)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.secondarySystemBackground))
    }

    // MARK: - 字幕悬浮显示层（支持中文单语 / 日英双语同显）
    private var subtitleOverlay: some View {
        Group {
            if !manager.currentSubtitle.isEmpty {
                VStack(spacing: 6) {
                    // 原文字幕
                    Text(manager.currentSubtitle)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)

                    // 若为日语/英语，同时显示中文翻译
                    if !manager.translatedSubtitle.isEmpty,
                       manager.detectedSourceLanguageForTranslation(text: manager.currentSubtitle) != nil {
                        Text(manager.translatedSubtitle)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(.yellow)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(.black.opacity(0.78))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .animation(.easeInOut(duration: 0.15), value: manager.currentSubtitle)
            }
        }
    }

    // MARK: - 底部控制栏
    private var controlBar: some View {
        VStack(spacing: 8) {
            Text(manager.statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            HStack(spacing: 12) {
                if captureMode == .localVideo {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("导入视频", systemImage: "folder.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else {
                    Button {
                        if manager.isListening {
                            manager.stopAllRecognition()
                            manager.statusMessage = "已停止识别"
                        } else {
                            manager.startLiveMicRecognition()
                        }
                    } label: {
                        Label(
                            manager.isListening ? "停止实时识别" : "开始实时识别",
                            systemImage: manager.isListening ? "stop.fill" : "mic.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(manager.isListening ? .red : .accentColor)
                    .controlSize(.large)
                }
            }
        }
    }

    // MARK: - 辅助方法
    private func triggerTranslationIfNeeded(for text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            manager.translatedSubtitle = ""
            return
        }

        guard let sourceLang = manager.detectedSourceLanguageForTranslation(text: trimmed) else {
            // 中文模式且内容为中文，不显示翻译行
            manager.translatedSubtitle = ""
            return
        }

        let targetLang = Locale.Language(identifier: "zh-Hans")
        if translationConfig == nil || activeTranslationSource != sourceLang {
            activeTranslationSource = sourceLang
            translationConfig = TranslationSession.Configuration(source: sourceLang, target: targetLang)
        } else {
            translationConfig?.invalidate()
        }
    }

    private func handleImportedVideo(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let pickedURL = urls.first else { return }
            let accessGranted = pickedURL.startAccessingSecurityScopedResource()
            defer {
                if accessGranted { pickedURL.stopAccessingSecurityScopedResource() }
            }

            // 复制到应用临时目录，确保播放器与语音识别引擎均可稳定读取
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(pickedURL.pathExtension)
            do {
                if FileManager.default.fileExists(atPath: tempURL.path) {
                    try FileManager.default.removeItem(at: tempURL)
                }
                try FileManager.default.copyItem(at: pickedURL, to: tempURL)
                setupPlayer(with: tempURL)
                localVideoURL = tempURL
                manager.transcribeLocalVideo(url: tempURL)
            } catch {
                manager.statusMessage = "导入视频失败：\(error.localizedDescription)"
            }
        case .failure(let error):
            manager.statusMessage = "选择文件取消或失败：\(error.localizedDescription)"
        }
    }

    private func setupPlayer(with url: URL) {
        if let token = timeObserverToken, let oldPlayer = player {
            oldPlayer.removeTimeObserver(token)
            timeObserverToken = nil
        }

        let newPlayer = AVPlayer(url: url)
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            Task { @MainActor in
                manager.updateSubtitleForPlaybackTime(time.seconds)
            }
        }
        self.player = newPlayer
    }
}
