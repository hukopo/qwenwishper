import AVFoundation
import CoreAudio
import Foundation

final class MicrophoneLiveCaptureService: NSObject, LiveAudioCapturing, @unchecked Sendable {
    var onAudioLevel: (@Sendable (Float) -> Void)?
    var onSamples: (@Sendable ([Float]) -> Void)?

    private var engine: AVAudioEngine?
    private var downsampler: LivePCMDownsampler?
    private var activeSamplesHandler: (@Sendable ([Float]) -> Void)?
    private var configurationObserver: NSObjectProtocol?

    static var isInputAvailable: Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown
    }

    func start(onFailure: @escaping @Sendable (AppFailure) -> Void) throws {
        guard engine == nil else {
            throw AppFailure.alreadyBusy
        }
        guard Self.isInputAvailable else { throw AppFailure.microphoneUnavailable }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AppFailure.microphoneUnavailable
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
            guard Self.isInputAvailable else { throw AppFailure.microphoneUnavailable }
            throw error
        }
        self.engine = engine
        self.downsampler = downsampler
        activeSamplesHandler = onSamples
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in
            // AVAudioEngine has already stopped. Leave teardown to the capture owner.
            Task.detached {
                onFailure(Self.isInputAvailable ? .microphoneInterrupted : .microphoneUnavailable)
            }
        }
    }

    func stop() {
        guard let engine else { return }
        removeConfigurationObserver()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let tail = downsampler?.finish(), !tail.isEmpty { activeSamplesHandler?(tail) }
        self.engine = nil
        downsampler = nil
        activeSamplesHandler = nil
    }

    deinit { removeConfigurationObserver() }

    private func removeConfigurationObserver() {
        guard let configurationObserver else { return }
        NotificationCenter.default.removeObserver(configurationObserver)
        self.configurationObserver = nil
    }
}
