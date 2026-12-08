@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import QwenWhisperApp

/// Plays an audio file into the live pipeline in real time, like a microphone would.
private final class FileAudioCapture: LiveAudioCapturing, @unchecked Sendable {
    var onAudioLevel: (@Sendable (Float) -> Void)?
    var onSamples: (@Sendable ([Float]) -> Void)?
    private(set) var finished = false
    private let samples: [Float]
    private var feeder: Task<Void, Never>?
    private var onFailure: (@Sendable (AppFailure) -> Void)?

    init(url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        samples = LivePCMDownsampler().convert(buffer)
    }

    func start(onFailure: @escaping @Sendable (AppFailure) -> Void) async throws {
        self.onFailure = onFailure
        let chunk = Int(LiveAudioCaptureSupport.targetSampleRate / 10)
        // Trailing silence lets the last words get decoded, as when the speaker pauses before stopping.
        let padded = samples + [Float](repeating: 0, count: chunk * 20)
        feeder = Task { [weak self] in
            for start in stride(from: 0, to: padded.count, by: chunk) {
                guard let self, !Task.isCancelled else { return }
                let slice = Array(padded[start ..< min(start + chunk, padded.count)])
                self.onSamples?(slice)
                self.onAudioLevel?(LiveAudioCaptureSupport.audioLevel(for: slice))
                try? await Task.sleep(for: .milliseconds(100))
            }
            self?.finished = true
        }
    }

    func stop() {
        feeder?.cancel()
    }

    func interrupt(with error: AppFailure) {
        stop()
        onFailure?(error)
    }
}

private actor UpdateLog {
    private(set) var updates: [(text: String, captureFinished: Bool)] = []
    func add(_ text: String, captureFinished: Bool) { updates.append((text, captureFinished)) }
}

private func normalized(_ text: String) -> String {
    text.lowercased().replacingOccurrences(of: "ё", with: "е")
}

/// Real speech using an installed model, Whisper Small by default.
/// Run with: RUN_MODEL_TESTS=1 swift test --filter LiveTranscriptionAudio
/// CI sets DOWNLOAD_LIVE_TEST_MODEL=1 to install the model in a temporary cache.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RUN_MODEL_TESTS"] == "1"), .timeLimit(.minutes(15)))
func liveTranscriptionAudioShowsWordsWhileSpeakingAndEndsWithFullText() async throws {
    let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/live-ru.m4a")
    let capture = try FileAudioCapture(url: fixture)
    let recoveryDirectory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: recoveryDirectory) }
    let downloadTestModel = ProcessInfo.processInfo.environment["DOWNLOAD_LIVE_TEST_MODEL"] == "1"
    let cache = downloadTestModel
        ? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        : StorageService.makeModelsURL()
    defer {
        if downloadTestModel { try? FileManager.default.removeItem(at: cache) }
    }
    let modelManager = ModelManager(rootURL: cache)
    let service = RealtimeTranslationService(modelManager: modelManager, recoveryDirectory: recoveryDirectory, makeCapture: { _ in capture })
    let log = UpdateLog()
    let modelID = ProcessInfo.processInfo.environment["LIVE_ASR_MODEL"] ?? AppSettings.defaults.whisperModelID
    if downloadTestModel {
        let plan = try await ModelDownloadPlan.review(.speech(modelID))
        print("Downloading \(plan.request.title) (\(ModelTransfer.sizeLabel(plan.totalBytes))) into a temporary test cache.")
        try await modelManager.installDownload(plan) { _ in }
    }

    let configuration = LiveTranslationConfiguration(
        source: .microphone,
        targetLanguage: .original,
        whisperModelID: modelID,
        qwenModelID: AppSettings.defaults.qwenModelID,
        updateInterval: .milliseconds(AppSettings.defaults.liveTranslationIntervalMs)
    )
    _ = try await service.start(
        configuration: configuration,
        onAudioLevel: { _ in },
        onTextModelProgress: { _ in },
        onUpdate: { update in
            let finished = capture.finished
            Task { await log.add(update.translatedText, captureFinished: finished) }
        },
        onCaptureFailure: { error, _ in Issue.record(error) }
    )

    // Wait for the audio to play out, then give the loop a moment to decode the tail.
    while !capture.finished { try await Task.sleep(for: .milliseconds(200)) }
    try await Task.sleep(for: .seconds(5))
    let final = try #require(try await service.stop())

    let updates = await log.updates
    let finalText = normalized(final)
    print("Live updates:\n" + updates.map { "  \($0.captureFinished ? "after " : "during") | \($0.text)" }.joined(separator: "\n"))

    #expect(updates.contains { !$0.captureFinished }, "no text was shown while the audio was still playing")
    #expect(!updates.contains { $0.text.contains("<|") }, "Whisper special tokens leaked into the text")
    for word in ["проверка", "погода", "парк"] {
        #expect(finalText.contains(word), "final text is missing \"\(word)\": \(finalText)")
    }

    let interruptedCapture = try FileAudioCapture(url: fixture)
    let interruptedService = RealtimeTranslationService(
        modelManager: modelManager,
        recoveryDirectory: recoveryDirectory,
        makeCapture: { _ in interruptedCapture }
    )
    var systemAudioConfiguration = configuration
    systemAudioConfiguration.source = .systemAudio
    let error = AppFailure.systemAudioInterrupted("Test audio source disconnected.")
    let (failures, reporter) = AsyncStream.makeStream(of: AppFailure.self)
    let timeout = Task {
        try? await Task.sleep(for: .seconds(30))
        reporter.finish()
    }
    defer { timeout.cancel() }
    let interruptedArchive = try #require(try await interruptedService.start(
        configuration: systemAudioConfiguration,
        onAudioLevel: { _ in },
        onTextModelProgress: { _ in },
        onUpdate: { update in
            #expect(!update.isFinal)
            interruptedCapture.interrupt(with: error)
        },
        onCaptureFailure: { failure, _ in
            reporter.yield(failure)
            reporter.finish()
        }
    ))
    var failuresIterator = failures.makeAsyncIterator()
    #expect(await failuresIterator.next() == error)
    await #expect(throws: error) {
        try await interruptedService.stop()
    }
    #expect(!interruptedArchive.recovery().transcript.isEmpty)
}

/// Downloads every Qwen preset into a temporary cache and checks it loads and rewrites text.
/// Run with: RUN_QWEN_PRESET_TESTS=1 swift test --filter qwenPresetsLoadAndRewrite
@Test(.enabled(if: ProcessInfo.processInfo.environment["RUN_QWEN_PRESET_TESTS"] == "1"), .timeLimit(.minutes(60)))
func qwenPresetsLoadAndRewrite() async throws {
    for preset in ModelCatalog.qwenPresets {
        let cache = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let manager = ModelManager(rootURL: cache)
        try await manager.installDownload(try await ModelDownloadPlan.review(.text(preset.modelID))) { _ in }
        var settings = AppSettings.defaults
        settings.qwenModelID = preset.modelID
        let container = try await manager.prepareQwen(settings: settings) { _ in }
        let result = try await rewriteText(
            modelContainer: container,
            inputText: "ну короче привет мир как дела",
            locale: Locale(identifier: "ru_RU"),
            mode: .aggressive
        ) { _ in }
        print("\(preset.title): \(result.latency) → \(result.rewrittenText)")
        #expect(!result.rewrittenText.isEmpty, "\(preset.title) returned empty text")
    }
}
