import Foundation

struct ModelPreset: Identifiable, Equatable {
    enum Kind { case whisper, qwen }

    let kind: Kind
    let title: String
    let modelID: String
    let description: String
    let recommendedFor: String
    let estimatedWeightBytes: Int64
    let estimatedDownloadBytes: Int64

    var id: String { modelID }
}

enum ModelCatalog {
    static let defaultWhisperModelID = "small"
    static let defaultQwenModelID = "mlx-community/Qwen3.5-0.8B-4bit"

    static let whisperPresets: [ModelPreset] = [
        ModelPreset(
            kind: .whisper,
            title: "Whisper Base",
            modelID: "base",
            description: "Fastest and smallest. Weaker accuracy for Russian.",
            recommendedFor: "Low-latency dictation in quiet conditions",
            estimatedWeightBytes: 145_665_874,
            estimatedDownloadBytes: 149_484_585
        ),
        ModelPreset(
            kind: .whisper,
            title: "Whisper Small (Recommended)",
            modelID: "small",
            description: "Balanced speed and accuracy. Recommended for Russian dictation.",
            recommendedFor: "Everyday Russian dictation",
            estimatedWeightBytes: 483_964_882,
            estimatedDownloadBytes: 489_252_581
        ),
    ]

    static let speechPresets = whisperPresets + GigaAMModel.allCases.map(\.preset)

    static func speechModelTitle(_ id: String) -> String {
        speechPresets.first { $0.modelID == id }?.title ?? "Whisper (Custom)"
    }

    static func textModelTitle(_ id: String) -> String {
        if qwenPresets.contains(where: { $0.modelID == id }) { return "Qwen" }
        return id.split(separator: "/").last.map(String.init) ?? "Text model"
    }

    static let qwenPresets: [ModelPreset] = [
        ModelPreset(
            kind: .qwen,
            title: "Qwen3.5 0.8B (Recommended)",
            modelID: "mlx-community/Qwen3.5-0.8B-4bit",
            description: "Small and fast. Good enough for cleanup and live translation.",
            recommendedFor: "Everyday dictation and live translation",
            estimatedWeightBytes: 625_229_487,
            estimatedDownloadBytes: 652_027_143
        ),
        ModelPreset(
            kind: .qwen,
            title: "Qwen3.5 2B",
            modelID: "mlx-community/Qwen3.5-2B-4bit",
            description: "Better quality, a bit slower.",
            recommendedFor: "Rewrite quality over speed",
            estimatedWeightBytes: 1_722_271_785,
            estimatedDownloadBytes: 1_749_079_691
        ),
    ]
}
