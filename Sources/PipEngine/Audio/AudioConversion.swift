import AVFoundation
import PipCore

enum AudioConversionError: Error, CustomStringConvertible {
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
final class MonoResampler {
    static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                            sampleRate: AudioClip.whisperSampleRate,
                                            channels: 1, interleaved: false)!
    private let converter: AVAudioConverter

    init(from input: AVAudioFormat) throws {
        guard let converter = AVAudioConverter(from: input, to: Self.outputFormat) else {
            throw AudioConversionError.converterUnavailable("\(input)")
        }
        converter.downmix = true
        self.converter = converter
    }

    /// Converts one buffer. `endOfStream` flushes the converter (use for a whole file).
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
            // Keep draining only while the converter still produces output.
            if status != .haveData || out.frameLength == 0 { break }
        }
        return result
    }
}
