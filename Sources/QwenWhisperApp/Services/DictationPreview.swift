import Foundation

/// Hands PCM samples from the microphone tap to a single preview decoder.
final class DictationPreviewBuffer: @unchecked Sendable {
    private static let minimumFrames = Int(LiveAudioCaptureSupport.targetSampleRate * 0.55)
    // Limit how much audio is decoded repeatedly as new samples arrive.
    private static let windowFrames = Int(LiveAudioCaptureSupport.targetSampleRate * 12)
    private let lock = NSLock()
    private var frames: [Float] = []
    private var totalFrames = 0

    func append(_ samples: [Float]) {
        lock.withLock {
            frames.append(contentsOf: samples)
            totalFrames += samples.count
        }
    }

    func run(
        recognizer: any SpeechRecognizer,
        publish: @MainActor @Sendable (String) -> Void
    ) async throws {
        var lastFrame = 0
        var committedText = ""
        var activeDraft = ""
        var publishedText = ""

        while !Task.isCancelled {
            guard let update = nextWindow(since: lastFrame) else {
                try await Task.sleep(for: .milliseconds(90))
                continue
            }
            lastFrame = update.position
            let text = if LiveAudioCaptureSupport.audioLevel(for: update.samples) > -58 {
                try await recognizer.transcribePreview(samples: update.samples).collapsingWhitespace()
            } else {
                ""
            }
            try Task.checkCancellation()
            if !text.isEmpty { activeDraft = text }
            let draft = "\(committedText) \(activeDraft)".trimmingCharacters(in: .whitespacesAndNewlines)
            if update.isCommitted {
                committedText = draft
                activeDraft = ""
            }
            if draft != publishedText {
                publishedText = draft
                await publish(draft)
            }
        }
    }

    private func nextWindow(since position: Int) -> (samples: [Float], position: Int, isCommitted: Bool)? {
        lock.withLock {
            if frames.count >= Self.windowFrames {
                let boundary = frames.withUnsafeBufferPointer {
                    LiveAudioCaptureSupport.quietChunkBoundary(in: $0, limit: Self.windowFrames)
                }
                let window = Array(frames.prefix(boundary))
                frames.removeFirst(boundary)
                return (window, totalFrames - frames.count, true)
            }
            guard totalFrames - position >= Self.minimumFrames else { return nil }
            return (frames, totalFrames, false)
        }
    }
}
