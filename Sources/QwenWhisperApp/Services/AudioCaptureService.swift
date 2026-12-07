import AVFoundation
import Foundation

@MainActor
final class AudioCaptureService: AudioCapturing {
    struct Recording: Sendable {
        let url: URL
        let durationSeconds: TimeInterval
    }

    var onAudioLevel: ((Float) -> Void)?
    var onSamples: (@Sendable ([Float]) -> Void)?

    private let capture = MicrophoneLiveCaptureService()
    private let fileManager: FileManager
    private let recordingsDirectory: URL
    private var writer: DictationAudioWriter?
    private var stopTask: Task<Void, Never>?

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.recordingsDirectory = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QwenWhisper/Recordings", isDirectory: true)
    }

    func startRecording(maxDuration: Duration, onMaxDurationReached: @escaping @Sendable () -> Void) throws {
        guard writer == nil else { throw AppFailure.alreadyBusy }
        try fileManager.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        let url = recordingsDirectory.appending(path: "\(UUID().uuidString).caf")
        let writer = try DictationAudioWriter(url: url)
        let sendPreviewSamples = onSamples
        capture.onSamples = { samples in
            writer.append(samples)
            sendPreviewSamples?(samples)
        }
        capture.onAudioLevel = { [weak self] level in
            Task { @MainActor in
                guard let self, self.writer === writer else { return }
                self.onAudioLevel?(level)
            }
        }
        do {
            try capture.start()
        } catch {
            capture.onSamples = nil
            capture.onAudioLevel = nil
            _ = try? writer.finish()
            try? fileManager.removeItem(at: url)
            throw error
        }
        self.writer = writer
        stopTask = Task {
            try? await Task.sleep(for: maxDuration)
            guard !Task.isCancelled else { return }
            onMaxDurationReached()
        }
        DiagnosticTrace.write("AudioCaptureService started recording to \(url.path).")
    }

    func stopRecording() throws -> Recording {
        guard let writer else { throw AppFailure.recordingNotActive }
        stopTask?.cancel()
        stopTask = nil
        capture.stop()
        capture.onSamples = nil
        capture.onAudioLevel = nil
        self.writer = nil
        let recording = try writer.finish()
        DiagnosticTrace.write("AudioCaptureService saved \(recording.durationSeconds)s to \(recording.url.lastPathComponent).")
        return recording
    }

    func cancelRecording() {
        _ = try? stopRecording()
    }
}

/// Writes the same mono 16 kHz PCM used by the live decoder to the final CAF.
/// The serial queue owns the audio file so microphone callbacks don't perform disk I/O.
final class DictationAudioWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "qwenwhisper.dictation.file", qos: .userInitiated)
    private let url: URL
    private var file: AVAudioFile?
    private var framesWritten: Int64 = 0
    private var failure: (any Error)?

    init(url: URL) throws {
        self.url = url
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: LiveAudioCaptureSupport.targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async {
            guard let file = self.file, self.failure == nil else { return }
            let frameCount = AVAudioFrameCount(samples.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount),
                  let channel = buffer.floatChannelData?.pointee else {
                self.failure = AppFailure.transcriptionFailed("Could not allocate a recording buffer.")
                return
            }
            buffer.frameLength = frameCount
            samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
            do {
                try file.write(from: buffer)
                self.framesWritten += Int64(frameCount)
            } catch {
                self.failure = error
            }
        }
    }

    func finish() throws -> AudioCaptureService.Recording {
        try queue.sync {
            file = nil
            if let failure { throw failure }
            return .init(url: url, durationSeconds: Double(framesWritten) / LiveAudioCaptureSupport.targetSampleRate)
        }
    }
}
