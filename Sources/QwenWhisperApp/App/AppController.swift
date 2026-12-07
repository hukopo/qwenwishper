import AppKit
import Foundation
import SwiftUI

@MainActor
final class AppController: ObservableObject {
    struct Dependencies {
        let settingsStore: SettingsStore
        let logger: AppLogger
        let permissionManager: PermissionManaging
        let launchAtLoginService: LaunchAtLoginManaging
        let hotkeyMonitor: HotkeyMonitoring
        let audioCaptureService: AudioCapturing
        let speechRecognizer: SpeechRecognizer
        let textRewriter: TextRewriter
        let textInjector: TextInjector
        let modelRuntime: ModelRuntimeManaging
        let liveTranslator: LiveTranslating
    }

    @Published var settings: AppSettings
    @Published var status: PipelineStatus = .idle
    @Published var audioLevel: Float = -160
    @Published private(set) var microphoneAvailable = true
    @Published private(set) var microphoneHasNoSignal = false
    @Published private(set) var liveDictationText = ""
    @Published private(set) var dictationPreviewUnavailable = false
    @Published private(set) var recordingRecovery: RecordingRecovery?
    @Published var lastSnapshot: DictationSnapshot?
    @Published var modelAvailability = ModelAvailability()
    @Published private(set) var isManagingSpeechModel = false
    @Published private var isStartingLiveTranslation = false
    @Published private var isStoppingLiveTranslation = false
    @Published var diagnostics: [DiagnosticsEntry] = []
    @Published var microphoneAuthorized = false
    @Published var screenCaptureAuthorized = false
    @Published var accessibilityAuthorized = false
    @Published var latestWhisperText = ""
    @Published private var transcriptModelID: String?
    @Published var latestQwenText = ""
    @Published var liveTranslationSnapshot: LiveTranslationSnapshot?
    @Published private(set) var liveTextModelStatus: ModelAvailability.State?
    @Published var storageSnapshot = StorageSnapshot(
        appURL: Bundle.main.bundleURL,
        appSizeBytes: 0,
        modelsURL: StorageService.makeModelsURL(),
        modelsSizeBytes: 0,
        recordingsURL: StorageService.makeRecordingsURL(),
        recordingsSizeBytes: 0
    )

    private let settingsStore: SettingsStore
    private let logger: AppLogger
    private let permissionManager: PermissionManaging
    private let launchAtLoginService: LaunchAtLoginManaging
    private let hotkeyMonitor: HotkeyMonitoring
    private let audioCaptureService: AudioCapturing
    private let speechRecognizer: SpeechRecognizer
    private let textRewriter: TextRewriter
    private let textInjector: TextInjector
    private let modelRuntime: ModelRuntimeManaging
    private let liveTranslator: LiveTranslating

    private var isProcessing = false
    @Published private var isStartingRecording = false
    private var isRecording = false
    private var dictationAudio: DictationPreviewBuffer?
    private var dictationPreviewTask: Task<Void, Never>?
    private var microphoneSignalTask: Task<Void, Never>?
    private var lastAudibleMicrophoneInput: ContinuousClock.Instant?
    private var isRealtimeActive = false
    private var liveSessionID: UUID?
    private var liveArchive: TranscriptArchive?
    private var dictationArchive: TranscriptArchive?
    private var hasStarted = false
    private let floatingPanel = FloatingStatusPanel()

    var isRecordingActive: Bool { status == .recording }
    var canEditDictationPreview: Bool { !isRecording && !isStartingRecording }
    var isLiveTranslationActive: Bool { isRealtimeActive }
    var latestLiveTranslationText: String { liveTranslationSnapshot?.translatedText ?? "" }
    var canEditLiveTranslationSettings: Bool { !isStartingLiveTranslation && !isRealtimeActive }
    var selectedSpeechModelTitle: String { ModelCatalog.speechModelTitle(settings.whisperModelID) }
    var textDownloadState: ModelAvailability.State {
        if modelAvailability.qwen == .disabled { return modelAvailability.hasTextModelOnDisk ? .ready : .idle }
        return modelAvailability.qwen
    }
    var dictationTranscriptTitle: String {
        let model = ModelCatalog.speechModelTitle(transcriptModelID ?? settings.whisperModelID)
        return "Transcript · \(model)"
    }
    var liveTranslationConfiguration: LiveTranslationConfiguration {
        .init(
            source: settings.liveAudioSource,
            targetLanguage: settings.liveTranslationTargetLanguage,
            whisperModelID: settings.whisperModelID,
            qwenModelID: settings.qwenModelID,
            updateInterval: .milliseconds(settings.liveTranslationIntervalMs)
        )
    }
    var canToggleRecording: Bool { canManageSpeechModels || isRecording }
    var canToggleLiveTranslation: Bool { !isStoppingLiveTranslation && (canManageSpeechModels || isRealtimeActive) }
    var canManageSpeechModels: Bool {
        !isProcessing && !isStartingRecording && !isRecording && !isRealtimeActive && !isStartingLiveTranslation && !isManagingSpeechModel
    }
    var diagnosticsText: String {
        diagnostics
            .map {
                "[\($0.timestamp.formatted(date: .omitted, time: .standard))] \($0.level.rawValue.uppercased()): \($0.message)"
            }
            .joined(separator: "\n")
    }

    convenience init() {
        let settingsStore = SettingsStore()
        let settings = settingsStore.load()
        let logger = AppLogger()
        let permissionManager = PermissionManager()
        let modelManager = ModelManager()

        // WeakBoxes let us bind the progress closures to AppController after self.init().
        let whisperBox = WeakBox<AppController>()
        let qwenBox = WeakBox<AppController>()

        let speechRecognizer = WhisperSpeechRecognizer(
            modelManager: modelManager,
            settingsProvider: { [settingsStore] in settingsStore.load() },
            progress: { @Sendable [whisperBox] state in
                Task { @MainActor in whisperBox.value?.updateModelAvailability(.whisper, to: state) }
            }
        )
        let textRewriter = MLXTextRewriter(
            modelManager: modelManager,
            settingsProvider: { [settingsStore] in settingsStore.load() },
            progress: { @Sendable [qwenBox] state in
                Task { @MainActor in qwenBox.value?.updateModelAvailability(.qwen, to: state) }
            }
        )
        let dependencies = Dependencies(
            settingsStore: settingsStore,
            logger: logger,
            permissionManager: permissionManager,
            launchAtLoginService: LaunchAtLoginService(),
            hotkeyMonitor: HotkeyMonitor(),
            audioCaptureService: AudioCaptureService(),
            speechRecognizer: speechRecognizer,
            textRewriter: textRewriter,
            textInjector: PasteService(),
            modelRuntime: modelManager,
            liveTranslator: RealtimeTranslationService(modelManager: modelManager)
        )

        self.init(settings: settings, dependencies: dependencies)
        whisperBox.value = self
        qwenBox.value = self
    }

    init(settings: AppSettings, dependencies: Dependencies) {
        self.settings = settings
        self.settingsStore = dependencies.settingsStore
        self.logger = dependencies.logger
        self.permissionManager = dependencies.permissionManager
        self.launchAtLoginService = dependencies.launchAtLoginService
        self.hotkeyMonitor = dependencies.hotkeyMonitor
        self.audioCaptureService = dependencies.audioCaptureService
        self.speechRecognizer = dependencies.speechRecognizer
        self.textRewriter = dependencies.textRewriter
        self.textInjector = dependencies.textInjector
        self.modelRuntime = dependencies.modelRuntime
        self.liveTranslator = dependencies.liveTranslator
        microphoneAvailable = audioCaptureService.isMicrophoneAvailable

        wireServices()
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        NSApp.setActivationPolicy(.accessory)
        floatingPanel.setup(controller: self)
        if let recovery = TranscriptArchive.latestUnfinished(in: StorageService.makeTranscriptRecoveryURL()) {
            recordingRecovery = recovery
            status = .error("The previous recording was interrupted.")
        }
        installHotkey()
        syncLaunchAtLogin()
        populateDefaultPromptIfNeeded()
        promptForLaunchAtLoginIfNeeded()
        refreshStorageSnapshot()
        Task {
            refreshMicrophoneAvailability()
            microphoneAuthorized = microphoneAvailable ? await permissionManager.ensureMicrophoneAccess() : false
            screenCaptureAuthorized = permissionManager.isScreenCaptureAuthorized()
            record("Microphone access: \(microphoneAuthorized).", level: .info)
            record("Screen capture access: \(screenCaptureAuthorized).", level: .info)
        }
        promptForAccessibilityIfNeeded()
        preloadWhisperInBackground()
        if settings.qwenEnabled {
            preloadQwenInBackground()
        } else {
            modelAvailability.qwen = .disabled
        }
    }

    func saveSettings() {
        do {
            try settingsStore.save(settings)
            installHotkey()
            syncLaunchAtLogin()
            syncQwenEnabledState()
        } catch {
            record(error.localizedDescription, level: .error)
        }
    }

    /// Reflects the current `settings.qwenEnabled` in `modelAvailability` immediately,
    /// and kicks off a background preload when Qwen is turned on for the first time.
    private func syncQwenEnabledState() {
        if settings.qwenEnabled {
            // If it was just enabled and not yet loaded, kick off preload.
            if modelAvailability.qwen == .disabled {
                modelAvailability.qwen = .idle
                preloadQwenInBackground()
            }
        } else {
            modelAvailability.qwen = .disabled
        }
    }

    func refreshPermissions(promptForAccessibility: Bool) {
        guard !isRecording, !isProcessing, !isRealtimeActive else { return }
        Task {
            guard !isRecording, !isProcessing, !isRealtimeActive else { return }
            status = .checkingPermissions
            refreshMicrophoneAvailability()
            microphoneAuthorized = microphoneAvailable ? await permissionManager.ensureMicrophoneAccess() : false
            screenCaptureAuthorized = promptForAccessibility ? await permissionManager.requestScreenCaptureAccess() : permissionManager.isScreenCaptureAuthorized()
            accessibilityAuthorized = permissionManager.isAccessibilityTrusted(prompt: promptForAccessibility)
            if status == .checkingPermissions { status = .idle }
            record("Permissions refreshed.", level: .info)
        }
    }

    func refreshMicrophoneAvailability() {
        let available = audioCaptureService.isMicrophoneAvailable
        if microphoneAvailable != available { microphoneAvailable = available }
    }

    func dismissError() {
        guard case .error = status else { return }
        markArchiveHandled(recordingRecovery?.archive)
        recordingRecovery = nil
        status = .idle
    }

    func openDocumentsPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(url)
        }
    }

    func clearModels() {
        guard canManageSpeechModels else { return }
        isManagingSpeechModel = true
        Task {
            defer { isManagingSpeechModel = false }
            do {
                try await modelRuntime.resetAll()
                modelAvailability = await modelRuntime.cachedAvailability(settings: settings)
                record("Model caches removed.", level: .warning)
                refreshStorageSnapshot()
            } catch {
                record(error.localizedDescription, level: .error)
            }
        }
    }

    func clearRecordings() {
        Task {
            do {
                try await StorageService.clearRecordings()
                record("Recordings cleared.", level: .warning)
                refreshStorageSnapshot()
            } catch {
                record(error.localizedDescription, level: .error)
            }
        }
    }

    func openModelsFolder() {
        StorageService.openModelsFolder()
    }

    func openRecordingsFolder() {
        StorageService.openRecordingsFolder()
    }

    func revealAppInFinder() {
        StorageService.revealAppInFinder()
    }

    func resetPromptPresets() {
        settings.promptPresets = RewritePromptBuilder.defaultPresets
        settings.selectedPresetID = RewritePromptBuilder.defaultPresetID
        saveSettings()
    }

    /// Run a test rewrite with an explicit system prompt (used by the Prompt settings preview).
    func testRewrite(inputText: String, systemPrompt: String) async throws -> String {
        let result = try await textRewriter.rewriteWithPrompt(inputText: inputText, systemPrompt: systemPrompt)
        return result.rewrittenText
    }

    func reviewModelDownload(_ kind: ModelKind) {
        guard canManageSpeechModels else { return }
        let request: ModelDownloadPlan.Request = kind == .whisper
            ? .speech(settings.whisperModelID) : .text(settings.qwenModelID)
        isManagingSpeechModel = true
        let previousState = kind == .whisper ? modelAvailability.whisper : modelAvailability.qwen
        updateModelAvailability(kind, to: .checkingDownload)
        Task {
            defer { isManagingSpeechModel = false }
            do {
                let plan = try await ModelDownloadPlan.review(request)
                let alert = NSAlert()
                alert.messageText = "Download \(request.title)?"
                alert.informativeText = "Model weights \(ModelTransfer.sizeLabel(plan.weightBytes)). Download \(ModelTransfer.sizeLabel(plan.totalBytes)) (\(plan.totalBytes.formatted()) bytes).\n\nHugging Face · \(plan.repositories)\nLocal cache · ~/Library/Caches/QwenWhisper/Models"
                let fileList = NSTextView(frame: NSRect(x: 0, y: 0, width: 365, height: 100))
                fileList.isEditable = false
                fileList.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
                fileList.string = plan.files.map { "\($0.filename) · \($0.size.formatted()) bytes" }.joined(separator: "\n")
                fileList.isVerticallyResizable = true
                fileList.autoresizingMask = [.width]
                let scroller = NSScrollView(frame: fileList.frame)
                scroller.hasVerticalScroller = true
                scroller.borderType = .bezelBorder
                scroller.documentView = fileList
                alert.accessoryView = scroller
                alert.addButton(withTitle: "Download \(ModelTransfer.sizeLabel(plan.totalBytes))")
                alert.addButton(withTitle: "Cancel")
                alert.buttons.last?.keyEquivalent = "\u{1b}"
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn else {
                    updateModelAvailability(kind, to: previousState)
                    return
                }
                try await modelRuntime.installDownload(plan) { @Sendable [weak self] state in
                    Task { @MainActor in
                        guard let self, self.isManagingSpeechModel else { return }
                        self.updateModelAvailability(kind, to: state)
                    }
                }
                modelAvailability = await modelRuntime.cachedAvailability(settings: settings)
                refreshStorageSnapshot()
            } catch {
                updateModelAvailability(kind, to: .failed(error.localizedDescription))
                record(error.localizedDescription, level: .error)
            }
        }
    }

    func selectSpeechModel(_ id: String) {
        guard canManageSpeechModels, id != settings.whisperModelID else { return }
        settings.whisperModelID = id
        saveSettings()
        modelAvailability.whisper = .idle
        preloadWhisperInBackground()
    }

    func selectTextModel(_ id: String) {
        guard canManageSpeechModels, id != settings.qwenModelID else { return }
        settings.qwenModelID = id
        saveSettings()
        modelAvailability.hasTextModelOnDisk = false
        modelAvailability.qwen = settings.qwenEnabled ? .idle : .disabled
        preloadQwenInBackground()
    }

    func removeDownloadedGigaAM(_ model: GigaAMModel) {
        guard canManageSpeechModels else { return }
        isManagingSpeechModel = true
        Task {
            defer { isManagingSpeechModel = false }
            do {
                try await modelRuntime.removeGigaAM(model)
                if settings.whisperModelID == model.rawValue { modelAvailability.whisper = .idle }
                await refreshDownloadedGigaAM()
                refreshStorageSnapshot()
            } catch {
                handle(error)
            }
        }
    }

    private func refreshDownloadedGigaAM() async {
        modelAvailability.downloadedGigaAM = await modelRuntime.cachedAvailability(settings: settings).downloadedGigaAM
    }

    private func populateDefaultPromptIfNeeded() {
        let oldSettings = settings
        settings.normalizePromptPresets()

        guard settings != oldSettings else { return }
        saveSettings()
    }

    func hotkeyPressed() {
        Task {
            await handleHotkey()
        }
    }

    func handleHotkey() async {
        if isRealtimeActive || (settings.hotkeyStartsLive && !isRecording) {
            await toggleLiveTranslation(pasteOnStop: true)
        } else {
            await toggleRecording()
        }
    }

    func hotkeyReleased() {
        // Toggle mode: release events are ignored on purpose.
    }

    func toggleRecordingFromUI() {
        Task {
            await toggleRecording()
        }
    }

    func toggleLiveTranslationFromUI() {
        Task {
            await toggleLiveTranslation()
        }
    }

    func toggleRecording(interruption: AppFailure? = nil) async {
        guard canToggleRecording else { return }
        do {
            if isRecording {
                record("Toggle requested: stop recording.", level: .info)
                try await finishRecordingAndProcess(interruption: interruption)
            } else {
                guard !isProcessing else { return }
                record("Toggle requested: start recording.", level: .info)
                try await beginRecording()
            }
        } catch {
            if let archive = dictationArchive {
                recordingRecovery = archive.recovery(
                    transcript: latestWhisperText, output: latestQwenText, isPartial: latestQwenText.isEmpty
                )
            }
            handle(error)
        }
    }

    func toggleLiveTranslation(pasteOnStop: Bool = false) async {
        guard canToggleLiveTranslation else { return }
        do {
            if isRealtimeActive {
                record("Toggle requested: stop live translation.", level: .info)
                try await stopLiveTranslation(pasteOnStop: pasteOnStop)
            } else {
                guard !isProcessing, !isRecording else {
                    throw AppFailure.alreadyBusy
                }
                record("Toggle requested: start live translation.", level: .info)
                try await startLiveTranslation()
            }
        } catch {
            handle(error)
        }
    }

    private func beginRecording() async throws {
        guard canManageSpeechModels else { return }
        try requireMicrophone()
        recordingRecovery = nil
        dictationArchive = nil
        isStartingRecording = true
        defer { isStartingRecording = false }
        latestWhisperText = ""
        transcriptModelID = nil
        latestQwenText = ""
        try await modelRuntime.ensureModelsAvailable(settings: settings, needsTextModel: false)
        let microphoneGranted: Bool
        if microphoneAuthorized {
            microphoneGranted = true
        } else {
            microphoneGranted = await permissionManager.ensureMicrophoneAccess()
        }
        record("Microphone access state: \(microphoneGranted).", level: .info)
        guard microphoneGranted else {
            throw AppFailure.microphoneDenied
        }
        let accessibilityGranted = accessibilityAuthorized || permissionManager.isAccessibilityTrusted(prompt: true)
        record("Accessibility access state: \(accessibilityGranted).", level: .info)
        guard accessibilityGranted else {
            throw AppFailure.accessibilityDenied
        }

        microphoneAuthorized = true
        accessibilityAuthorized = true
        liveDictationText = ""
        dictationPreviewUnavailable = false
        audioLevel = -160
        let previewEnabled = settings.liveDictationPreviewEnabled
        let audio = DictationPreviewBuffer()
        if previewEnabled { audioCaptureService.onSamples = { audio.append($0) } }
        audioCaptureService.onAudioLevel = { [weak self] level in
            self?.receiveAudioLevel(level)
        }
        do {
            try audioCaptureService.startRecording(
                maxDuration: .seconds(settings.maxRecordingSeconds),
                onMaxDurationReached: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.dictationAudio === audio else { return }
                        await self.toggleRecording()
                    }
                },
                onFailure: { [weak self] error in
                    Task { @MainActor in
                        guard let self, self.dictationAudio === audio else { return }
                        await self.toggleRecording(interruption: error)
                    }
                }
            )
        } catch {
            audioCaptureService.onSamples = nil
            audioCaptureService.onAudioLevel = nil
            throw error
        }
        dictationAudio = audio
        dictationArchive = audioCaptureService.activeTranscriptArchive
        status = .recording
        isRecording = true
        startMicrophoneSignalMonitoring()
        record("Recording started.", level: .info)
        guard previewEnabled else { return }
        dictationPreviewTask = Task { [weak self, speechRecognizer] in
            try? await audio.run(
                recognizer: speechRecognizer,
                onDecodeError: { [weak self] message in
                    guard let self, self.dictationAudio === audio else { return }
                    self.dictationPreviewUnavailable = true
                    self.record("Live dictation preview failed: \(message)", level: .warning)
                }
            ) { [weak self] text in
                guard let self, self.dictationAudio === audio else { return }
                self.dictationPreviewUnavailable = false
                self.liveDictationText = text
                do {
                    try self.dictationArchive?.saveTranscript(text)
                } catch {
                    self.record(error.localizedDescription, level: .warning)
                }
            }
        }
    }

    private func startLiveTranslation() async throws {
        guard canManageSpeechModels else { return }
        let configuration = liveTranslationConfiguration
        if configuration.source == .microphone { try requireMicrophone() }
        recordingRecovery = nil
        liveArchive = nil
        isStartingLiveTranslation = true
        defer { isStartingLiveTranslation = false }
        let sessionID = UUID()
        try await modelRuntime.ensureModelsAvailable(settings: settings, needsTextModel: configuration.needsTextModel)

        liveTranslationSnapshot = nil

        switch configuration.source {
        case .microphone:
            let microphoneGranted = microphoneAuthorized ? true : await permissionManager.ensureMicrophoneAccess()
            record("Realtime microphone access state: \(microphoneGranted).", level: .info)
            guard microphoneGranted else {
                throw AppFailure.microphoneDenied
            }
            microphoneAuthorized = true
        case .systemAudio:
            let screenGranted = screenCaptureAuthorized ? true : await permissionManager.requestScreenCaptureAccess()
            record("Screen capture access state: \(screenGranted).", level: .info)
            guard screenGranted else {
                throw AppFailure.screenCaptureDenied
            }
            screenCaptureAuthorized = true
        }

        isRealtimeActive = true
        liveSessionID = sessionID
        liveTextModelStatus = configuration.needsTextModel ? .idle : nil
        status = .loadingModels
        audioLevel = -160

        do {
            let archive = try await liveTranslator.start(
                configuration: configuration,
                onAudioLevel: { [weak self] level in
                    Task { @MainActor in
                        guard let self, self.liveSessionID == sessionID else { return }
                        self.receiveAudioLevel(level)
                    }
                },
                onTextModelProgress: { [weak self] state in
                    Task { @MainActor in
                        guard let self, self.liveSessionID == sessionID else { return }
                        self.liveTextModelStatus = state
                    }
                },
                onUpdate: { [weak self] update in
                    guard let self, self.liveSessionID == sessionID else { return }
                    self.liveTranslationSnapshot = .init(
                        configuration: configuration,
                        transcriptText: update.transcriptText,
                        translatedText: update.translatedText.isEmpty
                            ? self.latestLiveTranslationText : update.translatedText,
                        isFinal: update.isFinal,
                        finishedAt: Date()
                    )
                    self.status = configuration.targetLanguage == .original ? .liveTranscribing : .liveTranslating
                },
                onCaptureFailure: { [weak self] error, archive in
                    guard let self, self.liveSessionID == sessionID else { return }
                    self.liveSessionID = nil
                    self.liveTranslationSnapshot?.isFinal = false
                    self.recoverLiveResult(archive: archive, failure: error)
                    self.handle(error)
                    try? await self.stopLiveTranslation(pasteOnStop: false)
                }
            )
            if liveSessionID == sessionID { liveArchive = archive }
        } catch {
            guard liveSessionID == sessionID, !isStoppingLiveTranslation else { return }
            isRealtimeActive = false
            liveSessionID = nil
            liveTextModelStatus = nil
            status = .idle
            throw error
        }
        guard liveSessionID == sessionID, !isStoppingLiveTranslation else { return }
        if status == .loadingModels { status = .liveCapturing }
        if configuration.source == .microphone { startMicrophoneSignalMonitoring() }
        record("Live translation started from \(configuration.source.title). \(configuration.translationDescription)", level: .info)
    }

    private func stopLiveTranslation(pasteOnStop: Bool) async throws {
        guard isRealtimeActive, !isStoppingLiveTranslation else { return }
        isStoppingLiveTranslation = true
        stopMicrophoneSignalMonitoring()
        defer {
            isRealtimeActive = false
            liveSessionID = nil
            liveTextModelStatus = nil
            audioLevel = -160
            isStoppingLiveTranslation = false
            liveArchive = nil
        }

        let finalText: String?
        do {
            finalText = try await liveTranslator.stop()
        } catch {
            liveTranslationSnapshot?.isFinal = false
            guard liveSessionID != nil else { return }
            recoverLiveResult(archive: liveArchive, failure: error)
            throw error
        }

        guard liveSessionID != nil else { return }
        record("Live translation stopped.", level: .info)
        guard let text = finalText, !text.isEmpty else {
            if let liveArchive {
                recoverLiveResult(archive: liveArchive, failure: AppFailure.emptySpeech)
                throw AppFailure.emptySpeech
            }
            status = .idle
            return
        }
        guard pasteOnStop else {
            removeDeliveredArchive(liveArchive)
            status = .idle
            return
        }

        isProcessing = true
        status = .pasting
        defer {
            isProcessing = false
            if status == .pasting { status = .idle }
        }
        do {
            try await Task.sleep(for: .milliseconds(settings.pasteDelayMs))
            guard liveSessionID != nil else { return }
            let insertResult = try textInjector.insert(text: text)
            removeDeliveredArchive(liveArchive)
            record("Inserted live text using \(insertResult.method.rawValue).", level: .info)
        } catch {
            recoverLiveResult(archive: liveArchive, failure: error, isPartial: false)
            throw error
        }
    }

    private func recoverLiveResult(archive: TranscriptArchive?, failure: Error, isPartial: Bool = true) {
        let transcript = liveTranslationSnapshot?.transcriptText ?? ""
        let output = liveTranslationSnapshot?.configuration.targetLanguage == .original ? "" : latestLiveTranslationText
        let preferCheckpoint: Bool
        if case .transcriptSaveFailed? = failure as? AppFailure {
            preferCheckpoint = false
        } else {
            preferCheckpoint = true
        }
        let recovery = archive?.recovery(
            transcript: transcript, output: output, isPartial: isPartial, preferCheckpoint: preferCheckpoint
        )
            ?? .init(archive: nil, transcript: transcript, output: output, isPartial: isPartial)
        recordingRecovery = recovery
        if !recovery.transcript.isEmpty { liveTranslationSnapshot?.transcriptText = recovery.transcript }
        if !recovery.output.isEmpty { liveTranslationSnapshot?.translatedText = recovery.output }
    }

    private func removeDeliveredArchive(_ archive: TranscriptArchive?) {
        do {
            try archive?.removeAfterDelivery()
        } catch {
            record(error.localizedDescription, level: .warning)
        }
    }

    private func markArchiveHandled(_ archive: TranscriptArchive?) {
        do {
            try archive?.markHandled()
        } catch {
            record(error.localizedDescription, level: .warning)
        }
    }

    private func finishRecordingAndProcess(interruption: AppFailure?) async throws {
        guard isRecording else {
            throw AppFailure.recordingNotActive
        }

        isRecording = false
        stopMicrophoneSignalMonitoring()
        isProcessing = true
        dictationAudio = nil
        let previewTask = dictationPreviewTask
        dictationPreviewTask = nil
        previewTask?.cancel()
        latestWhisperText = liveDictationText
        liveDictationText = ""
        dictationPreviewUnavailable = false

        defer {
            isProcessing = false
            if case .error = status {
                // Preserve the current error status until the next successful run.
            } else {
                status = .idle
            }
        }

        audioCaptureService.onAudioLevel = nil
        audioCaptureService.onSamples = nil
        audioLevel = -160
        status = .transcribing
        let stoppedRecording = Result { try audioCaptureService.stopRecording() }
        // Let a cancelled draft decode release the recognizer before the final pass.
        await previewTask?.value
        if let interruption { throw interruption }
        let recording = try stoppedRecording.get()
        record(
            "Recording finished: \(recording.url.lastPathComponent) (\(String(format: "%.2f", recording.durationSeconds))s).",
            level: .info
        )
        guard recording.durationSeconds > 0.05 else {
            record("Rejecting recording as empty due to duration threshold.", level: .warning)
            throw AppFailure.emptySpeech
        }

        updateModelAvailability(.whisper, to: .processing)
        let speechModelID = settings.whisperModelID
        record("\(selectedSpeechModelTitle) is transcribing \(recording.url.lastPathComponent).", level: .info)
        let transcription = try await speechRecognizer.transcribe(audioURL: recording.url)
        updateModelAvailability(.whisper, to: .ready)
        transcriptModelID = speechModelID
        latestWhisperText = transcription.text
        try dictationArchive?.saveTranscript(transcription.text)
        record(
            "Transcribed \(String(format: "%.2f", transcription.latency.secondsValue))s audio. textLength=\(transcription.text.count).",
            level: .info
        )
        record("Transcribed text: \(transcription.text)", level: .info)

        let finalText: String
        if settings.qwenEnabled {
            updateModelAvailability(.qwen, to: .processing)
            status = .rewriting
            record("Starting rewrite. sourceLength=\(transcription.text.count).", level: .info)
            do {
                let rewrite = try await textRewriter.rewrite(
                    inputText: transcription.text,
                    locale: Locale(identifier: "ru_RU"),
                    mode: .aggressive
                )
                updateModelAvailability(.qwen, to: .ready)
                record(
                    "Rewriter finished in \(String(format: "%.2f", rewrite.latency.secondsValue))s. rewrittenLength=\(rewrite.rewrittenText.count).",
                    level: .info
                )
                finalText = rewrite.rewrittenText
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                updateModelAvailability(.qwen, to: .failed(message))
                record("Rewrite fallback: \(message)", level: .warning)
                finalText = transcription.text
            }
        } else {
            // Dictation rewriting is disabled, so paste the transcription as captured.
            record("Qwen disabled, skipping rewrite.", level: .info)
            finalText = transcription.text
        }
        latestQwenText = finalText
        if settings.qwenEnabled { try dictationArchive?.saveOutput(finalText) }

        status = .pasting
        try await Task.sleep(for: .milliseconds(settings.pasteDelayMs))
        let insertResult = try textInjector.insert(text: finalText)
        removeDeliveredArchive(dictationArchive)
        dictationArchive = nil
        lastSnapshot = DictationSnapshot(
            sourceText: transcription.text,
            rewrittenText: finalText,
            insertMethod: insertResult.method,
            finishedAt: Date()
        )
        record("Inserted text using \(insertResult.method.rawValue).", level: .info)
        refreshCachedModelAvailability()
        refreshStorageSnapshot()
    }

    private func installHotkey() {
        do {
            hotkeyMonitor.onPress = { [weak self] in
                Task { @MainActor in
                    self?.hotkeyPressed()
                }
            }
            hotkeyMonitor.onRelease = { [weak self] in
                Task { @MainActor in
                    self?.hotkeyReleased()
                }
            }
            try hotkeyMonitor.register(settings.hotkey)
            record("Registered hotkey \(settings.hotkey.readableName).", level: .info)
        } catch {
            handle(error)
        }
    }

    private func syncLaunchAtLogin() {
        do {
            try launchAtLoginService.setEnabled(settings.launchAtLogin)
        } catch {
            record("Launch at login update failed: \(error.localizedDescription)", level: .warning)
        }
    }

    private func promptForLaunchAtLoginIfNeeded() {
        guard settings.didPromptLaunchAtLogin == false else { return }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            NSApp.activate(ignoringOtherApps: true)

            let alert = NSAlert()
            alert.messageText = "Launch QwenWhisper at login?"
            alert.informativeText = "QwenWhisper works best as a menu bar utility that starts with macOS."
            alert.addButton(withTitle: "Enable")
            alert.addButton(withTitle: "Not now")
            alert.alertStyle = .informational

            let response = alert.runModal()
            settings.didPromptLaunchAtLogin = true

            if response == .alertFirstButtonReturn {
                settings.launchAtLogin = true
                record("User enabled launch at login from first-run prompt.", level: .info)
            } else {
                record("User skipped launch at login from first-run prompt.", level: .info)
            }

            saveSettings()
        }
    }

    private func promptForAccessibilityIfNeeded() {
        Task { @MainActor in
            // Give the run loop a moment to finish launching before prompting.
            try? await Task.sleep(for: .milliseconds(600))
            // prompt:true shows the standard macOS system dialog if not yet trusted,
            // and returns immediately (true) if already trusted — no extra alert needed.
            accessibilityAuthorized = permissionManager.isAccessibilityTrusted(prompt: true)
            record("Accessibility check at launch: granted=\(accessibilityAuthorized)", level: .info)
        }
    }

    private func wireServices() {
        diagnostics = logger.entries
    }

    private func refreshCachedModelAvailability() {
        Task {
            await refreshDownloadedGigaAM()
        }
    }

    func refreshStorageSnapshot() {
        Task {
            storageSnapshot = await StorageService.snapshot()
        }
    }

    func updateModelAvailability(_ kind: ModelKind, to state: ModelAvailability.State) {
        switch kind {
        case .whisper:
            modelAvailability.whisper = state
        case .qwen:
            modelAvailability.qwen = state
        }
    }

    private func preloadWhisperInBackground() {
        let currentSettings = settings
        Task {
            await modelRuntime.preloadWhisperIfCached(
                settings: currentSettings,
                progress: { @Sendable [weak self] state in
                    Task { @MainActor in
                        guard let self, self.settings.whisperModelID == currentSettings.whisperModelID,
                              !self.isManagingSpeechModel else { return }
                        self.updateModelAvailability(.whisper, to: state)
                    }
                }
            )
            // Sync cached state in case preload changed availability.
            let availability = await modelRuntime.cachedAvailability(settings: currentSettings)
            guard settings.whisperModelID == currentSettings.whisperModelID, !isManagingSpeechModel else { return }
            if case .failed = modelAvailability.whisper {
                modelAvailability.downloadedGigaAM = availability.downloadedGigaAM
                return
            }
            modelAvailability.whisper = availability.whisper
            modelAvailability.downloadedGigaAM = availability.downloadedGigaAM
        }
    }

    private func preloadQwenInBackground() {
        let currentSettings = settings
        Task {
            await modelRuntime.preloadQwenIfCached(
                settings: currentSettings,
                progress: { @Sendable [weak self] state in
                    Task { @MainActor in self?.updateModelAvailability(.qwen, to: state) }
                }
            )
            // Sync cached state after preload completes.
            let availability = await modelRuntime.cachedAvailability(settings: currentSettings)
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Only update Qwen slot to avoid overwriting Whisper preload progress.
                guard self.settings.qwenModelID == currentSettings.qwenModelID,
                      !self.isManagingSpeechModel else { return }
                self.modelAvailability.qwen = availability.qwen
                self.modelAvailability.hasTextModelOnDisk = availability.hasTextModelOnDisk
            }
        }
    }

    private func record(_ message: String, level: DiagnosticsEntry.Level) {
        switch level {
        case .info:
            logger.info(message)
        case .warning:
            logger.warning(message)
        case .error:
            logger.error(message)
        }
        diagnostics = logger.entries
    }

    private func requireMicrophone() throws {
        refreshMicrophoneAvailability()
        guard microphoneAvailable else { throw AppFailure.microphoneUnavailable }
    }

    private func startMicrophoneSignalMonitoring() {
        stopMicrophoneSignalMonitoring()
        lastAudibleMicrophoneInput = .now
        microphoneSignalTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, let lastInput = self.lastAudibleMicrophoneInput else { return }
                if !self.microphoneHasNoSignal, lastInput.duration(to: .now) >= .seconds(3) {
                    self.microphoneHasNoSignal = true
                }
            }
        }
    }

    private func stopMicrophoneSignalMonitoring() {
        microphoneSignalTask?.cancel()
        microphoneSignalTask = nil
        lastAudibleMicrophoneInput = nil
        if microphoneHasNoSignal { microphoneHasNoSignal = false }
    }

    private func receiveAudioLevel(_ level: Float) {
        guard level.isFinite else { return }
        audioLevel = level
        if lastAudibleMicrophoneInput != nil, level > LiveAudioCaptureSupport.minimumAudibleLevel {
            lastAudibleMicrophoneInput = .now
            if microphoneHasNoSignal { microphoneHasNoSignal = false }
        }
    }

    private func handle(_ error: Error) {
        if (error as? AppFailure) == .microphoneUnavailable { microphoneAvailable = false }
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        status = .error(message)
        refreshCachedModelAvailability()
        DiagnosticTrace.write("AppController.handle errorType=\(String(describing: type(of: error))) message=\(message)")
        record(message, level: .error)

        // When microphone is denied macOS won't show the dialog again —
        // open System Settings so the user can toggle it there.
        if let failure = error as? AppFailure, failure == .microphoneDenied {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    enum ModelKind {
        case whisper
        case qwen
    }
}

/// Thread-safe weak reference holder used to break retain cycles in @Sendable closures
/// that need to call back to AppController after it is initialised.
final class WeakBox<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init() {}
}
