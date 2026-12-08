import Foundation

struct TranscriptArchive: Sendable {
    let directory: URL

    var transcriptURL: URL { directory.appending(path: "Transcript.txt") }
    var outputURL: URL { directory.appending(path: "Output.txt") }
    private var handledURL: URL { directory.appending(path: ".handled") }

    static func create(in root: URL) -> Self {
        let date = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
        let directory = root.appending(path: "\(date)-\(UUID().uuidString)", directoryHint: .isDirectory)
        return .init(directory: directory)
    }

    func saveTranscript(_ text: String) throws { try save(text, at: transcriptURL) }
    func saveOutput(_ text: String) throws { try save(text, at: outputURL) }
    func markHandled() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try Data().write(to: handledURL, options: .atomic)
    }

    func removeAfterDelivery() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    func recovery(
        transcript: String = "", output: String = "", isPartial: Bool = true, preferCheckpoint: Bool = false
    ) -> RecordingRecovery {
        func recovered(_ current: String, from url: URL) -> String {
            if preferCheckpoint || current.isEmpty {
                let persisted = read(url)
                if !persisted.isEmpty { return persisted }
            }
            return current
        }

        return .init(
            archive: self,
            transcript: recovered(transcript, from: transcriptURL),
            output: recovered(output, from: outputURL),
            isPartial: isPartial
        )
    }

    static func latestUnfinished(in root: URL) -> RecordingRecovery? {
        let fm = FileManager.default
        let directories = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for directory in directories.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            let archive = Self(directory: directory)
            guard !fm.fileExists(atPath: archive.handledURL.path) else { continue }
            let recovery = archive.recovery()
            if !recovery.transcript.isEmpty || !recovery.output.isEmpty { return recovery }
        }
        return nil
    }

    private func save(_ text: String, at url: URL) throws {
        guard !text.isEmpty else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            throw AppFailure.transcriptSaveFailed(error.localizedDescription)
        }
    }

    private func read(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }
}

struct RecordingRecovery: Sendable {
    var archive: TranscriptArchive?
    var transcript: String
    var output: String
    var isPartial: Bool = true
}
