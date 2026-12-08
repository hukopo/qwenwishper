import AVFoundation
import Foundation
import Testing
@testable import QwenWhisperApp

@Test
func weightIndexRequiresDownloadedWeightFiles() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let index = directory.appending(path: ModelWeightIndex.filename)
    let shard = "model-00001-of-00001.safetensors"
    try JSONSerialization.data(withJSONObject: ["weight_map": ["tensor": shard]]).write(to: index)
    #expect(ModelWeightIndex.isValid(in: directory, files: [shard]))
    #expect(!ModelWeightIndex.isValid(in: directory, files: ["config.json"]))
    try JSONSerialization.data(withJSONObject: ["weight_map": ["tensor": "config.json"]]).write(to: index)
    #expect(!ModelWeightIndex.isValid(in: directory, files: ["config.json", shard]))
}

@Test
func streamingAudioBuffersFormOneCompleteRecording() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try DictationAudioWriter(url: url)
    let downsampler = LivePCMDownsampler()
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
    buffer.frameLength = 4_800
    let samples = try #require(buffer.floatChannelData?.pointee)
    samples.initialize(repeating: 0.1, count: Int(buffer.frameLength))

    var convertedFrames = 0
    for _ in 0..<10 {
        let converted = downsampler.convert(buffer)
        #expect(!converted.isEmpty)
        writer.append(converted)
        convertedFrames += converted.count
    }
    let tail = downsampler.finish()
    writer.append(tail)
    convertedFrames += tail.count

    let recording = try writer.finish()
    let file = try AVAudioFile(forReading: recording.url)
    #expect(file.fileFormat.sampleRate == 16_000)
    #expect(file.fileFormat.channelCount == 1)
    #expect(file.length == Int64(convertedFrames))
    #expect(abs(recording.durationSeconds - 1) < 0.015)
}

@Test
func liveDictationKeepsUpdatingAfterTenMinutesAndARecoverableDecodeError() async throws {
    let preview = DictationPreviewBuffer()
    let window = Int(12 * LiveAudioCaptureSupport.targetSampleRate)
    for index in 1...50 {
        preview.append(Array(repeating: Float(index) / 100, count: window))
    }
    preview.append(Array(repeating: 0.51, count: Int(LiveAudioCaptureSupport.targetSampleRate)))

    let (updates, continuation) = AsyncStream.makeStream(of: String.self)
    let task = Task {
        defer { continuation.finish() }
        try await preview.run(recognizer: PreviewWindowRecognizer()) { text in
            continuation.yield(text)
        }
    }
    let timeout = Task {
        try await Task.sleep(for: .seconds(8))
        continuation.finish()
    }
    defer {
        task.cancel()
        timeout.cancel()
    }

    var lastUpdate = ""
    for await text in updates {
        lastUpdate = text
        if text.hasSuffix("окно-51") { break }
    }

    let expected = (1...51).filter { $0 != 15 }.map { "окно-\($0)" }.joined(separator: " ")
    #expect(lastUpdate == expected)
}

private struct PreviewWindowRecognizer: SpeechRecognizer {
    func transcribePreview(samples: [Float]) async throws -> String {
        let index = Int(((samples.first ?? 0) * 100).rounded())
        if index == 15 { throw AppFailure.transcriptionFailed("Temporary preview failure.") }
        return "окно-\(index)"
    }

    func transcribe(audioURL: URL) async throws -> TranscriptionResultPayload {
        throw AppFailure.transcriptionFailed("File decoding is unused by this preview test.")
    }
}

@Test
func gigaAMDownloadReviewListsTheExactTransferSize() async throws {
    let plan = try await ModelDownloadPlan.review(.speech(GigaAMModel.v4.rawValue))
    #expect(plan.totalBytes == 487_692_748)
    #expect(plan.files.count == 2)
}

@Test
func missingGigaAMWeightsRequireAnExplicitDownload() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let manager = ModelManager(rootURL: root)
    var settings = AppSettings.defaults
    settings.whisperModelID = GigaAMModel.v4.rawValue
    await #expect(throws: AppFailure.modelNotDownloaded(GigaAMModel.v4.preset.title)) {
        try await manager.ensureModelsAvailable(settings: settings, needsTextModel: false)
    }
    await #expect(throws: AppFailure.modelNotDownloaded(GigaAMModel.v4.preset.title)) {
        try await manager.prepareGigaAM(.v4) { _ in }
    }
    #expect(!FileManager.default.fileExists(atPath: root.path))
}

@Test
func gigaAMModelsAppearAlongsideExistingWhisperPresets() {
    let presets = ModelCatalog.speechPresets.map(\.modelID)
    #expect(presets.contains(ModelCatalog.defaultWhisperModelID))
    #expect(presets.contains(GigaAMModel.v3.rawValue))
    #expect(presets.contains(GigaAMModel.v4.rawValue))
}

@Test(arguments: GigaAMModel.allCases)
func gigaAMUsesQwenOnlyWhenTranslationIsRequested(_ model: GigaAMModel) {
    for language in TranslationTargetLanguage.allCases {
        let configuration = LiveTranslationConfiguration(
            source: .microphone, targetLanguage: language, whisperModelID: model.rawValue,
            qwenModelID: ModelCatalog.defaultQwenModelID, updateInterval: .seconds(1)
        )
        #expect(!configuration.usesWhisperNativeTranslation)
        #expect(configuration.translationDescription.contains(model.preset.title))
        #expect(configuration.needsTextModel == (language != .original))
        #expect(configuration.translationDescription.contains("Qwen") == (language != .original))
        if language != .original { #expect(configuration.translationDescription.contains(language.title)) }
    }
}

@Test
func removingOneGigaAMDownloadPreservesTheOtherModel() async throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fileManager.removeItem(at: root) }

    for model in GigaAMModel.allCases {
        let directory = root.appending(path: "gigaam").appending(path: model.rawValue)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        for asset in model.assets {
            let url = directory.appending(path: asset.filename)
            try Data().write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(asset.installedSize))
            try handle.close()
        }
    }

    let manager = ModelManager(rootURL: root)
    var settings = AppSettings.defaults
    settings.whisperModelID = GigaAMModel.v3.rawValue
    let initial = await manager.cachedAvailability(settings: settings)
    #expect(initial.downloadedGigaAM == [.v3, .v4])
    #expect(initial.whisper == .ready)

    try await manager.removeGigaAM(.v3)
    let remaining = await manager.cachedAvailability(settings: settings)
    #expect(remaining.downloadedGigaAM == [.v4])
    #expect(remaining.whisper == .idle)
}

@Test
func sanitizeRemovesCodeFencesAndWhitespace() {
    let output = """
    ```text
    Привет,   мир.
    ```
    """

    #expect(RewritePromptBuilder.sanitizeModelOutput(output) == "Привет, мир.")
}

@Test
func russianSystemPromptPreservesMeaningConstraint() {
    let prompt = RewritePromptBuilder.systemPrompt(mode: .aggressive, locale: Locale(identifier: "ru_RU"))
    #expect(prompt.contains("Сохраняй исходный смысл"))
    #expect(prompt.contains("Не добавляй новые факты"))
}

@Test
func fallbackSystemPromptPreservesMeaningConstraint() {
    let prompt = RewritePromptBuilder.systemPrompt(mode: .aggressive, locale: Locale(identifier: "en_US"))
    #expect(prompt.contains("Preserve meaning"))
    #expect(prompt.contains("Do not summarize"))
}

@Test
func settingsStoreReturnsDefaultsWhenEmpty() {
    let defaults = UserDefaults(suiteName: #function)!
    defaults.removePersistentDomain(forName: #function)
    let store = SettingsStore(defaults: defaults)

    #expect(store.load() == .defaults)
    #expect(store.load().maxRecordingSeconds == 900)
    #expect(store.load().liveDictationPreviewEnabled)
}

@Test(arguments: [120, 180, 600])
func legacyRecordingLimitMigratesOnlyTheOldDefault(_ seconds: Int) throws {
    var settings = AppSettings.defaults
    settings.maxRecordingSeconds = seconds
    let encoded = try JSONEncoder().encode(settings)
    var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy.removeValue(forKey: "recordingLimitVersion")
    let migrated = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: legacy))

    #expect(migrated.maxRecordingSeconds == (seconds == 120 ? 900 : seconds))
    #expect(try JSONDecoder().decode(AppSettings.self, from: encoded).maxRecordingSeconds == seconds)
}

@Test
func transcriptBlocksPreserveEveryCharacterOfLongSpeech() {
    let sentence = "Первая фраза остаётся целой. "
    let longWord = String(repeating: "ж", count: 1_500)
    let source = String(repeating: sentence, count: 110) + longWord + "\nКонец диктовки 👩🏽‍💻."
    let blocks = TranscriptBlocks.split(source[...])

    #expect(blocks.joined() == source)
    #expect(blocks.allSatisfy { !$0.isEmpty && $0.count <= TranscriptBlocks.maxCharacters })
    #expect(blocks.first?.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(".") == true)
}

@Test
func liveTranslationKeepsEarlierTextWithoutTranslatingItAgain() async throws {
    let sentence = "Говорю дальше и сохраняю предыдущие фразы. "
    var translation = LiveTranscriptTranslation()
    var confirmed = ""
    var translatedSources: [String] = []
    var previous = ""

    for minute in 1...10 {
        confirmed += String(repeating: sentence, count: 24)
        let tail = "Контрольная метка минуты \(minute)."
        let result = try await translation.update(confirmedText: confirmed, transcript: confirmed + tail) {
            translatedSources.append($0)
            return $0
        }
        #expect(result.hasSuffix(tail))
        #expect(result.hasPrefix(previous))
        previous = confirmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    #expect(translatedSources.allSatisfy { $0.count <= TranscriptBlocks.maxCharacters })
    #expect(translatedSources.reduce(0) { $0 + $1.count } < confirmed.count * 3)
}

@Test
func settingsStoreRoundTripsSettings() throws {
    let defaults = UserDefaults(suiteName: #function)!
    defaults.removePersistentDomain(forName: #function)
    let store = SettingsStore(defaults: defaults)

    var settings = AppSettings.defaults
    settings.pasteDelayMs = 240
    settings.hotkey = HotkeyDescriptor.Preset.controlOptionSpace.descriptor
    settings.liveDictationPreviewEnabled = false

    try store.save(settings)

    #expect(store.load() == settings)
}

@Test
func olderSettingsEnableLiveDictationPreview() throws {
    let encoded = try JSONEncoder().encode(AppSettings.defaults)
    var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy.removeValue(forKey: "liveDictationPreviewEnabled")
    let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
    #expect(decoded.liveDictationPreviewEnabled)
}

@Test
func readableNameMatchesKeyboardShortcutDescription() {
    let descriptor = HotkeyDescriptor.Preset.commandShiftSpace.descriptor
    #expect(descriptor.readableName == descriptor.keyboardShortcut.description)
}

@Test
func settingsStoreMigratesLegacyPromptIntoEditorPreset() throws {
    let defaults = UserDefaults(suiteName: #function)!
    defaults.removePersistentDomain(forName: #function)
    let store = SettingsStore(defaults: defaults)

    let legacyPrompt = "Сделай текст вежливее, но не меняй смысл."
    let defaultsData = try JSONEncoder().encode(AppSettings.defaults)
    var payload = try #require(JSONSerialization.jsonObject(with: defaultsData) as? [String: Any])
    payload.removeValue(forKey: "promptPresets")
    payload.removeValue(forKey: "selectedPresetID")
    payload["qwenSystemPrompt"] = legacyPrompt
    defaults.set(try JSONSerialization.data(withJSONObject: payload), forKey: "app_settings")

    let loaded = store.load()
    let editorPreset = loaded.promptPresets.first(where: { $0.id == "editor" })

    #expect(editorPreset?.prompt == legacyPrompt)
    #expect(loaded.selectedPresetID == RewritePromptBuilder.defaultPresetID)
}

@Test
func settingsStoreNormalizesMissingSelectedPreset() throws {
    let defaults = UserDefaults(suiteName: #function)!
    defaults.removePersistentDomain(forName: #function)
    let store = SettingsStore(defaults: defaults)

    let defaultsData = try JSONEncoder().encode(AppSettings.defaults)
    var payload = try #require(JSONSerialization.jsonObject(with: defaultsData) as? [String: Any])
    payload["selectedPresetID"] = "missing-preset"
    defaults.set(try JSONSerialization.data(withJSONObject: payload), forKey: "app_settings")

    let loaded = store.load()

    #expect(loaded.selectedPresetID == RewritePromptBuilder.defaultPresetID)
    #expect(loaded.qwenSystemPrompt == RewritePromptBuilder.defaultPreset(for: RewritePromptBuilder.defaultPresetID)?.prompt)
}

@MainActor
@Test(arguments: [true, false])
func appControllerCompletesThePipelineWithInjectedServices(previewEnabled: Bool) async throws {
    let suite = "\(#function)-\(previewEnabled)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let settingsStore = SettingsStore(defaults: defaults)
    let logger = AppLogger()
    let permissions = MockPermissionManager(microphoneAllowed: true, accessibilityAllowed: true)
    let hotkeys = MockHotkeyMonitor()
    let audio = MockAudioCaptureService(durationSeconds: 1.25)
    let recognizer = MockSpeechRecognizer(resultText: "привет мир")
    let rewriter = MockTextRewriter(resultText: "Привет, мир.")
    let injector = MockTextInjector()
    let models = MockModelRuntime()
    var settings = AppSettings.defaults
    settings.liveDictationPreviewEnabled = previewEnabled

    let controller = AppController(
        settings: settings,
        dependencies: .init(
            settingsStore: settingsStore,
            logger: logger,
            permissionManager: permissions,
            launchAtLoginService: MockLaunchAtLoginService(),
            hotkeyMonitor: hotkeys,
            audioCaptureService: audio,
            speechRecognizer: recognizer,
            textRewriter: rewriter,
            textInjector: injector,
            modelRuntime: models,
            liveTranslator: MockLiveTranslator()
        )
    )

    await controller.toggleRecording()
    #expect(controller.isRecordingActive)
    #expect(audio.requestedMaxDuration == .seconds(900))
    controller.refreshPermissions(promptForAccessibility: false)
    if previewEnabled {
        audio.onSamples?(Array(repeating: 0.1, count: 12_000))
        let deadline = ContinuousClock.now + .seconds(2)
        while controller.liveDictationText.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(controller.liveDictationText == "черновик")
    } else {
        #expect(audio.onSamples == nil)
        #expect(controller.liveDictationText.isEmpty)
        #expect(!controller.microphoneHasNoSignal)
        let deadline = ContinuousClock.now + .seconds(5)
        while !controller.microphoneHasNoSignal && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(controller.microphoneHasNoSignal)
        audio.onAudioLevel?(-160)
        #expect(controller.microphoneHasNoSignal)
        audio.onAudioLevel?(-28)
        #expect(!controller.microphoneHasNoSignal)
    }
    #expect(controller.isRecordingActive)
    #expect(injector.insertedTexts.isEmpty)

    await controller.toggleRecording()

    #expect(controller.status == PipelineStatus.idle)
    #expect(!controller.microphoneHasNoSignal)
    #expect(controller.liveDictationText.isEmpty)
    #expect(controller.lastSnapshot?.sourceText == "привет мир")
    #expect(controller.lastSnapshot?.rewrittenText == "Привет, мир.")
    #expect(controller.lastSnapshot?.insertMethod == .accessibility)
    #expect(audio.startCalls == 1)
    #expect(audio.stopCalls == 1)
    #expect(await recognizer.callCount == 1)
    #expect(await rewriter.callCount == 1)
    #expect(injector.insertedTexts == ["Привет, мир."])
}

@MainActor
@Test
func appControllerStopsBeforeTranscriptionForTooShortRecordings() async throws {
    let defaults = UserDefaults(suiteName: #function + "-short")!
    defaults.removePersistentDomain(forName: #function + "-short")
    let settingsStore = SettingsStore(defaults: defaults)
    let logger = AppLogger()
    let audio = MockAudioCaptureService(durationSeconds: 0.01)
    let recognizer = MockSpeechRecognizer(resultText: "ignored")
    let rewriter = MockTextRewriter(resultText: "ignored")
    let injector = MockTextInjector()

    let controller = AppController(
        settings: .defaults,
        dependencies: .init(
            settingsStore: settingsStore,
            logger: logger,
            permissionManager: MockPermissionManager(microphoneAllowed: true, accessibilityAllowed: true),
            launchAtLoginService: MockLaunchAtLoginService(),
            hotkeyMonitor: MockHotkeyMonitor(),
            audioCaptureService: audio,
            speechRecognizer: recognizer,
            textRewriter: rewriter,
            textInjector: injector,
            modelRuntime: MockModelRuntime(),
            liveTranslator: MockLiveTranslator()
        )
    )

    await controller.toggleRecording()
    await controller.toggleRecording()

    if case .error(let message) = controller.status {
        #expect(message.contains("No speech"))
    } else {
        Issue.record("Expected an error status for an empty recording.")
    }
    #expect(await recognizer.callCount == 0)
    #expect(await rewriter.callCount == 0)
    #expect(injector.insertedTexts.isEmpty)
}

@MainActor
@Test
func appControllerFailsFastWhenMicrophonePermissionIsDenied() async throws {
    let defaults = UserDefaults(suiteName: #function)!
    defaults.removePersistentDomain(forName: #function)
    let settingsStore = SettingsStore(defaults: defaults)
    let controller = AppController(
        settings: .defaults,
        dependencies: .init(
            settingsStore: settingsStore,
            logger: AppLogger(),
            permissionManager: MockPermissionManager(microphoneAllowed: false, accessibilityAllowed: true),
            launchAtLoginService: MockLaunchAtLoginService(),
            hotkeyMonitor: MockHotkeyMonitor(),
            audioCaptureService: MockAudioCaptureService(durationSeconds: 1),
            speechRecognizer: MockSpeechRecognizer(resultText: "ignored"),
            textRewriter: MockTextRewriter(resultText: "ignored"),
            textInjector: MockTextInjector(),
            modelRuntime: MockModelRuntime(),
            liveTranslator: MockLiveTranslator()
        )
    )

    await controller.toggleRecording()

    if case .error(let message) = controller.status {
        #expect(message.contains("Microphone access"))
    } else {
        Issue.record("Expected a microphone permission error.")
    }
    #expect(!controller.isRecordingActive)
}

@MainActor
@Test(arguments: [false, true])
func appControllerRejectsMissingMicrophoneBeforeCapture(isLive: Bool) async throws {
    let defaults = UserDefaults(suiteName: "\(#function)-\(isLive)")!
    let audio = MockAudioCaptureService(durationSeconds: 1)
    audio.isMicrophoneAvailable = false
    let liveTranslator = MockLiveTranslator()
    let controller = AppController(
        settings: .defaults,
        dependencies: .init(
            settingsStore: SettingsStore(defaults: defaults),
            logger: AppLogger(),
            permissionManager: MockPermissionManager(microphoneAllowed: true, accessibilityAllowed: true),
            launchAtLoginService: MockLaunchAtLoginService(),
            hotkeyMonitor: MockHotkeyMonitor(),
            audioCaptureService: audio,
            speechRecognizer: MockSpeechRecognizer(resultText: "ignored"),
            textRewriter: MockTextRewriter(resultText: "ignored"),
            textInjector: MockTextInjector(),
            modelRuntime: MockModelRuntime(),
            liveTranslator: liveTranslator
        )
    )

    if isLive {
        await controller.toggleLiveTranslation()
    } else {
        await controller.toggleRecording()
    }

    #expect(controller.status == .error("Microphone unavailable."))
    #expect(!controller.microphoneAvailable)
    #expect(audio.startCalls == 0)
    #expect(await liveTranslator.startCallCount == 0)

    audio.isMicrophoneAvailable = true
    controller.refreshMicrophoneAvailability()
    #expect(controller.microphoneAvailable)
}

private final class MockPermissionManager: PermissionManaging, @unchecked Sendable {
    let microphoneAllowed: Bool
    let accessibilityAllowed: Bool
    let screenCaptureAllowed: Bool

    init(microphoneAllowed: Bool, accessibilityAllowed: Bool, screenCaptureAllowed: Bool = true) {
        self.microphoneAllowed = microphoneAllowed
        self.accessibilityAllowed = accessibilityAllowed
        self.screenCaptureAllowed = screenCaptureAllowed
    }

    func ensureMicrophoneAccess() async -> Bool { microphoneAllowed }
    func isScreenCaptureAuthorized() -> Bool { screenCaptureAllowed }
    func requestScreenCaptureAccess() async -> Bool { screenCaptureAllowed }
    func isAccessibilityTrusted(prompt: Bool) -> Bool { accessibilityAllowed }
}

private final class MockHotkeyMonitor: HotkeyMonitoring {
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    private(set) var registeredDescriptor: HotkeyDescriptor?

    func register(_ descriptor: HotkeyDescriptor) throws {
        registeredDescriptor = descriptor
    }

    func unregister() {
        registeredDescriptor = nil
    }
}

private final class MockLaunchAtLoginService: LaunchAtLoginManaging {
    func setEnabled(_ enabled: Bool) throws {}
}

private final class MockAudioCaptureService: AudioCapturing {
    var isMicrophoneAvailable = true
    var onAudioLevel: ((Float) -> Void)?
    var onSamples: (@Sendable ([Float]) -> Void)?
    var activeTranscriptArchive: TranscriptArchive? { nil }
    private let recordingURL: URL
    private let durationSecondsValue: TimeInterval
    private(set) var startCalls = 0
    private(set) var stopCalls = 0
    private(set) var requestedMaxDuration: Duration?

    init(durationSeconds: TimeInterval) {
        self.durationSecondsValue = durationSeconds
        self.recordingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("caf")
        FileManager.default.createFile(atPath: recordingURL.path, contents: Data("audio".utf8))
    }

    func startRecording(
        maxDuration: Duration,
        onMaxDurationReached: @escaping @Sendable () -> Void,
        onFailure: @escaping @Sendable (AppFailure) -> Void
    ) throws {
        requestedMaxDuration = maxDuration
        startCalls += 1
    }

    func stopRecording() throws -> AudioCaptureService.Recording {
        stopCalls += 1
        return .init(url: recordingURL, durationSeconds: durationSecondsValue)
    }

    func cancelRecording() {}
}

private actor MockSpeechRecognizer: SpeechRecognizer {
    let resultText: String
    private(set) var callCount = 0

    init(resultText: String) {
        self.resultText = resultText
    }

    func transcribePreview(samples: [Float]) async throws -> String { "черновик" }

    func transcribe(audioURL: URL) async throws -> TranscriptionResultPayload {
        callCount += 1
        return .init(text: resultText, latency: .milliseconds(120), audioURL: audioURL)
    }
}

private actor MockTextRewriter: TextRewriter {
    let resultText: String
    private(set) var callCount = 0

    init(resultText: String) {
        self.resultText = resultText
    }

    func rewrite(inputText: String, locale: Locale, mode: RewriteMode) async throws -> RewriteResultPayload {
        callCount += 1
        return .init(sourceText: inputText, rewrittenText: resultText, latency: .milliseconds(80))
    }

    func rewriteWithPrompt(inputText: String, systemPrompt: String) async throws -> RewriteResultPayload {
        callCount += 1
        return .init(sourceText: inputText, rewrittenText: resultText, latency: .milliseconds(80))
    }
}

private final class MockTextInjector: TextInjector, @unchecked Sendable {
    private(set) var insertedTexts: [String] = []

    func insert(text: String) throws -> InsertResult {
        insertedTexts.append(text)
        return .init(method: .accessibility)
    }
}

private actor MockModelRuntime: ModelRuntimeManaging {
    func resetAll() async throws {}
    func cachedAvailability(settings: AppSettings) async -> ModelAvailability { .init() }
    func ensureModelsAvailable(settings: AppSettings, needsTextModel: Bool) async throws {}
    func installDownload(_ plan: ModelDownloadPlan, progress: @escaping @Sendable (ModelAvailability.State) -> Void) async throws {}
    func removeGigaAM(_ model: GigaAMModel) async throws {}
    func preloadWhisperIfCached(
        settings: AppSettings,
        progress: @escaping @Sendable (ModelAvailability.State) -> Void
    ) async {}

    func preloadQwenIfCached(
        settings: AppSettings,
        progress: @escaping @Sendable (ModelAvailability.State) -> Void
    ) async {}


}

private actor MockLiveTranslator: LiveTranslating {
    private let finalizes: Bool
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0
    private var publish: (@MainActor @Sendable (LiveTranslationUpdate) -> Void)?
    private var reportCaptureFailure: (@MainActor @Sendable (AppFailure, TranscriptArchive?) async -> Void)?
    private var translates = false

    init(finalizes: Bool = true) {
        self.finalizes = finalizes
    }

    func start(
        configuration: LiveTranslationConfiguration,
        onAudioLevel: @escaping @Sendable (Float) -> Void,
        onTextModelProgress: @escaping @Sendable (ModelAvailability.State) -> Void,
        onUpdate: @escaping @MainActor @Sendable (LiveTranslationUpdate) -> Void,
        onCaptureFailure: @escaping @MainActor @Sendable (AppFailure, TranscriptArchive?) async -> Void
    ) async throws -> TranscriptArchive? {
        startCallCount += 1
        publish = onUpdate
        reportCaptureFailure = onCaptureFailure
        onAudioLevel(-24)
        translates = configuration.needsTextModel
        if translates { onTextModelProgress(.ready) }
        await onUpdate(.init(
            transcriptText: "hello world",
            translatedText: translates ? "привет мир" : "hello world",
            isFinal: false
        ))
        return nil
    }

    func interruptCapture(_ error: AppFailure, archive: TranscriptArchive) async {
        await reportCaptureFailure?(error, archive)
    }

    func stop() async throws -> String? {
        stopCallCount += 1
        defer { publish = nil }
        let transcript = "hello world and goodbye"
        guard finalizes else {
            await publish?(.init(transcriptText: transcript, translatedText: "привет мир", isFinal: false))
            throw AppFailure.translationFailed("Could not translate the final words.")
        }
        let text = translates ? "привет, мир, и пока" : transcript
        await publish?(.init(
            transcriptText: transcript,
            translatedText: text,
            isFinal: true
        ))
        return text
    }
}

@MainActor
@Test
func appControllerStartsAndStopsLiveTranslationWithInjectedService() async throws {
    let defaults = UserDefaults(suiteName: #function)!
    defaults.removePersistentDomain(forName: #function)
    let settingsStore = SettingsStore(defaults: defaults)
    let permissions = MockPermissionManager(
        microphoneAllowed: true,
        accessibilityAllowed: true,
        screenCaptureAllowed: true
    )
    let liveTranslator = MockLiveTranslator()
    var settings = AppSettings.defaults
    settings.liveTranslationTargetLanguage = .russian

    let controller = AppController(
        settings: settings,
        dependencies: .init(
            settingsStore: settingsStore,
            logger: AppLogger(),
            permissionManager: permissions,
            launchAtLoginService: MockLaunchAtLoginService(),
            hotkeyMonitor: MockHotkeyMonitor(),
            audioCaptureService: MockAudioCaptureService(durationSeconds: 1),
            speechRecognizer: MockSpeechRecognizer(resultText: "ignored"),
            textRewriter: MockTextRewriter(resultText: "ignored"),
            textInjector: MockTextInjector(),
            modelRuntime: MockModelRuntime(),
            liveTranslator: liveTranslator
        )
    )

    await controller.toggleLiveTranslation()

    #expect(controller.isLiveTranslationActive)
    #expect(controller.liveTranslationSnapshot?.transcriptText == "hello world")
    #expect(controller.liveTranslationSnapshot?.translatedText == "привет мир")
    #expect(controller.liveTranslationSnapshot?.configuration.targetLanguage == .russian)
    #expect(controller.liveTextModelStatus == .ready)
    #expect(await liveTranslator.startCallCount == 1)
    await controller.toggleRecording()
    #expect(!controller.isRecordingActive)
    #expect(controller.isLiveTranslationActive)

    await controller.toggleLiveTranslation()

    #expect(!controller.isLiveTranslationActive)
    #expect(controller.status == PipelineStatus.idle)
    #expect(controller.liveTranslationSnapshot?.translatedText == "привет, мир, и пока")
    #expect(await liveTranslator.stopCallCount == 1)
}

@MainActor
@Test(arguments: [true, false])
func hotkeyPastesOnlyWhenLiveTranslationFinishes(finalizes: Bool) async throws {
    let suite = "\(#function)-\(finalizes)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let liveTranslator = MockLiveTranslator(finalizes: finalizes)
    let injector = MockTextInjector()
    var settings = AppSettings.defaults
    settings.hotkeyStartsLive = true
    settings.liveTranslationTargetLanguage = .russian
    settings.pasteDelayMs = 0

    let controller = AppController(
        settings: settings,
        dependencies: .init(
            settingsStore: SettingsStore(defaults: defaults),
            logger: AppLogger(),
            permissionManager: MockPermissionManager(microphoneAllowed: true, accessibilityAllowed: true, screenCaptureAllowed: true),
            launchAtLoginService: MockLaunchAtLoginService(),
            hotkeyMonitor: MockHotkeyMonitor(),
            audioCaptureService: MockAudioCaptureService(durationSeconds: 1),
            speechRecognizer: MockSpeechRecognizer(resultText: "ignored"),
            textRewriter: MockTextRewriter(resultText: "ignored"),
            textInjector: injector,
            modelRuntime: MockModelRuntime(),
            liveTranslator: liveTranslator
        )
    )

    await controller.handleHotkey()
    #expect(controller.isLiveTranslationActive)
    #expect(!controller.isRecordingActive)
    #expect(controller.liveTranslationSnapshot?.translatedText == "привет мир")

    await controller.handleHotkey()
    #expect(!controller.isLiveTranslationActive)
    #expect(injector.insertedTexts == (finalizes ? ["привет, мир, и пока"] : []))
    #expect(controller.liveTranslationSnapshot?.isFinal == finalizes)
    #expect(controller.liveTranslationSnapshot?.transcriptText == "hello world and goodbye")
    if !finalizes {
        #expect(controller.liveTranslationSnapshot?.translatedText == "привет мир")
        #expect(controller.status == .error(AppFailure.translationFailed("Could not translate the final words.").localizedDescription))
    }
}

@MainActor
@Test(arguments: [false, true])
func systemAudioInterruptionShowsErrorAndDoesNotPastePartialText(checkpointFailed: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = TranscriptArchive.create(in: root)
    let liveTranslator = MockLiveTranslator()
    let injector = MockTextInjector()
    let audio = MockAudioCaptureService(durationSeconds: 1)
    audio.isMicrophoneAvailable = false
    var settings = AppSettings.defaults
    settings.hotkeyStartsLive = true
    settings.liveAudioSource = .systemAudio
    settings.liveTranslationTargetLanguage = .russian
    settings.pasteDelayMs = 0

    let controller = AppController(
        settings: settings,
        dependencies: .init(
            settingsStore: SettingsStore(defaults: UserDefaults(suiteName: #function)!),
            logger: AppLogger(),
            permissionManager: MockPermissionManager(microphoneAllowed: true, accessibilityAllowed: true, screenCaptureAllowed: true),
            launchAtLoginService: MockLaunchAtLoginService(),
            hotkeyMonitor: MockHotkeyMonitor(),
            audioCaptureService: audio,
            speechRecognizer: MockSpeechRecognizer(resultText: "ignored"),
            textRewriter: MockTextRewriter(resultText: "ignored"),
            textInjector: injector,
            modelRuntime: MockModelRuntime(),
            liveTranslator: liveTranslator
        )
    )

    await controller.handleHotkey()
    #expect(controller.latestLiveTranslationText == "привет мир")

    let checkpoint = checkpointFailed ? "hello" : "hello world and goodbye"
    try archive.saveTranscript(checkpoint)
    let error = checkpointFailed
        ? AppFailure.transcriptSaveFailed("The volume is full.")
        : AppFailure.systemAudioInterrupted("The audio source disconnected.")
    await liveTranslator.interruptCapture(error, archive: archive)

    #expect(controller.status == .error(error.localizedDescription))
    #expect(!controller.isLiveTranslationActive)
    #expect(controller.liveTranslationSnapshot?.transcriptText == (checkpointFailed ? "hello world" : checkpoint))
    #expect(controller.liveTranslationSnapshot?.isFinal == false)
    #expect(controller.latestLiveTranslationText == "привет мир")
    #expect(injector.insertedTexts.isEmpty)
    #expect(await liveTranslator.stopCallCount == 1)
    #expect(controller.recordingRecovery?.transcript == (checkpointFailed ? "hello world" : checkpoint))
    #expect(controller.recordingRecovery?.output == "привет мир")
    #expect(controller.recordingRecovery?.isPartial == true)
    #expect(controller.recordingRecovery?.archive?.directory == archive.directory)
}

@Test
func transcriptArchiveRestoresTextAfterReopeningAndKeepsItAfterDismissal() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = TranscriptArchive.create(in: root)
    try archive.saveTranscript("already recognized")
    try archive.saveOutput("уже переведено")
    try archive.saveOutput("")

    let restored = try #require(TranscriptArchive.latestUnfinished(in: root))
    #expect(restored.transcript == "already recognized")
    #expect(restored.output == "уже переведено")
    try archive.markHandled()
    #expect(TranscriptArchive.latestUnfinished(in: root) == nil)
    #expect(archive.recovery().output == "уже переведено")
    try archive.removeAfterDelivery()
    #expect(!FileManager.default.fileExists(atPath: archive.directory.path))
}

@Test
func downsamplerKeepsConvertingEveryMicBuffer() throws {
    // Mic taps deliver many small 48 kHz buffers; each one must come out as ~1/3 as many 16 kHz samples.
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let downsampler = LivePCMDownsampler()
    for _ in 0 ..< 5 {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        for i in 0 ..< 4_800 { buffer.floatChannelData![0][i] = sin(Float(i) * 0.05) * 0.5 }
        let samples = downsampler.convert(buffer)
        #expect(samples.count > 1_200, "buffer converted to only \(samples.count) samples")
    }
}
