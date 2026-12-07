import Foundation
import MLXLMCommon
@preconcurrency import WhisperBridge

private final class LiveAudioSampleStore: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var finished = false
    private var failure: AppFailure?

    func append(_ newSamples: [Float]) {
        lock.withLock {
            guard !finished else { return }
            samples.append(contentsOf: newSamples)
        }
    }

    func snapshot() -> (samples: [Float], finished: Bool) {
        lock.withLock { (samples, finished) }
    }

    func finish() {
        lock.withLock { finished = true }
    }

    func fail(_ error: AppFailure) -> Bool {
        lock.withLock {
            guard failure == nil else { return false }
            failure = error
            finished = true
            return true
        }
    }

    func checkFailure() throws {
        if let error = lock.withLock({ failure }) { throw error }
    }

    func trim(confirmedSeconds: Double, overlapSeconds: Double) -> Int {
        let trimmedSeconds = max(0, confirmedSeconds - overlapSeconds)
        return discardPrefix(Int(trimmedSeconds * LiveAudioCaptureSupport.targetSampleRate))
    }

    @discardableResult
    func discardPrefix(_ count: Int) -> Int {
        lock.withLock {
            let discarded = min(count, samples.count)
            samples.removeFirst(discarded)
            return discarded
        }
    }
}

actor RealtimeTranslationService: LiveTranslating {
    private enum SpeechEngine {
        case whisper(WhisperRuntimeBox)
        case gigaAM(GigaAMRecognizer)
    }

    private let modelManager: ModelManager
    private let makeCapture: @Sendable (AudioInputSource) -> LiveAudioCapturing
    private let recoveryDirectory: URL

    private var loopTask: Task<String?, Error>?
    private var sampleStore: LiveAudioSampleStore?
    private var capture: LiveAudioCapturing?
    private var isStarting = false
    private var captureGeneration = 0

    init(
        modelManager: ModelManager,
        recoveryDirectory: URL = StorageService.makeTranscriptRecoveryURL(),
        makeCapture: @escaping @Sendable (AudioInputSource) -> LiveAudioCapturing = { source in
            source == .microphone ? MicrophoneLiveCaptureService() : SystemAudioCaptureService()
        }
    ) {
        self.modelManager = modelManager
        self.recoveryDirectory = recoveryDirectory
        self.makeCapture = makeCapture
    }

    func start(
        configuration: LiveTranslationConfiguration,
        onAudioLevel: @escaping @Sendable (Float) -> Void,
        onTextModelProgress: @escaping @Sendable (ModelAvailability.State) -> Void,
        onUpdate: @escaping @MainActor @Sendable (LiveTranslationUpdate) -> Void,
        onCaptureFailure: @escaping @MainActor @Sendable (AppFailure, TranscriptArchive?) async -> Void
    ) async throws -> TranscriptArchive? {
        guard loopTask == nil, !isStarting else { throw AppFailure.alreadyBusy }
        isStarting = true
        defer { isStarting = false }
        let generation = captureGeneration

        var runtimeSettings = AppSettings.defaults
        runtimeSettings.whisperModelID = configuration.whisperModelID
        runtimeSettings.qwenModelID = configuration.qwenModelID
        runtimeSettings.qwenEnabled = configuration.needsTextModel

        let engine: SpeechEngine
        if let model = GigaAMModel(rawValue: configuration.whisperModelID) {
            engine = .gigaAM(try await modelManager.prepareGigaAM(model) { _ in })
        } else {
            engine = .whisper(try await modelManager.liveWhisperRuntime(settings: runtimeSettings) { _ in })
        }
        let qwen = configuration.needsTextModel
            ? try await modelManager.prepareQwen(settings: runtimeSettings, progress: onTextModelProgress)
            : nil
        if qwen != nil { onTextModelProgress(.ready) }

        guard captureGeneration == generation else { throw CancellationError() }
        let sampleStore = LiveAudioSampleStore()
        let archive = TranscriptArchive.create(in: recoveryDirectory)
        let reportFailure: @Sendable (AppFailure) -> Void = { error in
            // Record the failure before notifying the UI so a concurrent Stop cannot return partial text.
            guard sampleStore.fail(error) else { return }
            Task { await onCaptureFailure(error, archive) }
        }
        let capture = makeCapture(configuration.source)
        capture.onSamples = { sampleStore.append($0) }
        capture.onAudioLevel = onAudioLevel
        try await capture.start(onFailure: reportFailure)
        guard captureGeneration == generation else {
            try? await capture.stop()
            throw CancellationError()
        }
        self.sampleStore = sampleStore
        self.capture = capture
        loopTask = Task { [weak self] in
            try await self?.runLoop(
                configuration: configuration, sampleStore: sampleStore,
                engine: engine, qwenContainer: qwen, archive: archive,
                onTextModelProgress: onTextModelProgress, onUpdate: onUpdate, reportFailure: reportFailure
            )
        }
        return archive
    }

    func stop() async throws -> String? {
        captureGeneration += 1
        defer {
            capture = nil
            loopTask = nil
            sampleStore = nil
        }
        do {
            try await capture?.stop()
            try sampleStore?.checkFailure()
            sampleStore?.finish()
            let finalText = try await loopTask?.value
            try sampleStore?.checkFailure()
            return finalText
        } catch {
            loopTask?.cancel()
            _ = await loopTask?.result
            try sampleStore?.checkFailure()
            throw error
        }
    }

    private func runLoop(
        configuration: LiveTranslationConfiguration,
        sampleStore: LiveAudioSampleStore,
        engine: SpeechEngine,
        qwenContainer: ModelContainer?,
        archive: TranscriptArchive,
        onTextModelProgress: @Sendable (ModelAvailability.State) -> Void,
        onUpdate: @MainActor @Sendable (LiveTranslationUpdate) -> Void,
        reportFailure: @Sendable (AppFailure) -> Void
    ) async throws -> String? {
        var lastBufferSize = 0
        var lastConfirmedSegmentEndSeconds: Float = 0
        var confirmedText = ""
        var translation = LiveTranscriptTranslation()
        var lastUpdate: LiveTranslationUpdate?
        var consecutiveDecodeFailures = 0
        let translate: ((String) async throws -> String)? = qwenContainer.map { container in
            { source in
                try await translateText(
                    modelContainer: container, inputText: source, targetLanguage: configuration.targetLanguage
                ) { DiagnosticTrace.write($0) }
            }
        }

        func checkpoint(_ transcript: String) async throws {
            do {
                try archive.saveTranscript(transcript)
            } catch {
                await onUpdate(.init(transcriptText: transcript, translatedText: "", isFinal: false))
                throw error
            }
        }

        func publish(_ update: LiveTranslationUpdate) async throws {
            var update = update
            if configuration.needsTextModel {
                do {
                    try archive.saveOutput(update.translatedText)
                } catch {
                    update.isFinal = false
                    await onUpdate(update)
                    throw error
                }
            }
            await onUpdate(update)
        }

        while !Task.isCancelled {
            let (currentBuffer, finished) = sampleStore.snapshot()
            try sampleStore.checkFailure()
            do {
                let nextBufferSize = currentBuffer.count - lastBufferSize
                let nextBufferSeconds = Double(nextBufferSize) / LiveAudioCaptureSupport.targetSampleRate

                if finished && nextBufferSize <= 0 {
                    guard var final = lastUpdate else { return nil }
                    if final.translatedText.isEmpty, let translate {
                        final.translatedText = try await translation.update(
                            confirmedText: confirmedText, transcript: final.transcriptText, translate: translate
                        )
                    }
                    try sampleStore.checkFailure()
                    final.isFinal = true
                    try await publish(final)
                    return final.translatedText
                }
                guard finished || nextBufferSeconds >= configuration.updateInterval.secondsValue else {
                    try await Task.sleep(for: .milliseconds(120))
                    continue
                }

                lastBufferSize = currentBuffer.count

                var offset = 0
                let windowFrames = LiveAudioCaptureSupport.transcriptionWindowFrames
                while currentBuffer.count - offset >= windowFrames {
                    try Task.checkCancellation()
                    let length = currentBuffer.withUnsafeBufferPointer {
                        LiveAudioCaptureSupport.quietChunkBoundary(in: .init(rebasing: $0[offset...]), limit: windowFrames)
                    }
                    let end = offset + length
                    let window = Array(currentBuffer[offset..<end])
                    let text: String
                    switch engine {
                    case .gigaAM(let gigaAM):
                        text = try gigaAM.decode(window)
                    case .whisper(let whisper):
                        let result = try await transcribeCurrentBuffer(
                            whisper: whisper,
                            samples: window,
                            targetLanguage: configuration.targetLanguage,
                            lastConfirmedSegmentEndSeconds: lastConfirmedSegmentEndSeconds
                        )
                        text = result.segments
                            .filter { $0.end > lastConfirmedSegmentEndSeconds }
                            .map(\.text).joined(separator: " ").collapsingWhitespace()
                    }
                    if !text.isEmpty {
                        if !confirmedText.isEmpty { confirmedText += " " }
                        confirmedText += text
                        try await checkpoint(confirmedText)
                    }
                    sampleStore.discardPrefix(length)
                    lastBufferSize -= length
                    lastConfirmedSegmentEndSeconds = 0
                    offset = end
                }

                let remainingAudio = Array(currentBuffer[offset...])
                let transcriptText: String
                if remainingAudio.isEmpty {
                    transcriptText = confirmedText
                } else {
                    switch engine {
                    case .gigaAM(let gigaAM):
                        let draft = try gigaAM.decode(remainingAudio)
                        transcriptText = "\(confirmedText) \(draft)".collapsingWhitespace()
                    case .whisper(let whisper):
                        let transcription = try await transcribeCurrentBuffer(
                            whisper: whisper,
                            samples: remainingAudio,
                            targetLanguage: configuration.targetLanguage,
                            lastConfirmedSegmentEndSeconds: lastConfirmedSegmentEndSeconds
                        )
                        (confirmedText, lastConfirmedSegmentEndSeconds, transcriptText) = mergeTranscript(
                            segments: transcription.segments,
                            currentConfirmedText: confirmedText,
                            currentConfirmedSeconds: lastConfirmedSegmentEndSeconds
                        )
                        let decodedSeconds = Float(remainingAudio.count) / Float(LiveAudioCaptureSupport.targetSampleRate)
                        lastConfirmedSegmentEndSeconds = min(lastConfirmedSegmentEndSeconds, decodedSeconds)
                    }
                }

                let trimmedSampleCount = sampleStore.trim(
                    confirmedSeconds: Double(lastConfirmedSegmentEndSeconds),
                    overlapSeconds: 1
                )
                consecutiveDecodeFailures = 0
                if trimmedSampleCount > 0 {
                    let trimmedSeconds = Float(trimmedSampleCount) / Float(LiveAudioCaptureSupport.targetSampleRate)
                    lastBufferSize = max(0, lastBufferSize - trimmedSampleCount)
                    lastConfirmedSegmentEndSeconds = max(0, lastConfirmedSegmentEndSeconds - trimmedSeconds)
                }

                guard !transcriptText.isEmpty else {
                    if finished { return nil }
                    try await Task.sleep(for: .milliseconds(120))
                    continue
                }

                try await checkpoint(transcriptText)

                var translatedText = transcriptText
                var translationError: Error?
                if let translate {
                    await onUpdate(.init(transcriptText: transcriptText, translatedText: "", isFinal: false))
                    do {
                        translatedText = try await translation.update(
                            confirmedText: confirmedText, transcript: transcriptText, translate: translate
                        )
                        if lastUpdate?.translatedText.isEmpty == true { onTextModelProgress(.ready) }
                    } catch {
                        try Task.checkCancellation()
                        DiagnosticTrace.write("Live text translation failed: \(error.localizedDescription)")
                        onTextModelProgress(.failed(error.localizedDescription))
                        translatedText = ""
                        translationError = error
                    }
                }

                try Task.checkCancellation()
                try sampleStore.checkFailure()
                let update = LiveTranslationUpdate(
                    transcriptText: transcriptText,
                    translatedText: translatedText,
                    isFinal: finished && translationError == nil
                )
                lastUpdate = update
                try await publish(update)
                if finished {
                    if let translationError { throw translationError }
                    return translatedText
                }
            } catch {
                if let error = error as? AppFailure, case .transcriptSaveFailed = error {
                    reportFailure(error)
                    throw error
                }
                try sampleStore.checkFailure()
                DiagnosticTrace.write("Realtime translation loop error: \(error.localizedDescription)")
                if finished { throw error }
                consecutiveDecodeFailures += 1
                if consecutiveDecodeFailures >= 3 {
                    let failure = AppFailure.transcriptionFailed(error.localizedDescription)
                    reportFailure(failure)
                    throw failure
                }
                lastBufferSize = 0
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        throw CancellationError()
    }

    private func transcribeCurrentBuffer(
        whisper: WhisperRuntimeBox,
        samples: [Float],
        targetLanguage: TranslationTargetLanguage,
        lastConfirmedSegmentEndSeconds: Float
    ) async throws -> TranscriptionResult {
        var options = DecodingOptions(
            task: targetLanguage.usesWhisperNativeTranslation ? .translate : .transcribe,
            language: nil,
            temperature: 0,
            temperatureFallbackCount: 2,
            usePrefillPrompt: true,
            detectLanguage: true,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            wordTimestamps: true,
            windowClipTime: 0,
            concurrentWorkerCount: 4
        )
        options.clipTimestamps = [lastConfirmedSegmentEndSeconds]

        let results = try await whisper.value.transcribe(audioArray: samples, decodeOptions: options)
        return TranscriptionUtilities.mergeTranscriptionResults(results)
    }

    private func mergeTranscript(
        segments: [TranscriptionSegment],
        currentConfirmedText: String,
        currentConfirmedSeconds: Float
    ) -> (confirmedText: String, confirmedSeconds: Float, transcript: String) {
        let completed = segments.dropLast(2).filter { $0.end > currentConfirmedSeconds }
        let addedText = completed.map(\.text).joined(separator: " ")
        let confirmedText = "\(currentConfirmedText) \(addedText)".collapsingWhitespace()
        let draftText = segments.suffix(2).map(\.text).joined(separator: " ")
        let transcript = "\(confirmedText) \(draftText)".collapsingWhitespace()
        return (confirmedText, completed.last?.end ?? currentConfirmedSeconds, transcript)
    }
}
