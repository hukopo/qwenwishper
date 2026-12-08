@preconcurrency import AVFoundation
import Foundation

enum LiveAudioCaptureSupport {
    static let targetSampleRate = 16_000.0
    static let minimumAudibleLevel: Float = -58

    static func meterLevel(for decibels: Float) -> CGFloat {
        let fullLevel: Float = -12
        return CGFloat(min(1, max(0, (decibels - minimumAudibleLevel) / (fullLevel - minimumAudibleLevel))))
    }
    static let transcriptionWindowFrames = Int(targetSampleRate) * 20

    static func makeTargetFormat() -> AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        )!
    }

    static func audioLevel(for samples: [Float]) -> Float {
        guard !samples.isEmpty else { return -160 }
        let rms = sqrt(samples.reduce(0) { $0 + ($1 * $1) } / Float(samples.count))
        guard rms > 0 else { return -160 }
        return max(-160, 20 * log10(rms))
    }

    // Cut a full window at the quietest 100 ms boundary within its final second.
    static func quietChunkBoundary(in samples: UnsafeBufferPointer<Float>, limit: Int) -> Int {
        let frame = Int(targetSampleRate / 10)
        guard samples.count >= limit, limit >= Int(targetSampleRate) else { return min(samples.count, limit) }
        var boundary = limit
        var lowestEnergy = Float.infinity
        for end in stride(from: limit, to: limit - Int(targetSampleRate), by: -frame) {
            let energy = samples[(end - frame)..<end].reduce(Float.zero) { $0 + $1 * $1 }
            if energy < lowestEnergy {
                lowestEnergy = energy
                boundary = end
            }
        }
        return boundary
    }
}

final class LivePCMDownsampler {
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var lastInputSignature = ""

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        lock.withLock { convertBuffer(buffer) }
    }

    private func convertBuffer(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let inputFormat = buffer.format
        if canUseBufferDirectly(inputFormat) {
            return Self.extractSamples(from: buffer)
        }

        let signature = [
            String(inputFormat.sampleRate),
            String(inputFormat.channelCount),
            String(describing: inputFormat.commonFormat),
            String(inputFormat.isInterleaved),
        ].joined(separator: "|")

        if converter == nil || lastInputSignature != signature {
            converter = AVAudioConverter(from: inputFormat, to: LiveAudioCaptureSupport.makeTargetFormat())
            lastInputSignature = signature
        }

        guard let converter else {
            return []
        }

        let ratio = LiveAudioCaptureSupport.targetSampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up) + 64)
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: LiveAudioCaptureSupport.makeTargetFormat(),
            frameCapacity: max(capacity, 64)
        ) else {
            return []
        }

        var didProvideInput = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if didProvideInput {
                // .noDataNow, not .endOfStream: end-of-stream finishes the converter for good,
                // so every later mic buffer would convert to nothing.
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvideInput = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard conversionError == nil else {
            return []
        }

        switch status {
        case .haveData, .inputRanDry, .endOfStream:
            return Self.extractSamples(from: outputBuffer)
        case .error:
            return []
        @unknown default:
            return []
        }
    }

    func finish() -> [Float] {
        lock.withLock {
            guard let converter else { return [] }
            self.converter = nil
            var tail: [Float] = []
            while let buffer = AVAudioPCMBuffer(pcmFormat: LiveAudioCaptureSupport.makeTargetFormat(), frameCapacity: 1_024) {
                var error: NSError?
                let status = converter.convert(to: buffer, error: &error) { _, outStatus in
                    outStatus.pointee = .endOfStream
                    return nil
                }
                guard error == nil, status != .error else { break }
                tail.append(contentsOf: Self.extractSamples(from: buffer))
                if status != .haveData || buffer.frameLength == 0 { break }
            }
            return tail
        }
    }

    private func canUseBufferDirectly(_ format: AVAudioFormat) -> Bool {
        format.commonFormat == .pcmFormatFloat32
            && !format.isInterleaved
            && format.channelCount == 1
            && abs(format.sampleRate - LiveAudioCaptureSupport.targetSampleRate) < 0.5
    }

    private static func extractSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channelData = buffer.floatChannelData?.pointee else {
            return []
        }
        return Array(UnsafeBufferPointer(start: channelData, count: Int(buffer.frameLength)))
    }
}
