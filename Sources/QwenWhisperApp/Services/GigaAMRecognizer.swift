import AVFoundation
import Foundation
import SherpaOnnx

/// Owns a native recognizer and serializes the C API calls made with it.
final class GigaAMRecognizer: @unchecked Sendable {
    static let sampleRate = 16_000
    static let chunkSize = 20 * sampleRate

    private let handle: OpaquePointer
    private let lock = NSLock()

    init(directory: URL) throws {
        let modelPath = directory.appending(path: GigaAMModel.modelFilename).path
        let tokensPath = directory.appending(path: GigaAMModel.tokensFilename).path
        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = Int32(Self.sampleRate)
        config.feat_config.feature_dim = 64
        config.model_config.num_threads = 3
        let handle = modelPath.withCString { model in
            tokensPath.withCString { tokens in
                config.model_config.nemo_ctc.model = model
                config.model_config.tokens = tokens
                return SherpaOnnxCreateOfflineRecognizer(&config)
            }
        }
        guard let handle else {
            throw AppFailure.transcriptionFailed("Could not load GigaAM.")
        }
        self.handle = handle
    }

    deinit { SherpaOnnxDestroyOfflineRecognizer(handle) }

    func transcribe(audioURL: URL) throws -> TranscriptionResultPayload {
        let startedAt = ContinuousClock.now
        // The recorder writes mono 16 kHz PCM. AVAudioFile handles both its CAF and WAV files.
        let file = try AVAudioFile(forReading: audioURL)
        guard file.processingFormat.sampleRate == Double(Self.sampleRate),
              file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(Self.chunkSize)
              ) else {
            throw AppFailure.transcriptionFailed("GigaAM expects mono audio at 16 kHz.")
        }

        var parts: [String] = []
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?.pointee else { break }
            let frames = UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))
            let length = file.framePosition < file.length ? Self.chunkBoundary(in: frames) : frames.count
            let text = try decode(Array(frames.prefix(length)))
            if !text.isEmpty { parts.append(text) }
            file.framePosition -= Int64(frames.count - length)
        }

        guard !parts.isEmpty else { throw AppFailure.emptySpeech }
        return .init(text: parts.joined(separator: " "), latency: startedAt.duration(to: .now), audioURL: audioURL)
    }

    // Look for a quiet boundary in the final second of a full window.
    static func chunkBoundary(in samples: UnsafeBufferPointer<Float>) -> Int {
        let limit = min(samples.count, chunkSize)
        let frame = sampleRate / 10
        guard limit == chunkSize else { return limit }
        var boundary = limit
        var lowestEnergy = Float.infinity
        for end in stride(from: limit, to: limit - sampleRate, by: -frame) {
            let energy = samples[(end - frame)..<end].reduce(Float.zero) { $0 + $1 * $1 }
            if energy < lowestEnergy {
                lowestEnergy = energy
                boundary = end
            }
        }
        return boundary
    }

    func decode(_ samples: [Float]) throws -> String {
        guard samples.count >= Self.sampleRate / 20 else { return "" }
        return try lock.withLock {
            guard let stream = SherpaOnnxCreateOfflineStream(handle) else {
                throw AppFailure.transcriptionFailed("Could not create a GigaAM decoding stream.")
            }
            defer { SherpaOnnxDestroyOfflineStream(stream) }
            SherpaOnnxAcceptWaveformOffline(stream, Int32(Self.sampleRate), samples, Int32(samples.count))
            SherpaOnnxDecodeOfflineStream(handle, stream)
            guard let result = SherpaOnnxGetOfflineStreamResult(stream) else {
                throw AppFailure.transcriptionFailed("GigaAM returned no recognition result.")
            }
            defer { SherpaOnnxDestroyOfflineRecognizerResult(result) }
            return result.pointee.text.map { String(cString: $0).collapsingWhitespace() } ?? ""
        }
    }
}
