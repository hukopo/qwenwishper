import AppKit
import SwiftUI

struct FloatingStatusView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var state: PanelState
    let onErrorTapped: () -> Void

    @State private var barLevels: [Float] = [0.15, 0.25, 0.2, 0.3, 0.15]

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
            .task(id: controller.status == .recording || controller.status.isLive) {
                guard controller.status == .recording || controller.status.isLive else { return }
                while !Task.isCancelled {
                    let rawLevel = controller.audioLevel
                    let normalized = Float(max(0, min(1, Double((rawLevel + 50) / 50))))
                    barLevels = (0 ..< 5).map { _ in
                        max(0.06, min(1.0, normalized + Float.random(in: -0.3 ... 0.3)))
                    }
                    try? await Task.sleep(for: .milliseconds(80))
                }
            }
    }

    @ViewBuilder
    private var mainContent: some View {
        if case .error(let message) = controller.status, let recovery = controller.recordingRecovery {
            recoveryView(recovery, message: message)
        } else if let resultText = state.resultText {
            resultView(resultText)
        } else if controller.status == .recording {
            liveDictationView
        } else {
            pipelineContent
        }
    }

    private func recoveryView(_ recovery: RecordingRecovery, message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(recovery.isPartial ? "Partial result" : "Saved result", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                Spacer()
                Button("Close", action: onErrorTapped)
            }
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)

            if recovery.transcript.isEmpty && recovery.output.isEmpty {
                Text("No text was recognized before the interruption.")
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                    .font(.callout)
            } else {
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
                Text(controller.dictationPreviewUnavailable ? "Live preview unavailable" : "Live transcript")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Text(controller.selectedSpeechModelTitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            if controller.liveDictationText.isEmpty {
                Text(controller.dictationPreviewUnavailable ? "Recording audio…" : "Listening…")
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
            HStack(spacing: 10) {
                audioBars
                Text(liveText)
                    .font(.system(size: 12))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .truncationMode(.head)
                    .frame(width: 183, alignment: .leading)
            }
        case .transcribing, .pasting, .rewriting:
            ProgressView()
                .tint(.white)
                .scaleEffect(0.8)
                .frame(width: 18, height: 18)
        case .error:
            Image(systemName: "exclamationmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
        default:
            Color.clear
                .frame(width: 18, height: 18)
        }
    }

    private var liveText: String {
        guard controller.latestLiveTranslationText.isEmpty else { return controller.latestLiveTranslationText }
        return controller.status == .loadingModels ? "Loading model…" : "Listening…"
    }

    private var audioBars: some View {
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(0 ..< 5, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.white)
                    .frame(width: 3, height: max(3, CGFloat(barLevels[i]) * 20))
                    .animation(.easeInOut(duration: 0.1), value: barLevels[i])
            }
        }
        .frame(width: 27, height: 20)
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
