import AVFoundation
import CoreAudio
import Foundation
import os
import PipCore
import PipServices

public enum AudioRecorderError: Error, CustomStringConvertible, Sendable {
    case noInputDevice
    public var description: String { "no microphone input available" }
}

/// Describes one macOS CoreAudio microphone input device for Control Center device selection.
public struct AudioInputDevice: Identifiable, Equatable, Sendable {
    public let id: String        // CoreAudio device UID
    public let deviceID: AudioDeviceID
    public let name: String

    public init(id: String, deviceID: AudioDeviceID, name: String) {
        self.id = id
        self.deviceID = deviceID
        self.name = name
    }

    /// Enumerates all available CoreAudio input devices on macOS.
    public static func availableDevices() -> [AudioInputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }

        var devices: [AudioInputDevice] = []
        for devID in ids {
            // Confirm device has at least one input stream
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(devID, &streamAddr, 0, nil, &streamSize) == noErr,
                  streamSize > 0 else { continue }

            guard let uid = copyStringProperty(devID, selector: kAudioDevicePropertyDeviceUID),
                  let name = copyStringProperty(devID, selector: kAudioDevicePropertyDeviceNameCFString) else { continue }
            devices.append(AudioInputDevice(id: uid, deviceID: devID, name: name))
        }
        return devices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func copyStringProperty(_ devID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &cfStr) == noErr,
              let value = cfStr?.takeRetainedValue() else { return nil }
        return value as String
    }
}

/// Lock-free continuous + push-to-talk 16 kHz mono microphone pipeline.
/// - Realtime audio tap performs ZERO heap allocations and ZERO locks (writes exclusively to `SPSCRingBuffer`).
/// - Supports explicit microphone device selection, Apple `VoiceProcessingIO` AEC, and automatic recovery on
///   `AVAudioEngineConfigurationChange` (AirPods / USB mic switches).
/// - Caps push-to-talk accumulation at `maxRecordingSeconds` (30 s) to guard 8 GB Macs.
/// `@unchecked Sendable`: all engine lifecycle mutations execute on serial `controlQueue`; `ringBuffer` is lock-free SPSC;
/// realtime RMS telemetry (`levelBox`) uses lock-free C11 `AtomicFloatBox`.
public final class AudioRecorder: @unchecked Sendable {
    public static let maxRecordingSamples = Int(AudioClip.whisperSampleRate * 30.0)

    /// Shared lock-free 16 kHz mono ring buffer consumed by `WakeWordDetector` or push-to-talk capture.
    public let ringBuffer = SPSCRingBuffer(minimumCapacity: 131_072) // ~8 s buffer

    private let controlQueue = DispatchQueue(label: "local.pip.audio.control", qos: .userInitiated)
    private var engine = AVAudioEngine()
    private var resampler: MonoResampler?
    private var running = false
    private var continuousMode = false
    private var selectedDeviceUID: String?
    private var aecEnabled = false
    private var forceDisableAEC = false
    private var suppressConfigChangesUntil = ContinuousClock.Instant.now
    private var pendingRestartWork: DispatchWorkItem?
    private var configObserver: NSObjectProtocol?

    private let levelBox = AtomicFloatBox(0)
    private let pttBufferLock = OSAllocatedUnfairLock<[Float]>(initialState: [])
    private var pttDrainTask: Task<Void, Never>?

    public init() {}

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        pendingRestartWork?.cancel()
        pttDrainTask?.cancel()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// Touches `AVAudioEngine.inputNode` once, off the main thread, right after mic grant to amortize HAL cold start.
    public static func warmUp() {
        DispatchQueue.global(qos: .userInitiated).async {
            let started = ContinuousClock.now
            let probe = AVAudioEngine()
            _ = probe.inputNode.outputFormat(forBus: 0)
            PipLog.info("audio engine warm-up took \(Self.ms(ContinuousClock.now - started))ms")
        }
    }

    private static func ms(_ d: Duration) -> Int {
        Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Level of the most recent buffer (RMS), lock-free and safe to read from `@MainActor` HUD/Control Center meter.
    public var level: Float { levelBox.load() }

    public var isRunning: Bool { controlQueue.sync { running } }

    /// Updates preferred input microphone UID (nil = system default). Restarts engine if currently running.
    public func setInputDevice(uid: String?) {
        controlQueue.async {
            guard self.selectedDeviceUID != uid else { return }
            self.selectedDeviceUID = uid
            if self.running {
                self.restartEngineLocked()
            }
        }
    }

    /// Starts continuous low-power capture feeding `ringBuffer` (for hands-free `WakeWordDetector`).
    /// Echo cancellation stays off: VoiceProcessingIO delivers silence on some Macs, and the engine that
    /// replaces it keeps its stale format and never calls the tap, leaving Pip deaf.
    public func startContinuous(enableAEC: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            controlQueue.async {
                do {
                    self.continuousMode = true
                    self.aecEnabled = enableAEC
                    try self.startEngineLocked()
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Stops continuous wake-word capture.
    public func stopContinuous() {
        controlQueue.async {
            self.continuousMode = false
            self.stopEngineLocked()
        }
    }

    /// Non-blocking async start for push-to-talk (avoids blocking `@MainActor` during CoreAudio HAL start).
    public func startAsync() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            controlQueue.async {
                do {
                    try self.beginPushToTalkLocked()
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Synchronous push-to-talk start (kept for CLI/legacy callers; prefer `startAsync()` from UI).
    public func start() throws {
        try controlQueue.sync {
            try self.beginPushToTalkLocked()
        }
    }

    /// Stops push-to-talk recording and returns the captured 16 kHz mono clip.
    /// If continuous wake-word mode is enabled, keeps the audio engine alive and hands the ring buffer back.
    public func stop() -> AudioClip {
        controlQueue.sync {
            self.pttDrainTask?.cancel()
            self.pttDrainTask = nil
            // Drain any remaining samples currently sitting in the ring buffer
            let tail = self.ringBuffer.read(maxCount: self.ringBuffer.availableToRead)
            let captured: [Float] = self.pttBufferLock.withLock { buf in
                if !tail.isEmpty {
                    let room = max(0, Self.maxRecordingSamples - buf.count)
                    if room > 0 { buf.append(contentsOf: tail.prefix(room)) }
                }
                let out = buf
                buf.removeAll(keepingCapacity: true)
                return out
            }
            if !self.continuousMode {
                self.stopEngineLocked()
            }
            return AudioClip(samples: captured)
        }
    }

    // MARK: Internal Engine Control (controlQueue only)

    private func beginPushToTalkLocked() throws {
        pttDrainTask?.cancel()
        pttBufferLock.withLock { $0.removeAll(keepingCapacity: true) }
        ringBuffer.clear()
        if !running {
            try startEngineLocked()
        }
        // Consumer drain task pulls samples off lock-free ring into bounded PTT array
        let ring = self.ringBuffer
        let pttLock = self.pttBufferLock
        pttDrainTask = Task(priority: .userInitiated) {
            while !Task.isCancelled {
                let avail = ring.availableToRead
                if avail > 0 {
                    let chunk = ring.read(maxCount: min(avail, 4096))
                    if !chunk.isEmpty {
                        pttLock.withLock { buf in
                            let room = max(0, Self.maxRecordingSamples - buf.count)
                            if room > 0 { buf.append(contentsOf: chunk.prefix(room)) }
                        }
                    }
                } else {
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }
        }
    }

    private func startEngineLocked() throws {
        guard !running else { return }
        levelBox.store(0)
        suppressConfigChangesUntil = ContinuousClock.now + .milliseconds(1200)

        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }

        let newEngine = AVAudioEngine()
        engine = newEngine
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
        let input = newEngine.inputNode

        // Enable hardware Acoustic Echo Cancellation (VoiceProcessingIO) before device binding
        // unless a prior AEC session produced all-zero frames on this hardware.
        if aecEnabled && !forceDisableAEC {
            do {
                try input.setVoiceProcessingEnabled(true)
            } catch {
                PipLog.info("VoiceProcessingIO AEC unavailable (\(error.localizedDescription)); continuing without AEC")
            }
        }

        // Optional explicit CoreAudio input device binding
        if let uid = selectedDeviceUID,
           let match = AudioInputDevice.availableDevices().first(where: { $0.id == uid }),
           let audioUnit = input.audioUnit {
            var devID = match.deviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                PipLog.error("failed to bind input device \(match.name) status=\(status); using default")
            }
        }

        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioRecorderError.noInputDevice
        }
        let resampler = try MonoResampler(from: format)
        self.resampler = resampler
        let ring = self.ringBuffer
        let lvlBox = self.levelBox
        let usingAEC = aecEnabled && !forceDisableAEC

        // Realtime tap callback: ZERO heap allocations, ZERO mutex locks on audio path
        var tapZeroCount = 0
        var fallbackDispatched = false
        PipLog.info("audio engine starting rate=\(format.sampleRate) channels=\(format.channelCount) aec=\(usingAEC)")
        var tapCount = 0
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            let rms = resampler.convertIntoRing(buffer, ring: ring)
            tapCount += 1
            if tapCount == 50 { // one-shot health line, off the audio thread
                let waiting = ring.availableToRead
                DispatchQueue.global(qos: .utility).async { PipLog.info("audio tap alive rms=\(rms) unread=\(waiting)") }
            }
            lvlBox.store(rms)
            if usingAEC && rms == 0 {
                tapZeroCount += 1
                if tapZeroCount >= 25 && !fallbackDispatched {
                    fallbackDispatched = true
                    self?.fallbackFromZeroAEC()
                }
            } else {
                tapZeroCount = 0
            }
        }
        newEngine.prepare()
        do {
            try newEngine.start()
        } catch {
            input.removeTap(onBus: 0)
            self.resampler = nil
            throw error
        }
        running = true
    }

    private func fallbackFromZeroAEC() {
        controlQueue.async {
            guard self.running, self.aecEnabled, !self.forceDisableAEC else { return }
            self.forceDisableAEC = true
            PipLog.info("VoiceProcessingIO produced 0.0000 RMS; falling back to standard input")
            self.restartEngineLocked()
        }
    }

    private func stopEngineLocked() {
        pendingRestartWork?.cancel()
        pendingRestartWork = nil
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        resampler = nil
        levelBox.store(0)
    }

    private func handleConfigurationChange() {
        controlQueue.async { [weak self] in
            guard let self, self.running, ContinuousClock.now >= self.suppressConfigChangesUntil else { return }
            self.pendingRestartWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.running else { return }
                PipLog.info("audio hardware configuration changed; restarting audio pipeline")
                self.restartEngineLocked()
            }
            self.pendingRestartWork = work
            self.controlQueue.asyncAfter(deadline: .now() + .milliseconds(350), execute: work)
        }
    }

    private func restartEngineLocked() {
        stopEngineLocked()
        do {
            try startEngineLocked()
        } catch {
            PipLog.error("audio pipeline restart failed: \(error)")
        }
    }
}
