import CPipAtomics
import Foundation

/// Lock-free Single-Producer Single-Consumer ring buffer for 16 kHz Float32 PCM audio.
///
/// Thread-safety proof (`@unchecked Sendable`):
/// - Fixed-size pre-allocated heap storage (`buffer`) never reallocates after `init`.
/// - Exactly one producer thread (the realtime CoreAudio tap) mutates `writeIndex` via acquire/release atomics.
/// - Exactly one consumer thread (the VAD/wake-word/recorder reader) mutates `readIndex` via acquire/release atomics.
/// - Zero locks and zero heap allocations occur in `write(_:count:)` or `read(into:maxCount:)`.
public final class SPSCRingBuffer: @unchecked Sendable {
    public let capacity: Int
    private let mask: UInt64
    private let storage: UnsafeMutablePointer<Float>
    private let writeIndex: UnsafeMutablePointer<PipAtomicUInt64>
    private let readIndex: UnsafeMutablePointer<PipAtomicUInt64>

    /// Creates a ring buffer whose capacity is rounded up to the next power of two (minimum 1024 samples).
    public init(minimumCapacity: Int = 65_536) {
        var pow2 = 1024
        while pow2 < minimumCapacity { pow2 <<= 1 }
        self.capacity = pow2
        self.mask = UInt64(pow2 - 1)
        self.storage = .allocate(capacity: pow2)
        self.storage.initialize(repeating: 0, count: pow2)
        self.writeIndex = .allocate(capacity: 1)
        self.readIndex = .allocate(capacity: 1)
        pip_atomic_init_u64(self.writeIndex, 0)
        pip_atomic_init_u64(self.readIndex, 0)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
        writeIndex.deallocate()
        readIndex.deallocate()
    }

    /// Number of samples currently available to read.
    public var availableToRead: Int {
        let w = pip_atomic_load_acquire_u64(writeIndex)
        let r = pip_atomic_load_relaxed_u64(readIndex)
        return Int(w &- r)
    }

    /// Number of samples that can be written without overflowing.
    public var availableToWrite: Int {
        capacity - availableToRead
    }

    /// Producer-only: writes up to `count` samples without allocating or locking.
    /// Returns the number of samples actually written (drops excess if consumer falls behind).
    @discardableResult
    public func write(_ samples: UnsafePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let w = pip_atomic_load_relaxed_u64(writeIndex)
        let r = pip_atomic_load_acquire_u64(readIndex)
        let free = capacity - Int(w &- r)
        let toWrite = min(count, free)
        guard toWrite > 0 else { return 0 }

        let startIdx = Int(w & mask)
        let firstPart = min(toWrite, capacity - startIdx)
        storage.advanced(by: startIdx).update(from: samples, count: firstPart)
        let secondPart = toWrite - firstPart
        if secondPart > 0 {
            storage.update(from: samples.advanced(by: firstPart), count: secondPart)
        }
        pip_atomic_store_release_u64(writeIndex, w &+ UInt64(toWrite))
        return toWrite
    }

    /// Convenience producer overload for Swift arrays/slices (still zero-allocation on the ring itself).
    @discardableResult
    public func write(_ samples: [Float]) -> Int {
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return 0 }
            return write(base, count: ptr.count)
        }
    }

    /// Consumer-only: reads up to `maxCount` samples into `destination` without locking.
    @discardableResult
    public func read(into destination: UnsafeMutablePointer<Float>, maxCount: Int) -> Int {
        guard maxCount > 0 else { return 0 }
        let r = pip_atomic_load_relaxed_u64(readIndex)
        let w = pip_atomic_load_acquire_u64(writeIndex)
        let avail = Int(w &- r)
        let toRead = min(maxCount, avail)
        guard toRead > 0 else { return 0 }

        let startIdx = Int(r & mask)
        let firstPart = min(toRead, capacity - startIdx)
        destination.update(from: storage.advanced(by: startIdx), count: firstPart)
        let secondPart = toRead - firstPart
        if secondPart > 0 {
            destination.advanced(by: firstPart).update(from: storage, count: secondPart)
        }
        pip_atomic_store_release_u64(readIndex, r &+ UInt64(toRead))
        return toRead
    }

    /// Consumer-only: reads up to `maxCount` samples and returns them as an array.
    public func read(maxCount: Int) -> [Float] {
        guard maxCount > 0 else { return [] }
        let avail = min(maxCount, availableToRead)
        guard avail > 0 else { return [] }
        var out = [Float](repeating: 0, count: avail)
        let n = out.withUnsafeMutableBufferPointer { ptr in
            read(into: ptr.baseAddress!, maxCount: avail)
        }
        if n < avail { out.removeLast(avail - n) }
        return out
    }

    /// Consumer-only: discards all currently buffered samples.
    public func clear() {
        let w = pip_atomic_load_acquire_u64(writeIndex)
        pip_atomic_store_release_u64(readIndex, w)
    }
}

/// Fixed-duration rolling pre-roll buffer kept on the consumer audio thread so wake-word
/// triggers preserve the ~500 ms immediately preceding the detected trigger.
public struct AudioPreRollBuffer: Sendable {
    public let maxSamples: Int
    private var ring: [Float]
    private var cursor = 0
    private var count = 0

    public init(seconds: Double = 0.5, sampleRate: Double = AudioClip.whisperSampleRate) {
        let cap = max(1, Int((seconds * sampleRate).rounded()))
        self.maxSamples = cap
        self.ring = [Float](repeating: 0, count: cap)
    }

    public mutating func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        if samples.count >= maxSamples {
            let tail = samples.suffix(maxSamples)
            ring = Array(tail)
            cursor = 0
            count = maxSamples
            return
        }
        for s in samples {
            ring[cursor] = s
            cursor = (cursor + 1) % maxSamples
            if count < maxSamples { count += 1 }
        }
    }

    /// Returns the buffered samples in chronological order (oldest -> newest).
    public func snapshot() -> [Float] {
        guard count > 0 else { return [] }
        if count < maxSamples {
            return Array(ring[0..<count])
        }
        return Array(ring[cursor..<maxSamples]) + Array(ring[0..<cursor])
    }

    public mutating func clear() {
        cursor = 0
        count = 0
    }
}

/// Lock-free atomic `Float` telemetry cell (for realtime CoreAudio RMS meters and TTS output levels).
///
/// Thread-safety proof (`@unchecked Sendable`):
/// - Single pre-allocated `PipAtomicUInt32` slot accessed exclusively via relaxed C11 atomic load/store of `Float.bitPattern`.
/// - Zero locks and zero heap allocations during `load()` / `store(_:)`.
public final class AtomicFloatBox: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<PipAtomicUInt32>

    public init(_ initial: Float = 0) {
        self.storage = .allocate(capacity: 1)
        pip_atomic_init_u32(self.storage, initial.bitPattern)
    }

    deinit {
        storage.deallocate()
    }

    public func load() -> Float {
        Float(bitPattern: pip_atomic_load_relaxed_u32(storage))
    }

    public func store(_ value: Float) {
        pip_atomic_store_relaxed_u32(storage, value.bitPattern)
    }
}
