import Foundation

struct ModelDownloadFile: Sendable {
    let filename: String
    let source: URL
    let size: Int64
    let sha256: String?
    var modelMetadata = Data()
    var installedSHA256: String? = nil

    var installedSize: Int64 { size + Int64(modelMetadata.count) }
}

enum GigaAMModel: String, CaseIterable, Sendable {
    case v3 = "gigaam-v3"
    case v4 = "gigaam-v4"

    static let modelFilename = "model.fp16.onnx"
    static let tokensFilename = "tokens.txt"

    var preset: ModelPreset {
        ModelPreset(
            kind: .whisper,
            title: self == .v3 ? "GigaAM v3 (FP16)" : "GigaAM v4 (FP16)",
            modelID: rawValue,
            description: self == .v3
                ? "Local Russian speech recognition with punctuation."
                : "Local Russian and English speech recognition with punctuation.",
            recommendedFor: self == .v3 ? "Russian dictation" : "Russian and English dictation",
            estimatedWeightBytes: assets[0].size,
            estimatedDownloadBytes: assets.reduce(0) { $0 + $1.size }
        )
    }

    var assets: [ModelDownloadFile] {
        switch self {
        case .v3:
            [
                .init(
                    filename: Self.modelFilename,
                    source: URL(string: "https://huggingface.co/Rose337/VRChatAdminToolsModels/resolve/a6770e87d868d1d1cf27825d00e10a0fc4d3171f/gigaam-v3-e2e-ctc/v3_e2e_ctc.fp16.onnx")!,
                    size: 443_438_383,
                    sha256: "9343dcfc4cb39e0564abbbc7120d1c2684a3194f52b400ebd03ce49a006a8918",
                    modelMetadata: Self.v3ModelMetadata,
                    installedSHA256: "1c217584ddb5b4b36f29c1daf3962fc9360aeb68ae69faf29cdcac872e1df75f"
                ),
                .init(
                    filename: Self.tokensFilename,
                    source: URL(string: "https://huggingface.co/nocmt/GigaAM-v3-E2E-CTC-int8-ONNX/resolve/0928919f7df949871b507e16497b9e8cff7d0c6b/tokens.txt")!,
                    size: 2_007,
                    sha256: "142de7570b3de5b3035ce111a89c228e80e6085273731d944093ddf24fa539cd"
                ),
            ]
        case .v4:
            [
                .init(
                    filename: Self.modelFilename,
                    source: URL(string: "https://huggingface.co/ai-babai/gigaam-v4-onnx/resolve/b383b237364db47ff2e0682cde51be5396c97b7b/ctc-e2e/model.fp16.onnx")!,
                    size: 487_691_905,
                    sha256: "4471c8b3b0c4001e3b566d3383a5e8c15bd4695ae1d7477296815a7aaeebb420"
                ),
                .init(
                    filename: Self.tokensFilename,
                    source: URL(string: "https://huggingface.co/ai-babai/gigaam-v4-onnx/resolve/b383b237364db47ff2e0682cde51be5396c97b7b/ctc-e2e/tokens.txt")!,
                    size: 843,
                    sha256: "c6a37fab667d53c37e66835c90083808daa116c3993c5e93ce518b5a3896de6e"
                ),
            ]
        }
    }

    // This pinned FP16 export has no ModelProto metadata. Add field 14 (metadata_props)
    // for sherpa-onnx's CTC loader without changing the ONNX graph or its weights.
    private static let v3ModelMetadata = Data([
        ("model_type", "EncDecCTCModel"), ("version", "1"), ("vocab_size", "257"),
        ("blank_id", "256"), ("subsampling_factor", "4"), ("normalize_type", ""), ("is_giga_am", "1"),
    ].flatMap { key, value -> [UInt8] in
        let entry = [10, UInt8(key.utf8.count)] + key.utf8 + [18, UInt8(value.utf8.count)] + value.utf8
        return [114, UInt8(entry.count)] + entry
    })

    func isDownloaded(at directory: URL) -> Bool {
        assets.allSatisfy { asset in
            let values = try? directory.appending(path: asset.filename)
                .resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            return values?.isRegularFile == true && values?.fileSize.map(Int64.init) == asset.installedSize
        }
    }
}
