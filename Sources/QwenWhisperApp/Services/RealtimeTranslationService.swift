import Foundation
import MLXLMCommon
@preconcurrency import WhisperBridge

private actor LiveAudioSampleStore {
    private var samples: [Float] = []

    func append(_ newSamples: [Float]) {
        samples.append(contentsOf: newSamples)
    }

    func snapshot() -> [Float] {
        samples
    }

    func trim(confirmedSeconds: Double, overlapSeconds: Double) -> Int {
        let trimmedSeconds = max(0, confirmedSeconds - overlapSeconds)
        let trimmedSampleCount = min(samples.count, Int(trimmedSeconds * LiveAudioCaptureSupport.targetSampleRate))
        guard trimmedSampleCount > 0 else { return 0 }
        samples.removeFirst(trimmedSampleCount)
        return trimmedSampleCount
    }

    func discardPrefix(_ count: Int) {
        samples.removeFirst(min(count, samples.count))
    }
}

actor RealtimeTranslationService: LiveTranslating {
    private let modelManager: ModelManager
    private let microphoneCapture = MicrophoneLiveCaptureService()
    private let systemAudioCapture = SystemAudioCaptureService()

    private var loopTask: Task<Void, Never>?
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
        onUpdate: @escaping @Sendable (LiveTranslationUpdate) -> Void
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
        activeSource = configuration.source

        do {
            switch configuration.source {
            case .microphone:
                microphoneCapture.onSamples = { samples in Task { await sampleStore.append(samples) } }
                microphoneCapture.onAudioLevel = onAudioLevel
                try microphoneCapture.start()
            case .systemAudio:
                systemAudioCapture.onSamples = { samples in Task { await sampleStore.append(samples) } }
                systemAudioCapture.onAudioLevel = onAudioLevel
                try await systemAudioCapture.start()
                if captureGeneration != generation {
                    systemAudioCapture.stop()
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
                whisper: whisper, gigaAM: gigaAM, qwenContainer: qwen, onUpdate: onUpdate
            )
        }
    }

    func stop() async {
        captureGeneration += 1
        loopTask?.cancel()
        loopTask = nil

        switch activeSource {
        case .microphone:
            microphoneCapture.stop()
        case .systemAudio:
            systemAudioCapture.stop()
        case nil:
            break
        }

        microphoneCapture.onSamples = nil
        microphoneCapture.onAudioLevel = nil
        systemAudioCapture.onSamples = nil
        systemAudioCapture.onAudioLevel = nil
        activeSource = nil
    }

    private func runLoop(
        configuration: LiveTranslationConfiguration,
        sampleStore: LiveAudioSampleStore,
        whisper: WhisperRuntimeBox?,
        gigaAM: GigaAMRecognizer?,
        qwenContainer: ModelContainer?,
        onUpdate: @escaping @Sendable (LiveTranslationUpdate) -> Void
    ) async {
        guard whisper != nil || gigaAM != nil else {
            DiagnosticTrace.write("RealtimeTranslationService missing prepared speech recognizer.")
            return
        }

        var lastBufferSize = 0
        var lastConfirmedSegmentEndSeconds: Float = 0
        var confirmedText = ""
        var lastPublishedTranscript = ""
        var latestTranslatedText = ""

        while !Task.isCancelled {
            do {
                let currentBuffer = await sampleStore.snapshot()
                let nextBufferSize = currentBuffer.count - lastBufferSize
                let nextBufferSeconds = Double(nextBufferSize) / LiveAudioCaptureSupport.targetSampleRate

                guard nextBufferSeconds >= configuration.updateInterval.secondsValue else {
                    try await Task.sleep(for: .milliseconds(120))
                    continue
                }

                lastBufferSize = currentBuffer.count

                let transcriptText: String
                if let gigaAM {
                    var offset = 0
                    var parts = [confirmedText]
                    while currentBuffer.count - offset >= GigaAMRecognizer.chunkSize {
                        try Task.checkCancellation()
                        let length = currentBuffer.withUnsafeBufferPointer {
                            LiveAudioCaptureSupport.quietChunkBoundary(in: .init(rebasing: $0[offset...]), limit: GigaAMRecognizer.chunkSize)
                        }
                        let end = offset + length
                        let text = try gigaAM.decode(Array(currentBuffer[offset..<end]))
                        parts.append(text)
                        offset = end
                    }
                    if offset > 0 {
                        confirmedText = parts.joined(separator: " ").collapsingWhitespace()
                        await sampleStore.discardPrefix(offset)
                        lastBufferSize -= offset
                    }
                    let draft = try gigaAM.decode(Array(currentBuffer[offset...]))
                    transcriptText = "\(confirmedText) \(draft)".collapsingWhitespace()
                } else if let whisper {
                    let transcription = try await transcribeCurrentBuffer(
                        whisper: whisper,
                        samples: currentBuffer,
                        targetLanguage: configuration.targetLanguage,
                        lastConfirmedSegmentEndSeconds: lastConfirmedSegmentEndSeconds
                    )
                    (confirmedText, lastConfirmedSegmentEndSeconds, transcriptText) = mergeTranscript(
                        segments: transcription.segments,
                        currentConfirmedText: confirmedText,
                        currentConfirmedSeconds: lastConfirmedSegmentEndSeconds
                    )
                } else {
                    return
                }

                guard !transcriptText.isEmpty else {
                    try await Task.sleep(for: .milliseconds(120))
                    continue
                }

                if configuration.usesWhisperNativeTranslation {
                    latestTranslatedText = transcriptText
                } else if transcriptText != lastPublishedTranscript, let qwenContainer {
                    let translation = try await translateText(
                        modelContainer: qwenContainer,
                        inputText: transcriptText,
                        targetLanguage: configuration.targetLanguage
                    ) { message in
                        DiagnosticTrace.write(message)
                    }
                    latestTranslatedText = translation.rewrittenText
                }

                lastPublishedTranscript = transcriptText
                try Task.checkCancellation()
                onUpdate(.init(
                    transcriptText: transcriptText,
                    translatedText: latestTranslatedText.isEmpty ? transcriptText : latestTranslatedText,
                    isFinal: false
                ))

                let trimmedSampleCount = await sampleStore.trim(
                    confirmedSeconds: Double(lastConfirmedSegmentEndSeconds),
                    overlapSeconds: 1
                )
                if trimmedSampleCount > 0 {
                    let trimmedSeconds = Float(trimmedSampleCount) / Float(LiveAudioCaptureSupport.targetSampleRate)
                    lastBufferSize = max(0, lastBufferSize - trimmedSampleCount)
                    lastConfirmedSegmentEndSeconds = max(0, lastConfirmedSegmentEndSeconds - trimmedSeconds)
                }
            } catch {
                DiagnosticTrace.write("Realtime translation loop error: \(error.localizedDescription)")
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
