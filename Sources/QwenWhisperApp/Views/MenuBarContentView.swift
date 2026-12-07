import SwiftUI

struct MenuBarContentView: View {
    @ObservedObject var controller: AppController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let liveConfiguration = controller.liveTranslationConfiguration
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack {
                    Image(systemName: controller.microphoneHasNoSignal ? "mic.slash" : controller.status.systemImage)
                    VStack(alignment: .leading) {
                        Text("QwenWhisper")
                            .font(.headline)
                        Text(controller.microphoneHasNoSignal ? "No sound from microphone" : controller.status.label)
                            .font(.caption)
                            .foregroundStyle(controller.microphoneHasNoSignal ? Color.orange : .secondary)
                    }
                }
                Spacer()
                HStack(spacing: 8) {
                    Button("Settings") {
                        openWindow(id: "settings")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    .keyboardShortcut(",")
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Diagnostics") {
                        openWindow(id: "diagnostics")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Quit") {
                        NSApplication.shared.terminate(nil)
                    }
                    .keyboardShortcut("q")
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Button(controller.isRecordingActive ? "Stop Recording" : "Start Recording") {
                    controller.toggleRecordingFromUI()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!controller.canToggleRecording)

                Button(controller.isLiveTranslationActive ? "Stop Live Translation" : "Start Live Translation") {
                    controller.toggleLiveTranslationFromUI()
                }
                .buttonStyle(.bordered)
                .disabled(!controller.canToggleLiveTranslation)

                Toggle("Hotkey starts live mode", isOn: Binding(
                    get: { controller.settings.hotkeyStartsLive },
                    set: {
                        controller.settings.hotkeyStartsLive = $0
                        controller.saveSettings()
                    }
                ))
                .toggleStyle(.checkbox)
                .disabled(!controller.canManageSpeechModels)

                Text("\(liveConfiguration.source.title) → \(liveConfiguration.targetLanguage.title) · \(liveConfiguration.translationEngineTitle)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                let hotkeyMode = controller.settings.hotkeyStartsLive ? "лайв-режим" : "диктовка"
                Text("\(controller.settings.hotkey.readableName) — \(hotkeyMode) / стоп · ⌘, — настройки · ⌘Q — выход")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            GroupBox("Permissions") {
                VStack(alignment: .leading, spacing: 6) {
                    if !controller.microphoneAvailable {
                        Label("Microphone unavailable", systemImage: "mic.slash")
                            .foregroundStyle(.orange)
                    } else {
                        Label(
                            controller.microphoneAuthorized ? "Microphone access granted" : "Microphone access required",
                            systemImage: controller.microphoneAuthorized ? "checkmark.circle.fill" : "xmark.circle"
                        )
                    }
                    Label(controller.screenCaptureAuthorized ? "Screen capture granted" : "Screen capture missing", systemImage: controller.screenCaptureAuthorized ? "checkmark.circle.fill" : "xmark.circle")
                    Label(controller.accessibilityAuthorized ? "Accessibility granted" : "Accessibility missing", systemImage: controller.accessibilityAuthorized ? "checkmark.circle.fill" : "xmark.circle")
                    Button("Refresh Permissions") {
                        controller.refreshPermissions(promptForAccessibility: true)
                    }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Models") {
                VStack(alignment: .leading, spacing: 6) {
                    ModelStatusRow(label: controller.selectedSpeechModelTitle, state: controller.modelAvailability.whisper) {
                        controller.reviewModelDownload(.whisper)
                    }
                    if let liveStatus = controller.liveTextModelStatus {
                        ModelStatusRow(label: "\(liveConfiguration.translationEngineTitle) · live translation", state: liveStatus, isRewriter: true)
                    } else if controller.settings.qwenEnabled {
                        ModelStatusRow(label: ModelCatalog.textModelTitle(controller.settings.qwenModelID), state: controller.modelAvailability.qwen, isRewriter: true) {
                            controller.reviewModelDownload(.qwen)
                        }
                    }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Texts") {
                VStack(alignment: .leading, spacing: 10) {
                    if let live = controller.liveTranslationSnapshot {
                        let configuration = live.configuration
                        if configuration.targetLanguage == .original || configuration.needsTextModel {
                            CopyableTextSection(title: "Live transcript · \(configuration.speechModelTitle)", text: live.transcriptText, minHeight: 70)
                        }
                        if configuration.targetLanguage != .original {
                            CopyableTextSection(
                                title: "Live translation · \(configuration.targetLanguage.title) · \(configuration.translationEngineTitle)",
                                text: live.translatedText, minHeight: 70
                            )
                        }
                    }
                    CopyableTextSection(title: controller.dictationTranscriptTitle, text: controller.latestWhisperText, minHeight: 70)
                    if controller.settings.qwenEnabled {
                        CopyableTextSection(title: "Dictation output", text: controller.latestQwenText, minHeight: 70)
                    }
                    if let snapshot = controller.lastSnapshot {
                        Text("Inserted via \(snapshot.insertMethod.rawValue)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            CopyableTextSection(title: "Recent Logs", text: controller.diagnosticsText, font: .caption.monospaced(), minHeight: 120)
        }
        .padding(14)
        .task {
            while !Task.isCancelled {
                controller.refreshMicrophoneAvailability()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

}

struct ModelStatusRow: View {
    let label: String
    let state: ModelAvailability.State
    var isRewriter = false
    var onRetry: (() -> Void)?

    /// Counts seconds elapsed while in .loading state — updated by an async task.
    @State private var loadingElapsed: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("\(label): \(stateLabel)")
                if (state == .idle || isFailed), let onRetry {
                    Button("Review download…") { onRetry() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }
            if case .downloading(let transfer) = state {
                ProgressView(value: transfer.fraction)
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 220)
                Text("\(ModelTransfer.sizeLabel(transfer.downloadedBytes)) / \(ModelTransfer.sizeLabel(transfer.totalBytes))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let file = transfer.currentFile {
                    Text(file)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } else if state == .checkingDownload {
                ProgressView().controlSize(.small)
            } else if state == .loading {
                ProgressView()
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 200)
                Text("Загрузка из кэша в память…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if state == .processing {
                ProgressView()
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 200)
            } else if case .failed(let message) = state {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        // Async ticker: increments loadingElapsed every second while in .loading state.
        // The task is automatically cancelled when isLoading flips to false.
        .task(id: isLoading) {
            guard isLoading else { return }
            loadingElapsed = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                loadingElapsed += 1
            }
        }
    }

    private var isLoading: Bool { state == .loading }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    private var stateLabel: String {
        switch state {
        case .idle:             return "not downloaded"
        case .checkingDownload: return "checking download size…"
        case .loading:          return "loading… \(loadingElapsed)s"
        case .processing:       return isRewriter ? "rewriting…" : "transcribing…"
        case .downloading(let progress): return "downloading \(Int(progress.fraction * 100))%"
        case .ready:            return "ready"
        case .failed:           return "failed"
        case .disabled:         return "disabled"
        }
    }
}
