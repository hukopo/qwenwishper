import ArgmaxCore
import CryptoKit
import HuggingFace
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
@preconcurrency import WhisperBridge

struct ModelAvailability: Sendable, Equatable {
    enum State: Sendable, Equatable {
        case idle
        case checkingDownload
        /// Model is warming up (CoreML compilation, initial load).
        case loading
        /// Model is actively processing: Whisper is transcribing, Qwen is rewriting.
        case processing
        case downloading(ModelTransfer)
        case ready
        case failed(String)
        /// Model is intentionally disabled by the user.
        case disabled
    }

    var whisper: State = .idle
    var qwen: State = .idle
    var downloadedGigaAM: Set<GigaAMModel> = []
    var hasTextModelOnDisk = false
}

final class WhisperRuntimeBox: @unchecked Sendable {
    let value: WhisperKit

    init(value: WhisperKit) {
        self.value = value
    }
}

private final class PreviewCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var shouldContinue: Bool { lock.withLock { !cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

actor ModelManager: ModelRuntimeManaging {
    private let fileManager: FileManager
    private let rootURL: URL
    private var whisperKit: WhisperRuntimeBox?
    private var whisperPreparation: Task<Void, Error>?
    private var loadedWhisperModelID: String?
    private var gigaAMRecognizers: [GigaAMModel: GigaAMRecognizer] = [:]
    private var isDownloadingModel = false
    private var qwenContainer: ModelContainer?
    private var loadedQwenModelID: String?

    init(fileManager: FileManager = .default, rootURL: URL = StorageService.makeModelsURL()) {
        self.fileManager = fileManager
        self.rootURL = rootURL
    }

    func resetAll() throws {
        guard !isDownloadingModel else { throw AppFailure.alreadyBusy }
        whisperKit = nil
        loadedWhisperModelID = nil
        gigaAMRecognizers.removeAll()
        qwenContainer = nil
        loadedQwenModelID = nil
        if fileManager.fileExists(atPath: rootURL.path) {
            try fileManager.removeItem(at: rootURL)
        }
    }

    func cachedAvailability(settings: AppSettings) -> ModelAvailability {
        var availability = ModelAvailability()
        availability.downloadedGigaAM = Set(GigaAMModel.allCases.filter { $0.isDownloaded(at: gigaAMDirectory($0)) })
        if speechIsAvailable(settings) { availability.whisper = .ready }
        availability.hasTextModelOnDisk = existingTextDirectory(settings.qwenModelID) != nil
        if !settings.qwenEnabled { availability.qwen = .disabled }
        else if availability.hasTextModelOnDisk { availability.qwen = .ready }
        return availability
    }

    func preloadWhisperIfCached(settings: AppSettings, progress: @escaping @Sendable (ModelAvailability.State) -> Void) async {
        guard speechIsAvailable(settings) else { return }
        if let model = GigaAMModel(rawValue: settings.whisperModelID) {
            _ = try? prepareGigaAM(model, progress: progress)
        } else {
            try? await prepareWhisper(settings: settings, progress: progress)
        }
    }

    func preloadQwenIfCached(settings: AppSettings, progress: @escaping @Sendable (ModelAvailability.State) -> Void) async {
        guard qwenContainer == nil, existingTextDirectory(settings.qwenModelID) != nil else { return }
        _ = try? await prepareQwen(settings: settings, progress: progress)
    }

    func ensureModelsAvailable(settings: AppSettings, needsTextModel: Bool) throws {
        guard speechIsAvailable(settings) else { throw missing(.speech(settings.whisperModelID)) }
        if needsTextModel, existingTextDirectory(settings.qwenModelID) == nil { throw missing(.text(settings.qwenModelID)) }
    }

    private func speechIsAvailable(_ settings: AppSettings) -> Bool {
        if let model = GigaAMModel(rawValue: settings.whisperModelID) {
            return model.isDownloaded(at: gigaAMDirectory(model))
        }
        return validatedWhisperDirectory(settings: settings) != nil
    }

    func installDownload(_ plan: ModelDownloadPlan, progress: @escaping @Sendable (ModelAvailability.State) -> Void) async throws {
        guard !isDownloadingModel else { throw AppFailure.alreadyBusy }
        isDownloadingModel = true
        defer { isDownloadingModel = false }
        progress(.downloading(.init(downloadedBytes: 0, totalBytes: plan.totalBytes)))
        try await ModelDownload.install(plan, at: downloadDirectory(plan.request)) { progress(.downloading($0)) }
        switch plan.request {
        case .speech(let id):
            if loadedWhisperModelID == id { whisperKit = nil; loadedWhisperModelID = nil }
            if let model = GigaAMModel(rawValue: id) { gigaAMRecognizers[model] = nil }
        case .text(let id):
            if loadedQwenModelID == id { qwenContainer = nil; loadedQwenModelID = nil }
        }
        progress(.ready)
    }

    func prepareWhisper(settings: AppSettings, progress: @escaping @Sendable (ModelAvailability.State) -> Void) async throws {
        while let preparation = whisperPreparation {
            _ = try? await preparation.value
        }
        let preparation = Task {
            defer { whisperPreparation = nil }
            try await loadWhisperIfNeeded(settings: settings, progress: progress)
        }
        whisperPreparation = preparation
        try await preparation.value
    }

    private func loadWhisperIfNeeded(
        settings: AppSettings,
        progress: @escaping @Sendable (ModelAvailability.State) -> Void
    ) async throws {
        let id = settings.whisperModelID
        if whisperKit != nil, loadedWhisperModelID == id {
            progress(.ready)
            return
        }
        guard let folder = validatedWhisperDirectory(settings: settings),
              let tokenizer = availableWhisperTokenizer(in: folder, id: id) else { throw missing(.speech(id)) }
        progress(.loading)
        let whisper = try await loadWhisperRuntime(modelFolder: folder, tokenizerFolder: tokenizer)
        gigaAMRecognizers.removeAll()
        whisperKit = whisper
        loadedWhisperModelID = id
        progress(.ready)
    }

    func liveWhisperRuntime(
        settings: AppSettings,
        progress: @escaping @Sendable (ModelAvailability.State) -> Void
    ) async throws -> WhisperRuntimeBox {
        try await prepareWhisper(settings: settings, progress: progress)
        guard let whisperKit else {
            throw AppFailure.transcriptionFailed("WhisperKit was not initialized.")
        }
        return whisperKit
    }

    func transcribe(audioURL: URL, settings: AppSettings, progress: @escaping @Sendable (ModelAvailability.State) -> Void) async throws -> TranscriptionResultPayload {
        if let model = GigaAMModel(rawValue: settings.whisperModelID) {
            let recognizer = try prepareGigaAM(model, progress: progress)
            progress(.processing)
            defer { progress(.ready) }
            return try recognizer.transcribe(audioURL: audioURL)
        }
        try await prepareWhisper(settings: settings, progress: progress)
        guard let whisperKit else {
            throw AppFailure.transcriptionFailed("WhisperKit was not initialized.")
        }

        let startedAt = ContinuousClock.now
        let samples = try AudioProcessor.loadAudioAsFloatArray(fromPath: audioURL.path)
        let chunker = VADAudioChunker(windowPadding: 0, vad: whisperKit.value.voiceActivityDetector)
        let chunks = try await chunker.chunkAll(
            audioArray: samples,
            maxChunkLength: whisperKit.value.featureExtractor.windowSamples ?? Constants.defaultWindowSamples,
            decodeOptions: nil
        )
        let primaryOptions = DecodingOptions(
            task: .transcribe,
            language: "ru",
            temperature: 0,
            temperatureFallbackCount: 2,
            usePrefillPrompt: true,
            withoutTimestamps: true,
            wordTimestamps: false,
            windowClipTime: 0,
            noSpeechThreshold: 0.6,
            concurrentWorkerCount: 4
        )

        DiagnosticTrace.write("Starting Whisper transcription for \(audioURL.lastPathComponent).")
        let primaryText = try await transcribeText(
            whisperKit: whisperKit.value,
            chunks: chunks,
            options: primaryOptions,
            label: "primary"
        )

        let fallbackText: String
        if primaryText.isEmpty {
            let relaxedOptions = DecodingOptions(
                task: .transcribe,
                language: "ru",
                temperature: 0,
                temperatureFallbackCount: 4,
                usePrefillPrompt: true,
                detectLanguage: false,
                withoutTimestamps: true,
                wordTimestamps: false,
                windowClipTime: 0,
                compressionRatioThreshold: nil,
                logProbThreshold: nil,
                firstTokenLogProbThreshold: nil,
                noSpeechThreshold: nil,
                concurrentWorkerCount: 4
            )
            fallbackText = try await transcribeText(
                whisperKit: whisperKit.value,
                chunks: chunks,
                options: relaxedOptions,
                label: "relaxed-ru"
            )
        } else {
            fallbackText = primaryText
        }

        let finalText: String
        if fallbackText.isEmpty {
            let detectOptions = DecodingOptions(
                task: .transcribe,
                language: nil,
                temperature: 0,
                temperatureFallbackCount: 4,
                usePrefillPrompt: false,
                detectLanguage: true,
                withoutTimestamps: true,
                wordTimestamps: false,
                windowClipTime: 0,
                compressionRatioThreshold: nil,
                logProbThreshold: nil,
                firstTokenLogProbThreshold: nil,
                noSpeechThreshold: nil,
                concurrentWorkerCount: 4
            )
            finalText = try await transcribeText(
                whisperKit: whisperKit.value,
                chunks: chunks,
                options: detectOptions,
                label: "detect-language"
            )
        } else {
            finalText = fallbackText
        }

        guard !finalText.isEmpty else {
            DiagnosticTrace.write("Whisper transcription produced empty text after all attempts.")
            throw AppFailure.emptySpeech
        }

        let logText = finalText.replacingOccurrences(of: "\n", with: "\\n")
        DiagnosticTrace.write("Whisper transcription succeeded. length=\(finalText.count) text=\(logText)")

        return TranscriptionResultPayload(
            text: finalText,
            latency: startedAt.duration(to: .now),
            audioURL: audioURL
        )
    }

    func transcribePreview(samples: [Float], settings: AppSettings) async throws -> String {
        try Task.checkCancellation()
        if let model = GigaAMModel(rawValue: settings.whisperModelID) {
            let recognizer = try prepareGigaAM(model) { _ in }
            try Task.checkCancellation()
            return try recognizer.decode(samples)
        }
        let whisper = try await liveWhisperRuntime(settings: settings) { _ in }
        try Task.checkCancellation()
        let options = DecodingOptions(
            task: .transcribe, language: "ru", temperature: 0, temperatureFallbackCount: 0,
            usePrefillPrompt: true, withoutTimestamps: true, noSpeechThreshold: 0.6
        )
        let cancellation = PreviewCancellation()
        return try await withTaskCancellationHandler {
            let results = try await whisper.value.transcribe(audioArray: samples, decodeOptions: options) { _ in
                cancellation.shouldContinue
            }
            return TranscriptionUtilities.mergeTranscriptionResults(results).text
        } onCancel: {
            cancellation.cancel()
        }
    }

    func removeGigaAM(_ model: GigaAMModel) throws {
        guard !isDownloadingModel else { throw AppFailure.alreadyBusy }
        let directory = gigaAMDirectory(model)
        for path in [directory, ModelDownload.stagingDirectory(for: directory)] where fileManager.fileExists(atPath: path.path) {
            try fileManager.removeItem(at: path)
        }
        gigaAMRecognizers[model] = nil
    }

    func prepareGigaAM(_ model: GigaAMModel, progress: @escaping @Sendable (ModelAvailability.State) -> Void) throws -> GigaAMRecognizer {
        if let recognizer = gigaAMRecognizers[model] { progress(.ready); return recognizer }
        let directory = gigaAMDirectory(model)
        guard model.isDownloaded(at: directory) else { throw missing(.speech(model.rawValue)) }
        progress(.loading)
        guard ModelDownload.verifiedCache(model, at: directory) else {
            throw AppFailure.modelDownloadFailed("\(model.preset.title) is damaged. Open Models & Storage to review a replacement download.")
        }
        let recognizer = try GigaAMRecognizer(directory: directory)
        whisperKit = nil
        loadedWhisperModelID = nil
        gigaAMRecognizers = [model: recognizer]
        progress(.ready)
        return recognizer
    }

    private func gigaAMDirectory(_ model: GigaAMModel) -> URL {
        rootURL.appending(path: "gigaam").appending(path: model.rawValue)
    }

    private func missing(_ request: ModelDownloadPlan.Request) -> AppFailure {
        .modelNotDownloaded(request.title)
    }

    private func downloadDirectory(_ request: ModelDownloadPlan.Request) -> URL {
        switch request {
        case .speech(let id):
            if let model = GigaAMModel(rawValue: id) { return gigaAMDirectory(model) }
            return rootURL.appending(path: "speech-models").appending(path: cacheKey(id))
        case .text(let id):
            return rootURL.appending(path: "text-models").appending(path: cacheKey(id))
        }
    }

    private func cacheKey(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func prepareQwen(settings: AppSettings, progress: @escaping @Sendable (ModelAvailability.State) -> Void) async throws -> ModelContainer {
        let id = settings.qwenModelID
        if let qwenContainer, loadedQwenModelID == id { progress(.ready); return qwenContainer }
        guard let directory = existingTextDirectory(id) else { throw missing(.text(id)) }
        if let preflightFailure = qwenRuntimePreflightFailure() {
            progress(.failed(preflightFailure))
            throw AppFailure.rewriteFailed(preflightFailure)
        }
        progress(.loading)
        let container = try await loadLocalTextModel(from: directory)
        qwenContainer = container
        loadedQwenModelID = id
        progress(.ready)
        return container
    }

    private func existingTextDirectory(_ id: String) -> URL? {
        var directories = [downloadDirectory(.text(id))]
        if let repo = Repo.ID(rawValue: id) {
            let cache = HubCache(cacheDirectory: rootURL.appending(path: "hub"))
            if let revision = cache.resolveRevision(repo: repo, kind: .model, ref: "main"),
               let snapshot = try? cache.snapshotPath(repo: repo, kind: .model, commitHash: revision) {
                directories.append(snapshot)
            }
        }
        return directories.first { directory in
            let local = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            let present = Set(local.filter { fileManager.fileExists(atPath: $0.path) }.map(\.lastPathComponent))
            let required: Set<String> = ["config.json", "tokenizer.json", "tokenizer_config.json"]
            guard required.isSubset(of: present) else { return false }
            if present.contains(ModelWeightIndex.filename) {
                return ModelWeightIndex.isValid(in: directory, files: present)
            }
            return present.contains { $0.hasSuffix(".safetensors") }
        }
    }

    private func validatedWhisperDirectory(settings: AppSettings) -> URL? {
        let id = settings.whisperModelID
        let legacyNames = [id, "openai_whisper-\(id)"].filter { !$0.contains("/") && $0 != "." && $0 != ".." }
        let legacy = rootURL.appending(path: "whisper-downloads/models/argmaxinc/whisperkit-coreml")
        let directories = [downloadDirectory(.speech(id))] + legacyNames.map { legacy.appending(path: $0) }
        return directories.first { folder in
            ["AudioEncoder", "MelSpectrogram", "TextDecoder"].allSatisfy {
                fileManager.fileExists(atPath: folder.appending(path: "\($0).mlmodelc/weights/weight.bin").path)
                    || fileManager.fileExists(atPath: folder.appending(path: "\($0).mlpackage/Manifest.json").path)
            } && availableWhisperTokenizer(in: folder, id: id) != nil
        }
    }

    private func availableWhisperTokenizer(in modelFolder: URL, id: String) -> URL? {
        let repository = ModelDownloadPlan.whisperTokenizerRepository(for: id)
        let legacy = HubApiWrapper.shared.localRepoLocation(.init(id: repository))
        let nested = HubApiWrapper(downloadBase: modelFolder).localRepoLocation(.init(id: repository))
        return [modelFolder.appending(path: "tokenizer"), modelFolder, nested, legacy].first { folder in
            ["tokenizer.json", "tokenizer_config.json"].allSatisfy {
                fileManager.fileExists(atPath: folder.appending(path: $0).path)
            }
        }
    }

    private func qwenRuntimePreflightFailure() -> String? {
        let executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        let executableDirectory = executableURL.deletingLastPathComponent()
        let candidatePaths = [
            executableDirectory.appendingPathComponent("default.metallib").path,
            executableDirectory.appendingPathComponent("mlx.metallib").path,
            executableDirectory.appendingPathComponent("Resources/default.metallib").path,
            executableDirectory.appendingPathComponent("Resources/mlx.metallib").path,
        ]

        if candidatePaths.contains(where: { fileManager.fileExists(atPath: $0) }) {
            return nil
        }

        return "MLX Metal shaders not found (mlx.metallib missing next to executable). Run scripts/run-dev.sh to auto-download them."
    }

    private func loadWhisperRuntime(modelFolder: URL, tokenizerFolder: URL) async throws -> WhisperRuntimeBox {
        // WhisperKit checks a nested hub directory before the explicit tokenizer folder.
        // Use only a folder where the preflight checks the same files that WhisperKit opens.
        guard !fileManager.fileExists(atPath: tokenizerFolder.appending(path: "models").path) else {
            throw AppFailure.modelDownloadFailed("The local tokenizer contains a nested cache. Review a replacement download.")
        }
        _ = try await AutoTokenizerWrapper.from(modelFolder: tokenizerFolder)
        let whisper = try await WhisperKit(
            WhisperKitConfig(
                modelFolder: modelFolder.path, tokenizerFolder: tokenizerFolder,
                logLevel: .debug, prewarm: true, load: true, download: false
            )
        )
        return WhisperRuntimeBox(value: whisper)
    }

    nonisolated private func transcribeText(
        whisperKit: WhisperKit,
        chunks: [AudioChunk],
        options: DecodingOptions,
        label: String
    ) async throws -> String {
        DiagnosticTrace.write(
            "Whisper attempt \(label) started. language=\(options.language ?? "auto") usePrefill=\(options.usePrefillPrompt) detectLanguage=\(options.detectLanguage) noSpeechThreshold=\(options.noSpeechThreshold.map(String.init(describing:)) ?? "nil")"
        )

        let decodedChunks = await whisperKit.transcribeWithOptions(
            audioArrays: chunks.map(\.audioSamples),
            decodeOptionsArray: Array(repeating: options, count: chunks.count)
        )
        // Surface a failed window instead of quietly returning a transcript with missing audio.
        let results = try decodedChunks.flatMap { try $0.get() }
        let merged = TranscriptionUtilities.mergeTranscriptionResults(results)
        let text = merged.text.collapsingWhitespace()
        let segmentCount = results.reduce(into: 0) { $0 += $1.segments.count }
        let firstSegment = results.first?.segments.first
        let firstSegmentSummary: String
        if let firstSegment {
            firstSegmentSummary = "firstSegmentText=\(firstSegment.text.collapsingWhitespace().prefix(80)) avgLogProb=\(firstSegment.avgLogprob) noSpeechProb=\(firstSegment.noSpeechProb)"
        } else {
            firstSegmentSummary = "no segments"
        }

        DiagnosticTrace.write(
            "Whisper attempt \(label) finished. windows=\(results.count) segments=\(segmentCount) mergedLength=\(text.count) language=\(merged.language) \(firstSegmentSummary)"
        )

        return text
    }
}
