import Foundation

struct LiveTranslationConfiguration: Sendable, Equatable {
    var source: AudioInputSource
    var targetLanguage: TranslationTargetLanguage
    var whisperModelID: String
    var qwenModelID: String
    var updateInterval: Duration

    var usesWhisperNativeTranslation: Bool {
        GigaAMModel(rawValue: whisperModelID) == nil && targetLanguage.usesWhisperNativeTranslation
    }

    var needsTextModel: Bool { targetLanguage != .original && !usesWhisperNativeTranslation }

    var speechModelTitle: String { ModelCatalog.speechModelTitle(whisperModelID) }

    var translationEngineTitle: String {
        needsTextModel ? ModelCatalog.textModelTitle(qwenModelID) : speechModelTitle
    }

    var translationDescription: String {
        if targetLanguage == .original {
            return "\(speechModelTitle) shows live text in the original language."
        }
        if usesWhisperNativeTranslation {
            return "\(speechModelTitle) translates speech directly into \(targetLanguage.title)."
        }
        return "\(speechModelTitle) transcribes the audio. \(translationEngineTitle) translates the text into \(targetLanguage.title)."
    }
}

struct LiveTranslationUpdate: Sendable, Equatable {
    var transcriptText: String
    var translatedText: String
    var isFinal: Bool
}

protocol SpeechRecognizer: Sendable {
    func transcribe(audioURL: URL) async throws -> TranscriptionResultPayload
    func transcribePreview(samples: [Float]) async throws -> String
}

protocol TextRewriter: Sendable {
    func rewrite(inputText: String, locale: Locale, mode: RewriteMode) async throws -> RewriteResultPayload
    /// Rewrite using an explicit system prompt (for testing presets in settings).
    func rewriteWithPrompt(inputText: String, systemPrompt: String) async throws -> RewriteResultPayload
}

protocol TextInjector: Sendable {
    func insert(text: String) throws -> InsertResult
}

@MainActor
protocol AudioCapturing: AnyObject {
    var isMicrophoneAvailable: Bool { get }
    var onAudioLevel: ((Float) -> Void)? { get set }
    var onSamples: (@Sendable ([Float]) -> Void)? { get set }
    var activeTranscriptArchive: TranscriptArchive? { get }
    func startRecording(
        maxDuration: Duration,
        onMaxDurationReached: @escaping @Sendable () -> Void,
        onFailure: @escaping @Sendable (AppFailure) -> Void
    ) throws
    func stopRecording() throws -> AudioCaptureService.Recording
    func cancelRecording()
}

protocol PermissionManaging: AnyObject, Sendable {
    func ensureMicrophoneAccess() async -> Bool
    func isScreenCaptureAuthorized() -> Bool
    func requestScreenCaptureAccess() async -> Bool
    func isAccessibilityTrusted(prompt: Bool) -> Bool
}

protocol HotkeyMonitoring: AnyObject {
    var onPress: (() -> Void)? { get set }
    var onRelease: (() -> Void)? { get set }
    func register(_ descriptor: HotkeyDescriptor) throws
    func unregister()
}

protocol LaunchAtLoginManaging: AnyObject {
    func setEnabled(_ enabled: Bool) throws
}

protocol ModelRuntimeManaging: Sendable {
    func resetAll() async throws
    func cachedAvailability(settings: AppSettings) async -> ModelAvailability
    func ensureModelsAvailable(settings: AppSettings, needsTextModel: Bool) async throws
    func installDownload(_ plan: ModelDownloadPlan, progress: @escaping @Sendable (ModelAvailability.State) -> Void) async throws
    func removeGigaAM(_ model: GigaAMModel) async throws
    /// Eagerly loads the Whisper model into memory if it is already downloaded.
    /// No-op if the model is not cached. Safe to call concurrently.
    func preloadWhisperIfCached(settings: AppSettings, progress: @escaping @Sendable (ModelAvailability.State) -> Void) async
    /// Eagerly loads the Qwen model into memory if it is already downloaded and Metal shaders are present.
    /// No-op otherwise. Safe to call concurrently.
    func preloadQwenIfCached(settings: AppSettings, progress: @escaping @Sendable (ModelAvailability.State) -> Void) async

}

/// A live audio feed delivering 16 kHz mono samples (microphone, system audio, or a file in tests).
protocol LiveAudioCapturing: AnyObject, Sendable {
    var onAudioLevel: (@Sendable (Float) -> Void)? { get set }
    var onSamples: (@Sendable ([Float]) -> Void)? { get set }
    func start(onFailure: @escaping @Sendable (AppFailure) -> Void) async throws
    func stop() async throws
}

protocol LiveTranslating: Sendable {
    func start(
        configuration: LiveTranslationConfiguration,
        onAudioLevel: @escaping @Sendable (Float) -> Void,
        onTextModelProgress: @escaping @Sendable (ModelAvailability.State) -> Void,
        onUpdate: @escaping @MainActor @Sendable (LiveTranslationUpdate) -> Void,
        onCaptureFailure: @escaping @MainActor @Sendable (AppFailure, TranscriptArchive?) async -> Void
    ) async throws -> TranscriptArchive?

    func stop() async throws -> String?
}
