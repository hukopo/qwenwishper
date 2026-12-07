import AppKit
import SwiftUI

struct FloatingStatusView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var state: PanelState
    let onErrorTapped: () -> Void

    var body: some View {
        mainContent
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(pillBackground)
            .onTapGesture {
                if case .error = controller.status, controller.recordingRecovery == nil { onErrorTapped() }
            }
            .scaleEffect(x: 1, y: state.isVisible ? 1 : 0.01, anchor: .center)
            .opacity(state.isVisible ? 1 : 0)
            .animation(.spring(duration: 0.2, bounce: 0.1), value: state.isVisible)
    }

    @ViewBuilder
    private var mainContent: some View {
        if case .error(let message) = controller.status, let recovery = controller.recordingRecovery {
            recoveryView(recovery, message: message)
        } else if let resultText = state.resultText {
            resultView(resultText)
        } else if controller.status == .recording {
            if controller.settings.liveDictationPreviewEnabled {
                liveDictationView
            } else {
                DictationWaveform(controller: controller)
            }
        } else {
            pipelineContent
        }
    }

    private func recoveryView(_ recovery: RecordingRecovery, message: String) -> some View {
        let hasText = !recovery.transcript.isEmpty || !recovery.output.isEmpty
        let title = recovery.isPartial ? "Partial result" : "Saved result"
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(hasText ? title : message, systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .lineLimit(2)
                Spacer()
                Button("Close", action: onErrorTapped)
            }
            if !hasText {
                Text("No text was recognized before the interruption.")
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                    .font(.callout)
            } else {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                VStack(alignment: .leading, spacing: 8) {
                    if !recovery.transcript.isEmpty {
                        recoveredText("Transcript", text: recovery.transcript)
                    }
                    if !recovery.output.isEmpty, recovery.output != recovery.transcript {
                        recoveredText("Output", text: recovery.output)
                    }
                }
                .frame(maxHeight: .infinity)
            }

        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .frame(width: 430, height: 254, alignment: .topLeading)
        .preferredColorScheme(.dark)
        .foregroundStyle(.white)
    }

    private func recoveredText(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.caption.weight(.semibold))
                Spacer()
                Button("Copy Text") { copy(text) }
                    .controlSize(.small)
                    .accessibilityLabel("Copy \(title.lowercased())")
            }
            ViewThatFits(in: .vertical) {
                Text(text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    Text(text)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(9)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }

    private var liveDictationView: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                audioBars
                Text(dictationHeader)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(controller.microphoneHasNoSignal ? Color.orange : .white)
                Spacer()
                Text(controller.selectedSpeechModelTitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            if controller.liveDictationText.isEmpty {
                Text(dictationPlaceholder)
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    Text(controller.liveDictationText)
                        .font(.system(size: 14))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.bottom)
                .scrollIndicators(.hidden)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .frame(width: 398, height: 92)
    }

    private var dictationHeader: String {
        if controller.microphoneHasNoSignal { return "No sound from microphone" }
        return controller.dictationPreviewUnavailable ? "Live preview unavailable" : "Live transcript"
    }

    private var dictationPlaceholder: String {
        if controller.microphoneHasNoSignal { return "Check mute and the input level." }
        return controller.dictationPreviewUnavailable ? "Recording audio…" : "Listening…"
    }

    private func resultView(_ text: String) -> some View {
        HStack(spacing: 10) {
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.white)
                .lineLimit(2)
                .frame(width: 190, alignment: .leading)

            Button {
                copy(text)
                state.isCopied = true
            } label: {
                Image(systemName: state.isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(state.isCopied ? Color.green : .white)
                    .frame(width: 20, height: 20)
                    .animation(.easeInOut(duration: 0.15), value: state.isCopied)
            }
            .buttonStyle(.plain)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @ViewBuilder
    private var pipelineContent: some View {
        switch controller.status {
        case .loadingModels, .liveCapturing, .liveTranscribing, .liveTranslating:
            compactCapture(liveText)
        case .transcribing, .pasting, .rewriting:
            ProgressView()
                .tint(.white)
                .scaleEffect(0.8)
                .frame(width: 18, height: 18)
        case .error(let message):
            Label {
                Text(message)
                    .lineLimit(2)
                    .frame(width: 181, alignment: .leading)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
        default:
            Color.clear
                .frame(width: 18, height: 18)
        }
    }

    private var liveText: String {
        guard controller.latestLiveTranslationText.isEmpty else { return controller.latestLiveTranslationText }
        if controller.microphoneHasNoSignal { return "" }
        return controller.status == .loadingModels ? "Loading model…" : "Listening…"
    }

    private func compactCapture(_ text: String) -> some View {
        HStack(spacing: 10) {
            audioBars
            VStack(alignment: .leading, spacing: 2) {
                if controller.microphoneHasNoSignal {
                    Text("No sound from microphone")
                        .fontWeight(.semibold)
                        .foregroundStyle(.orange)
                }
                Text(text.isEmpty ? "Check mute and the input level." : text)
                    .foregroundStyle(.white)
                    .lineLimit(controller.microphoneHasNoSignal ? 1 : 2)
                    .truncationMode(.head)
            }
            .font(.system(size: 12))
            .frame(width: 183, alignment: .leading)
        }
    }

    private var audioBars: some View {
        let normalized = LiveAudioCaptureSupport.meterLevel(for: controller.audioLevel)
        return HStack(alignment: .bottom, spacing: 3) {
            ForEach(0 ..< 5, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(controller.microphoneHasNoSignal ? Color.orange : .white)
                    .frame(width: 3, height: max(3, normalized * CGFloat(20 - abs(i - 2) * 4)))
                    .animation(.easeOut(duration: 0.08), value: normalized)
            }
        }
        .frame(width: 27, height: 20)
        .accessibilityHidden(true)
    }

    private var pillBackground: some View {
        let (bg, border) = pillColors
        return RoundedRectangle(cornerRadius: 12)
            .fill(bg)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(border, lineWidth: 1.5)
            )
            .shadow(color: border.opacity(0.5), radius: 6)
            .animation(.easeInOut(duration: 0.3), value: state.resultText != nil)
    }

    private var pillColors: (Color, Color) {
        if case .error = controller.status, controller.recordingRecovery != nil {
            return (.black.opacity(0.94), .red.opacity(0.8))
        }
        if state.resultText != nil {
            return (.black.opacity(0.85), Color.white.opacity(0.35))
        }
        if controller.status == .recording, !controller.settings.liveDictationPreviewEnabled {
            let border = controller.microphoneHasNoSignal ? Color.orange.opacity(0.85) : .white.opacity(0.16)
            return (Color(white: 0.18), border)
        }
        if controller.microphoneHasNoSignal {
            return (.black.opacity(0.9), .orange.opacity(0.85))
        }
        switch controller.status {
        case .error:
            return (.red.opacity(0.9), .red)
        case .rewriting:
            return (.black.opacity(0.85), Color(red: 0.6, green: 0.1, blue: 0.95))
        default:
            return (.black.opacity(0.85), .white.opacity(0.25))
        }
    }
}

private struct DictationWaveform: View {
    @ObservedObject var controller: AppController
    @State private var history = [CGFloat](repeating: 0, count: 40)

    var body: some View {
        let edgeDots = [CGFloat](repeating: 0, count: 4)
        let levels = edgeDots + history + edgeDots
        let silent = controller.microphoneHasNoSignal

        VStack(spacing: 3) {
            HStack(spacing: 5) {
                ForEach(levels.indices, id: \.self) { index in
                    let level = silent ? 0 : levels[index]
                    Capsule()
                        .fill(silent ? Color.orange.opacity(0.6) : .white.opacity(level > 0 ? 0.42 : 0.24))
                        .frame(width: 3, height: max(3, level * 28))
                }
            }
            .frame(height: 28)

            if silent {
                Text("No sound from microphone")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
            }
        }
        .frame(width: 398, height: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(silent ? "No sound from microphone" : "Recording audio")
        .task {
            while !Task.isCancelled {
                history.removeFirst()
                history.append(LiveAudioCaptureSupport.meterLevel(for: controller.audioLevel))
                try? await Task.sleep(for: .milliseconds(75))
            }
        }
    }
}
