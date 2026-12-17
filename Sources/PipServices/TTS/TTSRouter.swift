import Foundation
import PipCore

/// Abstraction over streaming Gemini Neural TTS so `GeminiNeuralTTSEngine` can be deterministically verified in tests.
public protocol NeuralTTSStreamingClient: Sendable {
    func streamNeuralTTS(text: String, voice: String, style: String?, ttsModel: String) -> AsyncThrowingStream<Data, Error>
}

/// Unified main-actor speech output contract implemented by Neural TTS and OS System TTS engines.
@MainActor
public protocol TTSEngine: AnyObject {
    var isSpeaking: Bool { get }
    var onFirstAudio: (() -> Void)? { get set }
    var onFinished: (() -> Void)? { get set }
    func enqueue(_ sentence: String, languageCode: String)
    func applyConfig(_ config: TTSConfig)
    func setDuckingGain(_ gain: Float, rampMs: Int)
    func stop()
}

/// Platform audio playback sink for streaming 24 kHz mono L16 PCM chunks (implemented via AVAudioEngine on macOS/iOS).
@MainActor
public protocol PCMStreamPlayer: AnyObject {
    var isPlaying: Bool { get }
    /// Lock-free instantaneous output RMS (0...1) fed into `WakeWordDetector`'s echo-aware barge-in guard.
    nonisolated var currentOutputRMS: Float { get }
    var onPlaybackStarted: (() -> Void)? { get set }
    var onPlaybackDrained: (() -> Void)? { get set }
    func enqueuePCM24kMonoL16(_ pcmData: Data, generation: UInt64)
    func markStreamComplete(generation: UInt64)
    func applyConfig(speed: Float, volume: Float)
    func setDuckingGain(_ gain: Float, rampMs: Int)
    func playWakeChime(volume: Float)
    func stop()
}

/// Streams natural neural voices from Gemini 3.8 Flash-Lite TTS (`/v1beta/interactions`) into `PCMStreamPlayer`.
/// - Normalizes complex technical vocabulary via `SpeechPronunciationNormalizer`
/// - Uses 1-sentence lookahead prefetch pipelining to eliminate inter-sentence silence gaps
/// - Applies live voice, speaking speed (`0.75x–1.50x`), output volume (`0–1`), and smooth audio ducking hooks
/// - Automatically falls back per sentence to `fallback` if offline, rate-limited, or errored.
@MainActor
public final class GeminiNeuralTTSEngine: TTSEngine {
    private let clientProvider: () -> (any NeuralTTSStreamingClient)?
    private let configProvider: () -> TTSConfig
    private let pcmPlayer: any PCMStreamPlayer
    private let fallback: any TTSEngine

    private var generation: UInt64 = 0
    private var queue: [(sentence: String, languageCode: String)] = []
    private var workerTask: Task<Void, Never>?
    private var prefetchTask: Task<Result<[Data], Error>, Never>?
    private var prefetchedItem: (sentence: String, languageCode: String)?
    private var startedSinceIdle = false
    /// After a failure the neural voice is skipped until then (see `NeuralTTSPause`).
    private var neuralPausedUntil = Date.distantPast

    public var onFirstAudio: (() -> Void)?
    public var onFinished: (() -> Void)?

    private func activeClient() -> (any NeuralTTSStreamingClient)? {
        Date() < neuralPausedUntil ? nil : clientProvider()
    }

    private func pauseNeural(after error: Error) {
        neuralPausedUntil = Date().addingTimeInterval(NeuralTTSPause.seconds(for: error))
    }

    public init(clientProvider: @escaping () -> (any NeuralTTSStreamingClient)?,
                configProvider: @escaping () -> TTSConfig,
                pcmPlayer: any PCMStreamPlayer,
                fallback: any TTSEngine) {
        self.clientProvider = clientProvider
        self.configProvider = configProvider
        self.pcmPlayer = pcmPlayer
        self.fallback = fallback

        let initial = configProvider()
        self.pcmPlayer.applyConfig(speed: initial.speakingSpeed, volume: initial.volume)

        self.pcmPlayer.onPlaybackStarted = { [weak self] in
            self?.notifyFirstAudio()
        }
        self.pcmPlayer.onPlaybackDrained = { [weak self] in
            self?.checkFinished()
        }
        self.fallback.onFirstAudio = { [weak self] in
            self?.notifyFirstAudio()
        }
        self.fallback.onFinished = { [weak self] in
            self?.checkFinished()
        }
    }

    /// Convenience initializer preserving compatibility with voice-only callers.
    public convenience init(clientProvider: @escaping () -> (any NeuralTTSStreamingClient)?,
                            voiceProvider: @escaping () -> String,
                            pcmPlayer: any PCMStreamPlayer,
                            fallback: any TTSEngine) {
        self.init(
            clientProvider: clientProvider,
            configProvider: { TTSConfig(voiceName: voiceProvider()) },
            pcmPlayer: pcmPlayer,
            fallback: fallback
        )
    }

    public var isSpeaking: Bool {
        workerTask != nil || !queue.isEmpty || prefetchedItem != nil || pcmPlayer.isPlaying || fallback.isSpeaking
    }

    public func applyConfig(_ config: TTSConfig) {
        pcmPlayer.applyConfig(speed: config.speakingSpeed, volume: config.volume)
        fallback.applyConfig(config)
    }

    public func setDuckingGain(_ gain: Float, rampMs: Int) {
        pcmPlayer.setDuckingGain(gain, rampMs: rampMs)
        fallback.setDuckingGain(gain, rampMs: rampMs)
    }

    public func enqueue(_ sentence: String, languageCode: String) {
        let clean = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let cfg = configProvider()
        pcmPlayer.applyConfig(speed: cfg.speakingSpeed, volume: cfg.volume)
        queue.append((clean, languageCode))
        if workerTask == nil {
            startWorker(generation: generation)
        } else {
            // If worker is already busy synthesizing sentence N, eagerly prefetch sentence N+1.
            maybeStartPrefetch(generation: generation)
        }
    }

    public func stop() {
        generation &+= 1
        workerTask?.cancel()
        workerTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchedItem = nil
        queue.removeAll()
        startedSinceIdle = false
        pcmPlayer.stop()
        fallback.stop()
    }

    // MARK: Pipelined Synthesis Loop (1-Sentence Lookahead Prefetch)

    private func startWorker(generation gen: UInt64) {
        workerTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.generation == gen {
                // 1. If a prefetched sentence is ready (or in-flight), drain it first in strict FIFO order.
                if let pTask = self.prefetchTask, let item = self.prefetchedItem {
                    self.prefetchTask = nil
                    self.prefetchedItem = nil
                    // Kick off prefetch for the NEXT sentence while awaiting/playing this one!
                    self.maybeStartPrefetch(generation: gen)
                    let outcome = await pTask.value
                    guard !Task.isCancelled, self.generation == gen else { return }
                    switch outcome {
                    case .success(let chunks) where !chunks.isEmpty:
                        for chunk in chunks {
                            guard !Task.isCancelled, self.generation == gen else { return }
                            self.pcmPlayer.enqueuePCM24kMonoL16(chunk, generation: gen)
                        }
                    case .success:
                        self.fallback.enqueue(item.sentence, languageCode: item.languageCode)
                    case .failure(let err):
                        if !(err is CancellationError) {
                            self.pauseNeural(after: err)
                            PipLog.info("prefetched neural TTS fallback to system voice: \(err)")
                            self.fallback.enqueue(item.sentence, languageCode: item.languageCode)
                        }
                    }
                    continue
                }

                guard !self.queue.isEmpty else { break }
                let next = self.queue.removeFirst()
                // Start prefetching sentence N+1 in parallel while sentence N streams directly to audio hardware.
                self.maybeStartPrefetch(generation: gen)
                await self.synthesizeDirect(next.sentence, languageCode: next.languageCode, generation: gen)
            }
            guard let self, self.generation == gen else { return }
            self.workerTask = nil
            self.pcmPlayer.markStreamComplete(generation: gen)
            self.checkFinished()
        }
    }

    private func maybeStartPrefetch(generation gen: UInt64) {
        guard prefetchTask == nil, !queue.isEmpty, let client = activeClient() else { return }
        let next = queue.removeFirst()
        prefetchedItem = next
        let cfg = configProvider()
        let normalized = SpeechPronunciationNormalizer.normalize(
            next.sentence,
            profile: .neural,
            overrides: cfg.pronunciationOverrides
        )
        let textToSpeak = normalized.isEmpty ? next.sentence : normalized
        let voice = cfg.voiceName
        let style = cfg.effectiveGeminiStyle

        prefetchTask = Task.detached(priority: .userInitiated) {
            var chunks: [Data] = []
            do {
                for try await pcm in client.streamNeuralTTS(text: textToSpeak, voice: voice, style: style, ttsModel: PipSettings.defaultGeminiTTSModel) {
                    if Task.isCancelled { return .failure(CancellationError()) }
                    chunks.append(pcm)
                }
                return .success(chunks)
            } catch {
                return .failure(error)
            }
        }
    }

    private func synthesizeDirect(_ sentence: String, languageCode: String, generation gen: UInt64) async {
        guard let client = activeClient() else {
            fallback.enqueue(sentence, languageCode: languageCode)
            return
        }
        let cfg = configProvider()
        let normalized = SpeechPronunciationNormalizer.normalize(
            sentence,
            profile: .neural,
            overrides: cfg.pronunciationOverrides
        )
        let textToSpeak = normalized.isEmpty ? sentence : normalized
        var receivedAny = false
        var bytes = 0
        do {
            for try await pcm in client.streamNeuralTTS(text: textToSpeak, voice: cfg.voiceName, style: cfg.effectiveGeminiStyle, ttsModel: PipSettings.defaultGeminiTTSModel) {
                guard !Task.isCancelled, generation == gen else { return }
                receivedAny = true
                bytes += pcm.count
                pcmPlayer.enqueuePCM24kMonoL16(pcm, generation: gen)
            }
            PipLog.info("neural TTS audio bytes=\(bytes)")
            if bytes == 0, generation == gen { fallback.enqueue(sentence, languageCode: languageCode) }
        } catch is CancellationError {
            return
        } catch {
            if !receivedAny, generation == gen {
                pauseNeural(after: error)
                PipLog.info("neural TTS fallback to system voice: \(error)")
                fallback.enqueue(sentence, languageCode: languageCode)
            }
        }
    }

    private func notifyFirstAudio() {
        if !startedSinceIdle {
            startedSinceIdle = true
            onFirstAudio?()
        }
    }

    private func checkFinished() {
        guard !isSpeaking else { return }
        startedSinceIdle = false
        onFinished?()
    }
}

/// Top-level TTS router selecting Gemini Neural TTS when online & configured, or System/Local fallback offline.
@MainActor
public final class TTSRouter: TTSEngine {
    private let neural: GeminiNeuralTTSEngine
    private let system: any TTSEngine
    private let providerChoice: () -> TTSProviderChoice
    private let isOnline: () -> Bool

    public var onFirstAudio: (() -> Void)? {
        didSet { syncCallbacks() }
    }
    public var onFinished: (() -> Void)? {
        didSet { syncCallbacks() }
    }

    public init(neural: GeminiNeuralTTSEngine,
                system: any TTSEngine,
                providerChoice: @escaping () -> TTSProviderChoice,
                isOnline: @escaping () -> Bool) {
        self.neural = neural
        self.system = system
        self.providerChoice = providerChoice
        self.isOnline = isOnline
    }

    private var activeEngine: any TTSEngine {
        switch providerChoice() {
        case .system:
            return system
        case .geminiNeural:
            return isOnline() ? neural : system
        case .auto, .localNeural:
            return isOnline() ? neural : system
        }
    }

    public var isSpeaking: Bool {
        neural.isSpeaking || system.isSpeaking
    }

    public func enqueue(_ sentence: String, languageCode: String) {
        activeEngine.enqueue(sentence, languageCode: languageCode)
    }

    public func applyConfig(_ config: TTSConfig) {
        neural.applyConfig(config)
        system.applyConfig(config)
    }

    public func setDuckingGain(_ gain: Float, rampMs: Int) {
        neural.setDuckingGain(gain, rampMs: rampMs)
        system.setDuckingGain(gain, rampMs: rampMs)
    }

    public func stop() {
        neural.stop()
        system.stop()
    }

    private func syncCallbacks() {
        let first = onFirstAudio
        let done = onFinished
        neural.onFirstAudio = first
        neural.onFinished = { [weak self] in
            guard let self, !self.isSpeaking else { return }
            done?()
        }
        system.onFirstAudio = first
        system.onFinished = { [weak self] in
            guard let self, !self.isSpeaking else { return }
            done?()
        }
    }
}
