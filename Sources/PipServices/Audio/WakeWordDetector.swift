import Foundation
import PipCore

/// Pure wake-phrase matcher supporting "Pip", "Hello Pip", "Hey Pip", "Halo Pip", and custom phrases,
/// plus stripping the wake prefix when a command is spoken in the same breath ("Pip, what's the weather?").
public enum WakePhraseMatcher {
    /// Phonetic variants Whisper commonly produces for short "Pip" utterances across EN/ID/JA accents.
    private static let pipAliases: Set<String> = ["pip", "peep", "pib", "bip", "pipi", "ピップ"]
    private static let greetings: Set<String> = ["hello", "hey", "hi", "halo", "ok", "okay", "yo"]

    public struct MatchResult: Equatable, Sendable {
        public var matchedPhrase: String
        /// Remainder after the wake phrase (e.g., "what's the weather?"), empty if user only said "Pip".
        public var trailingCommand: String

        public init(matchedPhrase: String, trailingCommand: String) {
            self.matchedPhrase = matchedPhrase
            self.trailingCommand = trailingCommand
        }
    }

    public static func match(_ transcript: String, phrases: [String] = PipSettings.defaultWakePhrases) -> MatchResult? {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalizedTokens = tokenizeWithRanges(trimmed)
        guard !normalizedTokens.isEmpty else { return nil }

        // 1. Check configured exact multi-word / single-word phrases at start of utterance
        let normalizedPhrases = phrases.map { p in
            p.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }.filter { !$0.isEmpty }
        .sorted { $0.count > $1.count } // longest phrase ("hello pip") wins over "pip"

        for phraseTokens in normalizedPhrases {
            if normalizedTokens.count >= phraseTokens.count {
                let prefix = normalizedTokens.prefix(phraseTokens.count).map(\.word)
                if prefix == phraseTokens {
                    let endIdx = normalizedTokens[phraseTokens.count - 1].range.upperBound
                    let rest = cleanTrailing(String(trimmed[endIdx...]))
                    return MatchResult(matchedPhrase: phraseTokens.joined(separator: " "), trailingCommand: rest)
                }
            }
        }

        // 2. Fuzzy phonetic match for "hello/hey pip" or standalone "pip" at utterance start
        let first = normalizedTokens[0].word
        if normalizedTokens.count >= 2, greetings.contains(first), pipAliases.contains(normalizedTokens[1].word) {
            let endIdx = normalizedTokens[1].range.upperBound
            return MatchResult(matchedPhrase: "hello pip", trailingCommand: cleanTrailing(String(trimmed[endIdx...])))
        }
        if pipAliases.contains(first) {
            let endIdx = normalizedTokens[0].range.upperBound
            return MatchResult(matchedPhrase: "pip", trailingCommand: cleanTrailing(String(trimmed[endIdx...])))
        }
        return nil
    }

    private struct Token {
        let word: String
        let range: Range<String.Index>
    }

    private static func tokenizeWithRanges(_ s: String) -> [Token] {
        var out: [Token] = []
        var idx = s.startIndex
        while idx < s.endIndex {
            while idx < s.endIndex, !(s[idx].isLetter || s[idx].isNumber) {
                idx = s.index(after: idx)
            }
            let start = idx
            while idx < s.endIndex, (s[idx].isLetter || s[idx].isNumber) {
                idx = s.index(after: idx)
            }
            if start < idx {
                out.append(Token(word: s[start..<idx].lowercased(), range: start..<idx))
            }
        }
        return out
    }

    private static func cleanTrailing(_ raw: String) -> String {
        let drop = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.:;-—!?"))
        return raw.trimmingCharacters(in: drop)
    }
}

/// Pluggable wake-word scorer (allows wiring openWakeWord ONNX or Porcupine alongside the built-in Whisper-VAD scorer).
public protocol WakeWordScorer: Sendable {
    func detectWake(in samples: [Float], phrases: [String], sensitivity: Double) async -> WakePhraseMatcher.MatchResult?
}

/// Built-in zero-dependency scorer using short-window prompt-biased Whisper (`audio_ctx = 128`) on VAD-gated onset bursts.
public struct WhisperWakeWordScorer: WakeWordScorer {
    private let engine: WhisperEngine

    public init(engine: WhisperEngine) {
        self.engine = engine
    }

    public func detectWake(in samples: [Float], phrases: [String], sensitivity: Double) async -> WakePhraseMatcher.MatchResult? {
        guard let text = await engine.transcribeWakeWindowAsync(samples, phrases: phrases), !text.isEmpty else { return nil }
        return WakePhraseMatcher.match(text, phrases: phrases)
    }
}

/// Events emitted by the continuous low-latency wake-word detector.
public enum WakeWordEvent: Sendable {
    /// Wake phrase heard; user may continue speaking (or already spoke a command in the same breath).
    case triggered(phrase: String)
    /// Complete hands-free utterance captured (from wake trigger through VAD trailing silence endpointing).
    case commandCaptured(clip: AudioClip, preParsedCommand: String?)
    /// Trigger timed out with no follow-up speech.
    case timedOut
    /// Two-stage audio ducking transition while Pip is speaking (`0.20` ducked -> `1.0` restored).
    case duckingChanged(gain: Float)
    /// Confirmed user voice barge-in over active TTS; caller should immediately halt TTS and listen.
    case bargeInTriggered
}

/// Continuous hands-free audio monitor consuming 80 ms frames from `SPSCRingBuffer`:
/// - Uses `VADFrameScoring` (`SileroVAD`) + `AdaptiveNoiseFloor` + 160 ms onset confirmation to stay <2% CPU while idle
/// - Keeps a 500 ms `AudioPreRollBuffer` so command onset is never clipped
/// - Runs early-checkpoint wake scoring (~0.75 s) with a second full-breath check (1.35 s) for low latency
/// - Enforces two-stage audio ducking, live TTS output RMS comparison, and a 350 ms post-TTS echo tail guard
/// - Endpoints commands automatically after 700 ms of post-speech silence with hard memory bounds
public actor WakeWordDetector {
    public static let frameSize = 1280                // 80 ms @ 16 kHz
    public static let frameMs = 80
    public static let onsetConfirmFrames = 2          // 160 ms continuous speech before entering onset buffer
    public static let earlyCheckSeconds = 0.75        // fast checkpoint for "Pip" / "Hello Pip"
    public static let fullCheckSeconds = 1.35         // full checkpoint for "Hello Pip, what's the weather?"
    public static let maxOnsetSamples = 24_000        // 1.5 s hard cap
    public static let maxCommandSeconds = 15.0        // 15 s hard cap
    public static let maxCommandSamples = Int(AudioClip.whisperSampleRate * maxCommandSeconds)
    public static let trailingSilenceMs = 700
    public static let noCommandTimeoutMs = 4000

    private enum State {
        case idle
        case onsetBuffering([Float], silentMs: Int, earlyChecked: Bool)
        case recordingCommand([Float], heardSpeech: Bool, silentMs: Int, preParsed: String?)
    }

    private let ringBuffer: SPSCRingBuffer
    private let vad: (any VADFrameScoring)?
    private let scorer: any WakeWordScorer
    private let phrasesProvider: @Sendable () -> [String]
    private let sensitivityProvider: @Sendable () -> Double
    private let bargeInProvider: @Sendable () -> Bool
    private let duckingProvider: @Sendable () -> Bool
    private let ttsOutputRMSProvider: @Sendable () -> Float

    private var preRoll = AudioPreRollBuffer(seconds: 0.5)
    private var ducking = AudioDuckingController()
    private var state: State = .idle
    private var consecutiveSpeechFrames = 0
    private var ttsActive = false
    private var paused = false
    private var monitorTask: Task<Void, Never>?
    private var onEvent: (@Sendable (WakeWordEvent) -> Void)?
    private let startClock = ContinuousClock.now

    public init(ringBuffer: SPSCRingBuffer,
                vad: (any VADFrameScoring)?,
                scorer: any WakeWordScorer,
                phrases: @escaping @Sendable () -> [String],
                sensitivity: @escaping @Sendable () -> Double,
                bargeIn: @escaping @Sendable () -> Bool,
                duckingEnabled: @escaping @Sendable () -> Bool = { true },
                ttsOutputRMS: @escaping @Sendable () -> Float = { 0 }) {
        self.ringBuffer = ringBuffer
        self.vad = vad
        self.scorer = scorer
        self.phrasesProvider = phrases
        self.sensitivityProvider = sensitivity
        self.bargeInProvider = bargeIn
        self.duckingProvider = duckingEnabled
        self.ttsOutputRMSProvider = ttsOutputRMS
    }

    public func setTTSActive(_ active: Bool) {
        ttsActive = active
    }

    /// Temporarily pauses wake-word consumption while push-to-talk owns the ring buffer.
    public func setPaused(_ pause: Bool) {
        paused = pause
        if pause {
            state = .idle
            consecutiveSpeechFrames = 0
            preRoll.clear()
            vad?.reset()
        }
    }

    public func start(onEvent: @escaping @Sendable (WakeWordEvent) -> Void) {
        stop()
        self.onEvent = onEvent
        state = .idle
        consecutiveSpeechFrames = 0
        preRoll.clear()
        ducking.reset()
        vad?.reset()
        monitorTask = Task(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let hadWork = await self.processNextFrame()
                if !hadWork {
                    try? await Task.sleep(for: .milliseconds(30))
                }
            }
        }
    }

    public func stop() {
        monitorTask?.cancel()
        monitorTask = nil
        state = .idle
        consecutiveSpeechFrames = 0
        preRoll.clear()
        ducking.reset()
        onEvent = nil
    }

    /// Deterministic single-frame stepping hook for headless unit & integration tests (zero sleeps).
    public func processFrameForTesting(_ frame: [Float], nowMs: Int) async -> [WakeWordEvent] {
        await handleFrame(frame, nowMs: nowMs, emitViaCallback: false)
    }

    private func elapsedMs() -> Int {
        let d = ContinuousClock.now - startClock
        return Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    private func processNextFrame() async -> Bool {
        guard !paused else { return false }
        guard ringBuffer.availableToRead >= Self.frameSize else { return false }
        let frame = ringBuffer.read(maxCount: Self.frameSize)
        guard !frame.isEmpty else { return false }
        _ = await handleFrame(frame, nowMs: elapsedMs(), emitViaCallback: true)
        return true
    }

    @discardableResult
    private func handleFrame(_ frame: [Float], nowMs: Int, emitViaCallback: Bool) async -> [WakeWordEvent] {
        var emitted: [WakeWordEvent] = []
        func emit(_ ev: WakeWordEvent) {
            emitted.append(ev)
            if emitViaCallback { onEvent?(ev) }
        }

        let rms = AudioMath.rms(frame[...])
        let sensitivity = sensitivityProvider()
        let vadThreshold = Float(max(0.25, min(0.85, 1.0 - sensitivity * 0.6)))
        let speechProb: Float
        if let vad {
            speechProb = vad.speechProbability(forFrame: frame)
        } else {
            speechProb = rms >= 0.015 ? 0.85 : 0.0
        }

        let decision = ducking.evaluate(
            micRMS: rms,
            vadSpeechProb: speechProb,
            ttsActive: ttsActive,
            ttsOutputRMS: ttsOutputRMSProvider(),
            nowMs: nowMs,
            frameMs: Self.frameMs,
            bargeInEnabled: bargeInProvider(),
            duckingEnabled: duckingProvider(),
            sensitivity: sensitivity
        )

        let speechRMSFloor: Float
        switch decision {
        case .suppress:
            consecutiveSpeechFrames = 0
            preRoll.append(frame)
            return emitted
        case .duckTTS(let gain):
            preRoll.append(frame)
            emit(.duckingChanged(gain: gain))
            return emitted
        case .unduckTTS:
            preRoll.append(frame)
            emit(.duckingChanged(gain: 1.0))
            return emitted
        case .confirmBargeIn:
            // User spoke steadily over Pip's TTS: immediately stop TTS and start recording their command!
            ttsActive = false
            consecutiveSpeechFrames = 0
            preRoll.append(frame)
            let seed = preRoll.snapshot()
            emit(.bargeInTriggered)
            state = .recordingCommand(seed, heardSpeech: true, silentMs: 0, preParsed: nil)
            return emitted
        case .allowNormal(let thresholdRMS):
            speechRMSFloor = thresholdRMS
        }

        let isSpeech = speechProb >= vadThreshold && rms >= speechRMSFloor

        switch state {
        case .idle:
            preRoll.append(frame)
            if isSpeech {
                consecutiveSpeechFrames += 1
                if consecutiveSpeechFrames >= Self.onsetConfirmFrames {
                    consecutiveSpeechFrames = 0
                    let seed = preRoll.snapshot()
                    state = .onsetBuffering(seed, silentMs: 0, earlyChecked: false)
                }
            } else {
                consecutiveSpeechFrames = 0
            }

        case .onsetBuffering(var buf, var silentMs, var earlyChecked):
            let room = max(0, Self.maxOnsetSamples - buf.count)
            if room > 0 { buf.append(contentsOf: frame.prefix(room)) }
            silentMs = isSpeech ? 0 : (silentMs + Self.frameMs)
            let durationSec = Double(buf.count) / AudioClip.whisperSampleRate

            let shouldEarlyCheck = !earlyChecked && (durationSec >= Self.earlyCheckSeconds || (durationSec >= 0.48 && silentMs >= 200))
            let shouldFullCheck = durationSec >= Self.fullCheckSeconds || buf.count >= Self.maxOnsetSamples || (durationSec >= 0.55 && silentMs >= 240)

            if shouldEarlyCheck || shouldFullCheck {
                let phrases = phrasesProvider()
                let match = await scorer.detectWake(in: buf, phrases: phrases, sensitivity: sensitivity)
                if let match {
                    PipLog.info("wake word detected phrase=\"\(match.matchedPhrase)\" trailingChars=\(match.trailingCommand.count)")
                    emit(.triggered(phrase: match.matchedPhrase))
                    if !match.trailingCommand.isEmpty && silentMs >= 200 {
                        state = .idle
                        vad?.reset()
                        emit(.commandCaptured(clip: AudioClip(samples: buf), preParsedCommand: match.trailingCommand))
                    } else {
                        let initialPreParsed = match.trailingCommand.isEmpty ? nil : match.trailingCommand
                        state = .recordingCommand(buf, heardSpeech: !match.trailingCommand.isEmpty, silentMs: 0, preParsed: initialPreParsed)
                    }
                } else if shouldFullCheck {
                    // Exhausted wake window without matching -> return to idle cleanly.
                    state = .idle
                    vad?.reset()
                    preRoll.append(frame)
                } else {
                    // Early check missed (e.g. user still halfway through "Hello Pip...") -> allow one more check.
                    earlyChecked = true
                    state = .onsetBuffering(buf, silentMs: silentMs, earlyChecked: earlyChecked)
                }
            } else {
                state = .onsetBuffering(buf, silentMs: silentMs, earlyChecked: earlyChecked)
            }

        case .recordingCommand(var buf, var heardSpeech, var silentMs, var preParsed):
            let room = max(0, Self.maxCommandSamples - buf.count)
            if room > 0 { buf.append(contentsOf: frame.prefix(room)) }
            if isSpeech {
                heardSpeech = true
                silentMs = 0
                // User kept speaking past the early-check window -> let full Whisper STT transcribe the full clip.
                preParsed = nil
            } else {
                silentMs += Self.frameMs
            }
            let durationSec = Double(buf.count) / AudioClip.whisperSampleRate
            if (heardSpeech && silentMs >= Self.trailingSilenceMs) || durationSec >= Self.maxCommandSeconds || buf.count >= Self.maxCommandSamples {
                state = .idle
                vad?.reset()
                emit(.commandCaptured(clip: AudioClip(samples: buf), preParsedCommand: preParsed))
            } else if !heardSpeech && silentMs >= Self.noCommandTimeoutMs {
                state = .idle
                vad?.reset()
                emit(.timedOut)
            } else {
                state = .recordingCommand(buf, heardSpeech: heardSpeech, silentMs: silentMs, preParsed: preParsed)
            }
        }
        return emitted
    }
}
