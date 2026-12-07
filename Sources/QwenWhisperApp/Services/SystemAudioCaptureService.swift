import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

final class SystemAudioCaptureService: NSObject, SCStreamOutput, SCStreamDelegate, LiveAudioCapturing, @unchecked Sendable {
    var onAudioLevel: (@Sendable (Float) -> Void)?
    var onSamples: (@Sendable ([Float]) -> Void)?

    private let sampleHandlerQueue = DispatchQueue(label: "qwenwhisper.system-audio.samples")
    private let downsampler = LivePCMDownsampler()
    private var onFailure: (@Sendable (AppFailure) -> Void)?
    private var stream: SCStream?

    func start(onFailure: @escaping @Sendable (AppFailure) -> Void) async throws {
        guard stream == nil else {
            throw AppFailure.alreadyBusy
        }

        let content = try await SCShareableContent.current
        guard let display = content.displays.first else {
            throw AppFailure.transcriptionFailed("No display is available for system-audio capture.")
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.queueDepth = 1
        configuration.capturesAudio = true
        configuration.sampleRate = Int(LiveAudioCaptureSupport.targetSampleRate)
        configuration.channelCount = 1
        configuration.excludesCurrentProcessAudio = true

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleHandlerQueue)
        self.onFailure = onFailure
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async throws {
        guard let stream else { return }
        self.stream = nil
        do {
            try await stream.stopCapture()
        } catch {
            throw AppFailure.systemAudioInterrupted(error.localizedDescription)
        }
        sampleHandlerQueue.sync {
            let tail = downsampler.finish()
            if !tail.isEmpty { onSamples?(tail) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onFailure?(.systemAudioInterrupted(error.localizedDescription))
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .audio, sampleBuffer.isValid else { return }

        do {
            try sampleBuffer.withAudioBufferList { audioBufferList, _ in
                guard let description = sampleBuffer.formatDescription?.audioStreamBasicDescription,
                      let format = AVAudioFormat(
                          standardFormatWithSampleRate: description.mSampleRate,
                          channels: description.mChannelsPerFrame
                      ),
                      let pcmBuffer = AVAudioPCMBuffer(
                          pcmFormat: format,
                          bufferListNoCopy: audioBufferList.unsafePointer
                      )
                else {
                    return
                }

                let samples = downsampler.convert(pcmBuffer)
                guard !samples.isEmpty else { return }
                onSamples?(samples)
                onAudioLevel?(LiveAudioCaptureSupport.audioLevel(for: samples))
            }
        } catch {
            DiagnosticTrace.write("SystemAudioCaptureService sample conversion failed: \(error.localizedDescription)")
        }
    }
}
