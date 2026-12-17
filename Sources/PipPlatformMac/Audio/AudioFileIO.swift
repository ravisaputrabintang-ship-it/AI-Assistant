import AVFoundation
import Foundation
import PipCore

public enum AudioFileIO {
    /// Loads any audio file AVFoundation can read (WAV, AIFF, M4A…) as 16 kHz mono.
    public static func load(_ url: URL) throws -> AudioClip {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard file.length > 0, file.length <= Int64(UInt32.max),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw AudioConversionError.conversionFailed("could not allocate \(file.length) frames")
        }
        try file.read(into: buffer)
        let samples = try MonoResampler(from: format).convert(buffer, endOfStream: true)
        return AudioClip(samples: samples, sampleRate: AudioClip.whisperSampleRate)
    }

    /// Writes a 16-bit PCM mono WAV. Used only in debug mode and by checks.
    public static func writeWAV(_ clip: AudioClip, to url: URL) throws {
        let rate = UInt32(clip.sampleRate)
        let byteCount64 = Int64(clip.samples.count) * 2
        guard byteCount64 <= Int64(UInt32.max - 36) else {
            throw AudioConversionError.conversionFailed("audio clip exceeds WAV size limit")
        }
        let dataBytes = UInt32(byteCount64)
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1)            // PCM
        u16(1)            // mono
        u32(rate)
        u32(rate * 2)     // byte rate
        u16(2)            // block align
        u16(16)           // bits per sample
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        d.reserveCapacity(d.count + Int(dataBytes))
        for s in clip.samples {
            let v = Int16(max(-1, min(1, s)) * Float(Int16.max))
            u16(UInt16(bitPattern: v))
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try d.write(to: url, options: .atomic)
    }
}
