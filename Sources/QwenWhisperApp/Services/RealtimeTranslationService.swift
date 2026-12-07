import Foundation
import MLXLMCommon
@preconcurrency import WhisperBridge

private final class LiveAudioSampleStore: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var finished = false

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
    private let modelManager: ModelManager
    private let microphoneCapture = MicrophoneLiveCaptureService()
    private let systemAudioCapture = SystemAudioCaptureService()

    private var loopTask: Task<Void, Never>?
    private var sampleStore: LiveAudioSampleStore?
    private var activeSource: AudioInputSource?
    private var isStarting = false
    private var captureGeneration = 0

    init(modelManager: ModelManager) {
        self.modelManager = modelManager
    }

    func start(
        configuration: LiveTranslationConfiguration,
        onAudioLevel: @escaping @Sendable (Float) -> Void,
        onTextModelProgress: @escaping @Sendable (ModelAvailability.State) -> Void,
        onUpdate: @escaping @MainActor @Sendable (LiveTranslationUpdate) -> Void
    ) async throws {
        guard loopTask == nil, !isStarting else {
            throw AppFailure.alreadyBusy
        }
        isStarting = true
        defer { isStarting = false }
        let generation = captureGeneration

        var runtimeSettings = AppSettings.defaults
        runtimeSettings.whisperModelID = configuration.whisperModelID
        runtimeSettings.qwenModelID = configuration.qwenModelID
        runtimeSettings.qwenEnabled = true

        let whisper: WhisperRuntimeBox?
        let gigaAM: GigaAMRecognizer?
        if let model = GigaAMModel(rawValue: configuration.whisperModelID) {
            gigaAM = try await modelManager.prepareGigaAM(model) { _ in }
            whisper = nil
        } else {
            whisper = try await modelManager.liveWhisperRuntime(settings: runtimeSettings) { _ in }
            gigaAM = nil
        }
        let qwen = configuration.usesWhisperNativeTranslation
            ? nil
            : try await modelManager.prepareQwen(settings: runtimeSettings, progress: onTextModelProgress)
        if qwen != nil { onTextModelProgress(.ready) }

        guard captureGeneration == generation else { throw CancellationError() }
        let sampleStore = LiveAudioSampleStore()
        self.sampleStore = sampleStore
        activeSource = configuration.source

        do {
            switch configuration.source {
            case .microphone:
                microphoneCapture.onSamples = { sampleStore.append($0) }
                microphoneCapture.onAudioLevel = onAudioLevel
                try microphoneCapture.start()
            case .systemAudio:
                systemAudioCapture.onSamples = { sampleStore.append($0) }
                systemAudioCapture.onAudioLevel = onAudioLevel
                try await systemAudioCapture.start()
                if captureGeneration != generation {
                    await systemAudioCapture.stop()
                    throw CancellationError()
                }
            }
        } catch {
            await stop()
            throw error
        }

        loopTask = Task { [weak self] in
            await self?.runLoop(
                configuration: configuration, sampleStore: sampleStore,
                whisper: whisper, gigaAM: gigaAM, qwenContainer: qwen,
                onTextModelProgress: onTextModelProgress, onUpdate: onUpdate
            )
        }
    }

    func stop() async {
        captureGeneration += 1

        switch activeSource {
        case .microphone:
            microphoneCapture.stop()
        case .systemAudio:
            await systemAudioCapture.stop()
        case nil:
            break
        }

        microphoneCapture.onSamples = nil
        microphoneCapture.onAudioLevel = nil
        systemAudioCapture.onSamples = nil
        systemAudioCapture.onAudioLevel = nil
        activeSource = nil
        sampleStore?.finish()
        await loopTask?.value
        loopTask = nil
        sampleStore = nil
    }

    private func runLoop(
        configuration: LiveTranslationConfiguration,
        sampleStore: LiveAudioSampleStore,
        whisper: WhisperRuntimeBox?,
        gigaAM: GigaAMRecognizer?,
        qwenContainer: ModelContainer?,
        onTextModelProgress: @Sendable (ModelAvailability.State) -> Void,
        onUpdate: @MainActor @Sendable (LiveTranslationUpdate) -> Void
    ) async {
        guard whisper != nil || gigaAM != nil else {
            DiagnosticTrace.write("RealtimeTranslationService missing prepared speech recognizer.")
            return
        }

        var lastBufferSize = 0
        var lastConfirmedSegmentEndSeconds: Float = 0
        var confirmedText = ""
        var translation = LiveTranscriptTranslation()
        var latestTranslatedText = ""
        var lastUpdate: LiveTranslationUpdate?
        var translationFailed = false

        while !Task.isCancelled {
            let (currentBuffer, finished) = sampleStore.snapshot()
            do {
                let nextBufferSize = currentBuffer.count - lastBufferSize
                let nextBufferSeconds = Double(nextBufferSize) / LiveAudioCaptureSupport.targetSampleRate

                if finished && nextBufferSize <= 0 {
                    if var lastUpdate {
                        lastUpdate.isFinal = true
                        await onUpdate(lastUpdate)
                    }
                    return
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
                    var text = ""
                    if let gigaAM {
                        text = try gigaAM.decode(window)
                    } else if let whisper {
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
                } else if let gigaAM {
                    let draft = try gigaAM.decode(remainingAudio)
                    transcriptText = "\(confirmedText) \(draft)".collapsingWhitespace()
                } else if let whisper {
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
                } else {
                    return
                }

                let trimmedSampleCount = sampleStore.trim(
                    confirmedSeconds: Double(lastConfirmedSegmentEndSeconds),
                    overlapSeconds: 1
                )
                if trimmedSampleCount > 0 {
                    let trimmedSeconds = Float(trimmedSampleCount) / Float(LiveAudioCaptureSupport.targetSampleRate)
                    lastBufferSize = max(0, lastBufferSize - trimmedSampleCount)
                    lastConfirmedSegmentEndSeconds = max(0, lastConfirmedSegmentEndSeconds - trimmedSeconds)
                }

                guard !transcriptText.isEmpty else {
                    if finished { return }
                    try await Task.sleep(for: .milliseconds(120))
                    continue
                }

                if configuration.usesWhisperNativeTranslation {
                    latestTranslatedText = transcriptText
                } else if let qwenContainer {
                    do {
                        latestTranslatedText = try await translation.update(confirmedText: confirmedText, transcript: transcriptText) { source in
                            let result = try await translateText(
                                modelContainer: qwenContainer,
                                inputText: source,
                                targetLanguage: configuration.targetLanguage
                            ) { message in
                                DiagnosticTrace.write(message)
                            }
                            return result.rewrittenText
                        }
                        if translationFailed { onTextModelProgress(.ready) }
                        translationFailed = false
                    } catch {
                        try Task.checkCancellation()
                        DiagnosticTrace.write("Live text translation failed: \(error.localizedDescription)")
                        onTextModelProgress(.failed(error.localizedDescription))
                        translationFailed = true
                    }
                }

                try Task.checkCancellation()
                let update = LiveTranslationUpdate(
                    transcriptText: transcriptText,
                    translatedText: latestTranslatedText,
                    isFinal: finished
                )
                lastUpdate = update
                await onUpdate(update)
                if finished { return }
            } catch {
                DiagnosticTrace.write("Realtime translation loop error: \(error.localizedDescription)")
                if finished { return }
                lastBufferSize = 0
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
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
        var confirmedText = currentConfirmedText
        var confirmedSeconds = currentConfirmedSeconds

        if segments.count > 2 {
            let confirmedSegments = Array(segments.prefix(segments.count - 2))
            let appendable = confirmedSegments.filter { $0.end > currentConfirmedSeconds }
            if let lastSegment = appendable.last {
                let appendedText = appendable
                    .map(\.text)
                    .joined(separator: " ")
                    .collapsingWhitespace()
                if !appendedText.isEmpty {
                    confirmedText = [confirmedText, appendedText]
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                        .collapsingWhitespace()
                }
                confirmedSeconds = lastSegment.end
            }
            let draftText = segments
                .suffix(2)
                .map(\.text)
                .joined(separator: " ")
                .collapsingWhitespace()
            let transcript = [confirmedText, draftText]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
                .collapsingWhitespace()
            return (confirmedText, confirmedSeconds, transcript)
        }

        let draftText = segments
            .map(\.text)
            .joined(separator: " ")
            .collapsingWhitespace()
        let transcript = [confirmedText, draftText]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .collapsingWhitespace()
        return (confirmedText, confirmedSeconds, transcript)
    }
}
