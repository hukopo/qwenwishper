import Foundation
import HuggingFace

struct ModelDownloadPlan: Sendable {
    enum Request: Equatable, Sendable {
        case speech(String)
        case text(String)

        var title: String {
            switch self {
            case .speech(let id): ModelCatalog.speechPresets.first { $0.modelID == id }?.title ?? "Whisper \(id)"
            case .text(let id): ModelCatalog.qwenPresets.first { $0.modelID == id }?.title ?? id
            }
        }
    }

    let request: Request
    let files: [ModelDownloadFile]

    var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    var repositories: String {
        Set(files.map { $0.source.pathComponents.dropFirst().prefix(2).joined(separator: "/") })
            .sorted().joined(separator: ", ")
    }
    var weightBytes: Int64 {
        files.filter { file in
            file.filename.hasSuffix(".safetensors") || file.filename.hasSuffix(".onnx") || file.filename.hasSuffix("/weight.bin")
        }.reduce(0) { $0 + $1.size }
    }

    static func review(_ request: Request) async throws -> Self {
        switch request {
        case .speech(let id):
            if let gigaAM = GigaAMModel(rawValue: id) { return .init(request: request, files: gigaAM.assets) }
            let repository = try await ModelRepository("argmaxinc/whisperkit-coreml")
            let root = try await repository.entries()
            let folders = root.filter { $0.type == .directory }.map(\.path)
            let matches = folders.filter { $0.hasSuffix(id) }
            let preferred = matches.filter { $0.hasPrefix("openai") }
            guard let folder = ["openai_whisper-\(id)", id].first(where: folders.contains)
                    ?? (matches.count == 1 ? matches.first : preferred.count == 1 ? preferred.first : nil) else {
                throw AppFailure.modelDownloadFailed("Choose an available WhisperKit model variant.")
            }
            let bundled = try await repository.files(in: folder)
            let tokenizerFiles: Set<String> = ["tokenizer.json", "tokenizer_config.json"]
            if tokenizerFiles.isSubset(of: Set(bundled.map(\.filename))) {
                return .init(request: request, files: bundled)
            }
            let tokenizer = try await ModelRepository(whisperTokenizerRepository(for: folder))
            let support = try await tokenizer.files(extensions: [], names: ["config.json", "tokenizer.json", "tokenizer_config.json"])
                .map { file in
                    ModelDownloadFile(filename: "tokenizer/\(file.filename)", source: file.source, size: file.size, sha256: file.sha256)
                }
            guard tokenizerFiles.map({ "tokenizer/\($0)" }).allSatisfy(Set(support.map(\.filename)).contains) else {
                throw AppFailure.modelDownloadFailed("Whisper tokenizer files are missing.")
            }
            return .init(request: request, files: bundled + support)
        case .text(let id):
            let repository = try await ModelRepository(id)
            let files = try await repository.files(extensions: ["json", "safetensors", "jinja", "txt"])
            let fileNames = Set(files.map(\.filename))
            let required: Set<String> = ["config.json", "tokenizer.json", "tokenizer_config.json"]
            guard files.contains(where: { $0.filename.hasSuffix(".safetensors") }),
                  required.isSubset(of: fileNames) else {
                throw AppFailure.modelDownloadFailed("This repository does not contain a compatible MLX model.")
            }
            if let index = files.first(where: { $0.filename == ModelWeightIndex.filename }),
               index.size > ModelWeightIndex.maximumBytes {
                throw AppFailure.modelDownloadFailed("The MLX weight index exceeds 8 MB.")
            }
            return .init(request: request, files: files)
        }
    }

    static func whisperTokenizerRepository(for folder: String) -> String {
        let name = folder.lowercased()
        let variants = ["large-v3", "large-v2", "large-v1", "medium.en", "small.en", "base.en", "tiny.en", "medium", "small", "base", "tiny"]
        let variant = variants.first { name.contains($0) } ?? "large"
        return "openai/whisper-\(variant == "large-v1" ? "large" : variant)"
    }
}

struct ModelWeightIndex: Decodable {
    static let filename = "model.safetensors.index.json"
    static let maximumBytes = 8_000_000

    let weight_map: [String: String]

    static func isValid(in directory: URL, files: Set<String>) -> Bool {
        let url = directory.appending(path: filename)
        guard let length = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              length <= maximumBytes,
              let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(Self.self, from: data) else { return false }
        let weightFiles = files.filter { $0.hasSuffix(".safetensors") }
        return !index.weight_map.isEmpty && Set(index.weight_map.values).isSubset(of: weightFiles)
    }
}

private struct ModelRepository {
    let client = HubClient(host: URL(string: "https://huggingface.co")!, tokenProvider: .environment, cache: nil)
    let id: Repo.ID
    let revision: String

    init(_ name: String) async throws {
        guard let id = Repo.ID(rawValue: name) else {
            throw AppFailure.modelDownloadFailed("Enter a model ID in owner/name format.")
        }
        self.id = id
        guard let revision = try await client.getModel(id).sha else {
            throw AppFailure.modelDownloadFailed("The model revision could not be determined.")
        }
        self.revision = revision
    }

    func entries(in folder: String? = nil, recursive: Bool = false) async throws -> [Git.TreeEntry] {
        let pages = try await client.listAllTree(in: id, revision: revision, path: folder, recursive: recursive)
        var entries: [Git.TreeEntry] = []
        for try await page in pages { entries.append(contentsOf: page.items) }
        return entries
    }

    func files(in folder: String? = nil, extensions: Set<String>? = nil, names: Set<String> = []) async throws -> [ModelDownloadFile] {
        try await entries(in: folder, recursive: true).compactMap { entry in
            guard entry.type == .file else { return nil }
            let name = folder.map { String(entry.path.dropFirst($0.count + 1)) } ?? entry.path
            let pathExtension = URL(fileURLWithPath: name).pathExtension
            guard extensions?.contains(pathExtension) != false || names.contains(name) else { return nil }
            guard let bytes = entry.effectiveSize, bytes >= 0,
                  !name.hasPrefix("/"), !name.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
                throw AppFailure.modelDownloadFailed("The model file list is incomplete or invalid.")
            }
            let url = URL(string: "https://huggingface.co")!.appending(path: id.description)
                .appending(path: "resolve").appending(path: revision).appending(path: entry.path)
            return .init(filename: name, source: url, size: Int64(bytes), sha256: entry.lfs?.oid)
        }
    }
}

struct ModelTransfer: Equatable, Sendable {
    var downloadedBytes: Int64
    var totalBytes: Int64
    var currentFile: String? = nil

    var fraction: Double { totalBytes > 0 ? min(1, max(0, Double(downloadedBytes) / Double(totalBytes))) : 0 }

    static func sizeLabel(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }
}
