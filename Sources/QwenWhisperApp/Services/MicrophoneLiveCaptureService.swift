import AVFoundation
import Foundation

final class MicrophoneLiveCaptureService: NSObject, LiveAudioCapturing, @unchecked Sendable {
    var onAudioLevel: (@Sendable (Float) -> Void)?
    var onSamples: (@Sendable ([Float]) -> Void)?

    private var engine: AVAudioEngine?
    private var downsampler: LivePCMDownsampler?
    private var activeSamplesHandler: (@Sendable ([Float]) -> Void)?

    func start(onFailure _: @escaping @Sendable (AppFailure) -> Void = { _ in }) throws {
        guard engine == nil else {
            throw AppFailure.alreadyBusy
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AppFailure.transcriptionFailed("No microphone audio format is available.")
        }
        let downsampler = LivePCMDownsampler()
        let onSamples = self.onSamples
        let onAudioLevel = self.onAudioLevel

        inputNode.installTap(onBus: 0, bufferSize: 2_048, format: inputFormat) { buffer, _ in
            let samples = downsampler.convert(buffer)
            guard !samples.isEmpty else { return }
            onSamples?(samples)
            onAudioLevel?(LiveAudioCaptureSupport.audioLevel(for: samples))
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            engine.stop()
            throw error
        }
        self.engine = engine
        self.downsampler = downsampler
        activeSamplesHandler = onSamples
    }

    func stop() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let tail = downsampler?.finish(), !tail.isEmpty { activeSamplesHandler?(tail) }
        self.engine = nil
        downsampler = nil
        activeSamplesHandler = nil
    }

}
