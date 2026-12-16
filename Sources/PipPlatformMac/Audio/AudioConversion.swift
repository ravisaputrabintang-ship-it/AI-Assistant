import AVFoundation
import PipCore

enum AudioConversionError: Error, CustomStringConvertible, Sendable {
    case converterUnavailable(String)
    case conversionFailed(String)

    var description: String {
        switch self {
        case .converterUnavailable(let f): return "no converter from \(f) to 16 kHz mono"
        case .conversionFailed(let m): return "audio conversion failed: \(m)"
        }
    }
}

/// Converts any PCM format to 16 kHz mono Float32 (whisper's input format).
/// `@unchecked Sendable`: owned exclusively by one audio producer or synchronous load call at a time.
final class MonoResampler: @unchecked Sendable {
    static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                            sampleRate: AudioClip.whisperSampleRate,
                                            channels: 1, interleaved: false)!
    private let converter: AVAudioConverter
    /// Pre-allocated scratch PCM buffer reused across realtime audio tap callbacks (zero per-callback allocs).
    private var scratchBuffer: AVAudioPCMBuffer?

    init(from input: AVAudioFormat) throws {
        guard let converter = AVAudioConverter(from: input, to: Self.outputFormat) else {
            throw AudioConversionError.converterUnavailable("\(input)")
        }
        converter.downmix = true
        self.converter = converter
        let ratio = Self.outputFormat.sampleRate / max(1.0, input.sampleRate)
        let cap = AVAudioFrameCount(max(4096, Int((8192.0 * ratio).rounded(.up)) + 1024))
        self.scratchBuffer = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: cap)
    }

    /// Realtime tap path: converts `buffer` directly into `ringBuffer` using pre-allocated `scratchBuffer`
    /// (zero heap allocations, zero locks). Returns the RMS level of the converted audio.
    @discardableResult
    func convertIntoRing(_ buffer: AVAudioPCMBuffer, ring: SPSCRingBuffer) -> Float {
        guard let out = scratchBuffer else { return 0 }
        var fed = false
        var peakSum: Float = 0
        var totalSamples = 0
        while true {
            out.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                if fed {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                fed = true
                inputStatus.pointee = .haveData
                return buffer
            }
            if error != nil { break }
            let count = Int(out.frameLength)
            if let data = out.floatChannelData, count > 0 {
                let ptr = data[0]
                ring.write(ptr, count: count)
                for i in 0..<count {
                    let s = ptr[i]
                    peakSum += s * s
                }
                totalSamples += count
            }
            if status != .haveData || count == 0 { break }
        }
        return totalSamples > 0 ? (peakSum / Float(totalSamples)).squareRoot() : 0
    }

    /// Batch file conversion path (used by `AudioFileIO.load`).
    func convert(_ buffer: AVAudioPCMBuffer, endOfStream: Bool) throws -> [Float] {
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1024
        var result: [Float] = []
        var fed = false
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else {
                throw AudioConversionError.conversionFailed("could not allocate buffer")
            }
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                if fed {
                    inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                    return nil
                }
                fed = true
                inputStatus.pointee = .haveData
                return buffer
            }
            if let error { throw AudioConversionError.conversionFailed(error.localizedDescription) }
            if let data = out.floatChannelData, out.frameLength > 0 {
                result.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
            }
            if status != .haveData || out.frameLength == 0 { break }
        }
        return result
    }
}
