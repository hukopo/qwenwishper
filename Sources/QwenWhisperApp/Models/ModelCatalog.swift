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
        ModelPreset(
            kind: .qwen,
            title: "Qwen3.5 0.8B OptiQ",
            modelID: "mlx-community/Qwen3.5-0.8B-OptiQ-4bit",
            description: "Same small model, smarter quantization: sensitive layers kept at 8-bit.",
            recommendedFor: "Better cleanup at almost the same speed",
            estimatedWeightBytes: 865_990_111,
            estimatedDownloadBytes: 886_129_146
        ),
        ModelPreset(
            kind: .qwen,
            title: "Qwen3.5 2B OptiQ",
            modelID: "mlx-community/Qwen3.5-2B-OptiQ-4bit",
            description: "2B with sensitivity-aware quantization. Closer to full-precision quality.",
            recommendedFor: "Rewrite quality over speed",
            estimatedWeightBytes: 2_243_044_840,
            estimatedDownloadBytes: 2_263_194_536
        ),
        ModelPreset(
            kind: .qwen,
            title: "Qwen3.5 4B",
            modelID: "mlx-community/Qwen3.5-4B-4bit",
            description: "Best quality here. Slower; needs ~4 GB of free memory.",
            recommendedFor: "Long texts and translation quality",
            estimatedWeightBytes: 3_034_300_695,
            estimatedDownloadBytes: 3_061_130_647
        ),
    ]
}
