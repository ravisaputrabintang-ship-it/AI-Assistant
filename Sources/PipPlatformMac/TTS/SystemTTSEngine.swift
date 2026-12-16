import AVFoundation
import Foundation
import PipCore
import PipServices

/// Speaks sentences via macOS `AVSpeechSynthesizer` with:
/// 1. Cached voice catalog (eliminates per-sentence main-thread `speechVoices()` IPC stall).
/// 2. Monotonic `generation` + per-utterance ID tracking (eliminates `stop()` + `enqueue()` cancellation races).
/// 3. Technical pronunciation normalization, unified speed (`0.75x–1.50x`), volume (`0–1`), and ducking support.
/// 4. Strict Swift 6 `@MainActor` hopping from `AVSpeechSynthesizerDelegate` background callbacks.
@MainActor
public final class SystemTTSEngine: NSObject, TTSEngine, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var generation: UInt64 = 0
    private var activeUtterances: [ObjectIdentifier: UInt64] = [:]
    private var startedSinceIdle = false
    private let configProvider: () -> TTSConfig
    private var overrideConfig: TTSConfig?
    private var duckingGain: Float = 1.0

    /// Cached voices loaded once off-main-thread; refreshed when locale changes.
    private static var cachedVoices: [(info: VoiceInfo, voice: AVSpeechSynthesisVoice)]?

    public var onFirstAudio: (() -> Void)?
    public var onFinished: (() -> Void)?

    public init(configProvider: @escaping () -> TTSConfig = { TTSConfig() }) {
        self.configProvider = configProvider
        super.init()
        synth.delegate = self
    }

    /// Backward-compatible convenience initializer accepting a legacy AVSpeech rate provider.
    public convenience init(rateProvider: @escaping () -> Float) {
        self.init(configProvider: {
            // Convert legacy AVSpeech rate (~0.42...0.62) back to approximate speed multiplier (0.75...1.50).
            let r = rateProvider()
            let speed: Float = r >= SpeechStyle.rate
                ? 1.0 + ((r - SpeechStyle.rate) / max(0.01, 0.62 - SpeechStyle.rate)) * 0.50
                : 1.0 - ((SpeechStyle.rate - r) / max(0.01, SpeechStyle.rate - 0.42)) * 0.25
            return TTSConfig(speakingSpeed: speed)
        })
    }

    public var isSpeaking: Bool { !activeUtterances.isEmpty }

    public func applyConfig(_ config: TTSConfig) {
        overrideConfig = config
    }

    public func setDuckingGain(_ gain: Float, rampMs: Int) {
        duckingGain = min(max(gain, 0.0), 1.0)
    }

    /// Loads or returns cached installed macOS voices.
    public static func installedVoices(forceRefresh: Bool = false) -> [(info: VoiceInfo, voice: AVSpeechSynthesisVoice)] {
        if !forceRefresh, let cached = cachedVoices {
            return cached
        }
        let list = AVSpeechSynthesisVoice.speechVoices().map { v in
            (VoiceInfo(identifier: v.identifier, name: v.name, language: v.language,
                       quality: v.quality.rawValue,
                       isNovelty: VoiceRanker.isUnsuitable(identifier: v.identifier,
                                                           noveltyTrait: v.voiceTraits.contains(.isNoveltyVoice))),
             v)
        }
        cachedVoices = list
        return list
    }

    /// Pre-warms the voice catalog off the main thread at startup.
    public static func warmVoiceCache() {
        Task.detached(priority: .utility) {
            let voices = AVSpeechSynthesisVoice.speechVoices().map { v in
                (VoiceInfo(identifier: v.identifier, name: v.name, language: v.language,
                           quality: v.quality.rawValue,
                           isNovelty: VoiceRanker.isUnsuitable(identifier: v.identifier,
                                                               noveltyTrait: v.voiceTraits.contains(.isNoveltyVoice))),
                 v)
            }
            await MainActor.run {
                Self.cachedVoices = voices
            }
        }
    }

    public func voice(for code: String) -> (voice: AVSpeechSynthesisVoice?, missing: Bool) {
        let tag = LanguageInfo.ttsLanguage(for: code)
        let all = Self.installedVoices()
        let region = Locale.current.region?.identifier
        if let best = VoiceRanker.best(for: tag, among: all.map(\.info), preferredRegion: region),
           let match = all.first(where: { $0.info == best }) {
            return (match.voice, false)
        }
        return (AVSpeechSynthesisVoice(language: nil), true)
    }

    public func enqueue(_ sentence: String, languageCode: String) {
        let cfg = overrideConfig ?? configProvider()
        let normalized = SpeechPronunciationNormalizer.normalize(
            sentence,
            profile: .system,
            overrides: cfg.pronunciationOverrides
        )
        let text = normalized.isEmpty ? sentence : normalized
        let u = AVSpeechUtterance(string: text)
        u.voice = voice(for: languageCode).voice
        u.rate = cfg.avSpeechRate
        u.volume = max(0.0, min(1.0, cfg.volume * duckingGain))
        activeUtterances[ObjectIdentifier(u)] = generation
        synth.speak(u)
    }

    public func stop() {
        generation &+= 1
        activeUtterances.removeAll()
        startedSinceIdle = false
        synth.stopSpeaking(at: .immediate)
    }

    /// Testable pure transition helper verifying generation-safe cancellation behavior.
    public func handleDelegateEvent(utteranceID: ObjectIdentifier, event: DelegateEvent) {
        guard let gen = activeUtterances[utteranceID], gen == generation else { return }
        switch event {
        case .started:
            if !startedSinceIdle {
                startedSinceIdle = true
                onFirstAudio?()
            }
        case .finished:
            activeUtterances.removeValue(forKey: utteranceID)
            if activeUtterances.isEmpty {
                startedSinceIdle = false
                onFinished?()
            }
        case .cancelled:
            activeUtterances.removeValue(forKey: utteranceID)
            if activeUtterances.isEmpty {
                startedSinceIdle = false
            }
        }
    }

    public enum DelegateEvent: Sendable {
        case started, finished, cancelled
    }

    nonisolated public func speechSynthesizer(_ s: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.handleDelegateEvent(utteranceID: id, event: .started)
        }
    }

    nonisolated public func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.handleDelegateEvent(utteranceID: id, event: .finished)
        }
    }

    nonisolated public func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.handleDelegateEvent(utteranceID: id, event: .cancelled)
        }
    }
}

/// Backward-compatible alias so `pipctl` and existing callers continue compiling cleanly.
public typealias Speaker = SystemTTSEngine

/// Thread-safe RAII wrapper removing a `NotificationCenter` observer on deinit.
/// `@unchecked Sendable`: `token` is immutable after init and only passed to thread-safe `NotificationCenter.removeObserver`.
private final class NotificationToken: @unchecked Sendable {
    private let token: NSObjectProtocol
    init(_ token: NSObjectProtocol) { self.token = token }
    deinit { NotificationCenter.default.removeObserver(token) }
}

/// Streams raw 24 kHz mono L16 PCM audio chunks from `GeminiNeuralTTSEngine` through:
/// `AVAudioPlayerNode -> AVAudioUnitTimePitch (pitch-preserving speed) -> mainMixerNode (volume + smooth ducking)`.
/// Features:
/// - 1-byte PCM sample alignment carry buffer so arbitrary SSE chunk splits never corrupt 16-bit samples
/// - Lock-free `currentOutputRMS` telemetry for `WakeWordDetector`'s echo-aware barge-in guard
/// - Smooth gain ramping during audio ducking/unducking (zero clicks/pops)
/// - Automatic `.AVAudioEngineConfigurationChange` recovery when switching output devices (AirPods/speakers)
/// - Zero-I/O synthesized harmonic wake chime played on hands-free `"Pip"` activation
@MainActor
public final class AVAudioPCMStreamPlayer: PCMStreamPlayer {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let chimeNode = AVAudioPlayerNode()
    private let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: GeminiTTSProtocol.sampleRate, channels: 1, interleaved: false)!
    private let outputRMSBox = AtomicFloatBox(0)

    private var engineStarted = false
    private var activeGeneration: UInt64 = 0
    private var scheduledCount = 0
    private var streamCompleted = false
    private var notifiedStart = false
    private var pendingOddByte: UInt8?

    private var baseVolume: Float = TTSConfig.defaultVolume
    private var duckingGain: Float = 1.0
    private var currentMixerVolume: Float = TTSConfig.defaultVolume
    private var gainRampTask: Task<Void, Never>?
    private var configToken: NotificationToken?
    private lazy var chimeBuffer: AVAudioPCMBuffer? = Self.synthesizeWakeChimeBuffer(format: pcmFormat)

    public var onPlaybackStarted: (() -> Void)?
    public var onPlaybackDrained: (() -> Void)?

    public init() {
        attachGraph()
        let token = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleConfigurationChange()
            }
        }
        self.configToken = NotificationToken(token)
    }

    deinit {
        gainRampTask?.cancel()
        playerNode.stop()
        chimeNode.stop()
        engine.stop()
    }

    public var isPlaying: Bool { scheduledCount > 0 }
    public nonisolated var currentOutputRMS: Float { outputRMSBox.load() }

    public func applyConfig(speed: Float, volume: Float) {
        let clampedSpeed = min(max(speed, TTSConfig.minSpeed), TTSConfig.maxSpeed)
        timePitch.rate = clampedSpeed
        timePitch.pitch = 0 // Preserve natural vocal timbre across 0.75x - 1.50x speeds
        baseVolume = min(max(volume, 0.0), 1.0)
        applyImmediateMixerGain()
    }

    public func setDuckingGain(_ gain: Float, rampMs: Int) {
        let targetGain = min(max(gain, 0.0), 1.0)
        duckingGain = targetGain
        let targetMixer = baseVolume * duckingGain
        gainRampTask?.cancel()
        gainRampTask = nil

        guard rampMs > 10 else {
            currentMixerVolume = targetMixer
            engine.mainMixerNode.outputVolume = targetMixer
            return
        }

        let startMixer = currentMixerVolume
        let steps = max(2, min(12, rampMs / 12))
        let stepNs = max(8, rampMs / steps)
        gainRampTask = Task { @MainActor [weak self] in
            for i in 1...steps {
                if Task.isCancelled { return }
                guard let self else { return }
                let t = Float(i) / Float(steps)
                let val = startMixer + (targetMixer - startMixer) * t
                self.currentMixerVolume = val
                self.engine.mainMixerNode.outputVolume = val
                if i < steps {
                    try? await Task.sleep(for: .milliseconds(stepNs))
                }
            }
        }
    }

    public func playWakeChime(volume: Float) {
        guard let buf = chimeBuffer else { return }
        ensureStarted()
        chimeNode.volume = min(max(volume * 0.55, 0.08), 0.75)
        chimeNode.stop()
        chimeNode.scheduleBuffer(buf, at: nil, options: .interrupts, completionHandler: nil)
        chimeNode.play()
    }

    /// Decodes raw 16-bit little-endian signed PCM bytes into `[-1, 1]` Float32 samples while carrying any
    /// trailing odd byte across SSE chunk boundaries so 16-bit sample framing can never desynchronize.
    public nonisolated static func decodeAlignedL16Samples(_ pcmData: Data, pendingOddByte: inout UInt8?) -> [Float] {
        guard !pcmData.isEmpty else { return [] }
        var bytes: Data
        if let carry = pendingOddByte {
            bytes = Data(capacity: pcmData.count + 1)
            bytes.append(carry)
            bytes.append(pcmData)
            pendingOddByte = nil
        } else {
            bytes = pcmData
        }
        if bytes.count % 2 == 1 {
            pendingOddByte = bytes.removeLast()
        }
        let sampleCount = bytes.count / 2
        guard sampleCount > 0 else { return [] }
        var out = [Float](repeating: 0, count: sampleCount)
        let scale: Float = 1.0 / 32768.0
        bytes.withUnsafeBytes { raw in
            for i in 0..<sampleCount {
                let lo = UInt16(raw[i * 2])
                let hi = UInt16(raw[i * 2 + 1])
                let sample = Int16(bitPattern: lo | (hi << 8))
                out[i] = Float(sample) * scale
            }
        }
        return out
    }

    public func enqueuePCM24kMonoL16(_ pcmData: Data, generation: UInt64) {
        if generation != activeGeneration {
            activeGeneration = generation
            scheduledCount = 0
            streamCompleted = false
            notifiedStart = false
            pendingOddByte = nil
        }
        let samples = Self.decodeAlignedL16Samples(pcmData, pendingOddByte: &pendingOddByte)
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let dst = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)

        var sumSq: Float = 0
        for i in 0..<samples.count {
            let s = samples[i]
            dst[i] = s
            sumSq += s * s
        }
        let chunkRMS = (sumSq / Float(samples.count)).squareRoot() * currentMixerVolume
        outputRMSBox.store(chunkRMS)

        ensureStarted()
        scheduledCount += 1
        if !notifiedStart {
            notifiedStart = true
            onPlaybackStarted?()
        }
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeGeneration == generation else { return }
                self.scheduledCount = max(0, self.scheduledCount - 1)
                if self.scheduledCount == 0 {
                    self.outputRMSBox.store(0)
                    if self.streamCompleted {
                        self.notifiedStart = false
                        self.onPlaybackDrained?()
                    }
                }
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
    }

    public func markStreamComplete(generation: UInt64) {
        guard generation == activeGeneration else { return }
        streamCompleted = true
        pendingOddByte = nil
        if scheduledCount == 0 {
            outputRMSBox.store(0)
            notifiedStart = false
            onPlaybackDrained?()
        }
    }

    public func stop() {
        activeGeneration &+= 1
        scheduledCount = 0
        streamCompleted = false
        notifiedStart = false
        pendingOddByte = nil
        outputRMSBox.store(0)
        gainRampTask?.cancel()
        gainRampTask = nil
        playerNode.stop()
    }

    // MARK: Engine Graph & Wake Chime Synthesis

    private func attachGraph() {
        engine.attach(playerNode)
        engine.attach(timePitch)
        engine.attach(chimeNode)
        engine.connect(playerNode, to: timePitch, format: pcmFormat)
        engine.connect(timePitch, to: engine.mainMixerNode, format: pcmFormat)
        engine.connect(chimeNode, to: engine.mainMixerNode, format: pcmFormat)
        applyImmediateMixerGain()
    }

    private func applyImmediateMixerGain() {
        gainRampTask?.cancel()
        gainRampTask = nil
        currentMixerVolume = baseVolume * duckingGain
        engine.mainMixerNode.outputVolume = currentMixerVolume
    }

    private func ensureStarted() {
        guard !engineStarted || !engine.isRunning else { return }
        do {
            engine.prepare()
            try engine.start()
            engineStarted = true
        } catch {
            engineStarted = false
            PipLog.error("PCMStreamPlayer engine start failed: \(error)")
        }
    }

    private func handleConfigurationChange() {
        PipLog.info("TTS audio output device changed; recovering playback engine")
        engineStarted = false
        if scheduledCount > 0 {
            ensureStarted()
            if !playerNode.isPlaying { playerNode.play() }
        }
    }

    /// Generates a soft, zero-I/O two-tone harmonic bell (A5 880 Hz -> E6 1318.5 Hz, ~110 ms) in memory.
    private static func synthesizeWakeChimeBuffer(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let sr = Float(format.sampleRate)
        let totalFrames = Int(sr * 0.115) // 115 ms
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)),
              let dst = buf.floatChannelData?[0] else { return nil }
        buf.frameLength = AVAudioFrameCount(totalFrames)
        let split = totalFrames / 2
        for i in 0..<totalFrames {
            let t = Float(i) / sr
            let isSecond = i >= split
            let localIdx = isSecond ? (i - split) : i
            let localLen = isSecond ? (totalFrames - split) : split
            let phaseNorm = Float(localIdx) / Float(max(1, localLen))
            // Smooth Hann-like envelope per note for zero clicks
            let env = sin(Float.pi * phaseNorm) * (isSecond ? 0.24 : 0.20)
            let freq: Float = isSecond ? 1318.51 : 880.0
            dst[i] = (sin(2.0 * Float.pi * freq * t) + 0.25 * sin(4.0 * Float.pi * freq * t)) * env
        }
        return buf
    }
}
