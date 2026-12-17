import Foundation
import PipCore

/// Pure wake-phrase matcher supporting "Pip", "Hello Pip", "Hey Pip", "Halo Pip", and custom phrases,
/// plus stripping the wake prefix when a command is spoken in the same breath ("Pip, what's the weather?").
public enum WakePhraseMatcher {
    /// Phonetic variants Whisper commonly produces for short "Pip" utterances across EN/ID/JA accents.
    private static let pipAliases: Set<String> = ["pip", "peep", "pib", "bip", "pipi", "ピップ"]
    private static let greetings: Set<String> = ["hello", "hey", "hi", "halo", "ok", "okay", "yo"]
    /// Accepted only after a greeting: Whisper hears "Hello Pip" as "Hello beep", but a bare "beep" is not a wake.
    private static let pipAliasesAfterGreeting: Set<String> = pipAliases.union(["beep"])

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

        // 2. "hello/hey pip" anywhere in the window (people often say something first), or a bare "pip" at the start
        for (greeting, name) in zip(normalizedTokens, normalizedTokens.dropFirst())
        where greetings.contains(greeting.word) && pipAliasesAfterGreeting.contains(name.word) {
            let rest = cleanTrailing(String(trimmed[name.range.upperBound...]))
            return MatchResult(matchedPhrase: "hello pip", trailingCommand: rest)
        }
        if pipAliases.contains(normalizedTokens[0].word) {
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
        PipLog.debug("wake heard: \(text.prefix(60))")
        return WakePhraseMatcher.match(text, phrases: phrases)
    }
}

/// Events emitted by the continuous low-latency wake-word detector.
public enum WakeWordEvent: Sendable {
    /// Wake phrase heard; user may continue speaking (or already spoke a command in the same breath).
    case triggered(phrase: String)
    /// Complete hands-free utterance captured (from wake trigger through VAD trailing silence endpointing).
    /// The whole clip is transcribed again: the short wake window's text is too rough to act on.
    case commandCaptured(clip: AudioClip)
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
/// - Scores the wake window early (~0.75 s), at 1.4 s, at a pause and at 2.2 s, sliding on while speech continues
/// - Enforces two-stage audio ducking, live TTS output RMS comparison, and a 350 ms post-TTS echo tail guard
/// - Endpoints commands automatically after 700 ms of post-speech silence with hard memory bounds
public actor WakeWordDetector {
    public static let frameSize = 1280                // 80 ms @ 16 kHz
    public static let frameMs = 80
    /// Frames quieter than this (RMS) skip the voice model. Measured room noise sits at 0.002-0.006.
    public static let vadGateRMS: Float = 0.006
    public static let onsetConfirmFrames = 2          // 160 ms continuous speech before entering onset buffer
    public static let earlyCheckSeconds = 0.75        // fast checkpoint for a quick "Hello Pip"
    public static let midCheckSeconds = 1.4
    public static let fullCheckSeconds = 2.2          // a slow or hesitant "Hello ... Pip"
    public static let pauseEndMs = 400                // a shorter gap is still inside the phrase
    public static let overlapSamples = 16_000         // kept when speech runs on, so a phrase is not cut in half
    public static let maxOnsetSamples = 35_200        // 2.2 s
    public static let maxCommandSeconds = 15.0        // 15 s hard cap
    public static let maxCommandSamples = Int(AudioClip.whisperSampleRate * maxCommandSeconds)
    public static let trailingSilenceMs = 700
    public static let noCommandTimeoutMs = 4000

    private enum State {
        case idle
        case onsetBuffering([Float], silentMs: Int, checks: Int)
        case recordingCommand([Float], heardSpeech: Bool, silentMs: Int)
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
    /// Debug-mode heartbeat: the loudest mic level and voice score since the last report.
    private var heardFrames = 0
    private var peakRMS: Float = 0
    private var peakProb: Float = 0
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
        if rms < Self.vadGateRMS {
            // Quiet room: the voice model costs more CPU than the frame is worth, so it is not run.
            speechProb = 0
        } else if let vad {
            speechProb = vad.speechProbability(forFrame: frame)
        } else {
            speechProb = rms >= 0.015 ? 0.85 : 0.0
        }

        heardFrames += 1
        peakRMS = max(peakRMS, rms)
        peakProb = max(peakProb, speechProb)
        if heardFrames >= 60 { // ~5 s
            PipLog.debug("wake monitor peakRMS=\(peakRMS) peakVoice=\(peakProb) needs=\(vadThreshold) ttsActive=\(ttsActive)")
            heardFrames = 0; peakRMS = 0; peakProb = 0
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
            state = .recordingCommand(seed, heardSpeech: true, silentMs: 0)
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
                    state = .onsetBuffering(seed, silentMs: 0, checks: 0)
                }
            } else {
                consecutiveSpeechFrames = 0
            }

        case .onsetBuffering(var buf, var silentMs, var checks):
            preRoll.append(frame) // keeps the pre-roll current for the window after this one
            let room = max(0, Self.maxOnsetSamples - buf.count)
            if room > 0 { buf.append(contentsOf: frame.prefix(room)) }
            silentMs = isSpeech ? 0 : (silentMs + Self.frameMs)
            let durationSec = Double(buf.count) / AudioClip.whisperSampleRate

            let paused = durationSec >= 0.55 && silentMs >= Self.pauseEndMs
            let full = buf.count >= Self.maxOnsetSamples || durationSec >= Self.fullCheckSeconds
            let early = checks == 0 && (durationSec >= Self.earlyCheckSeconds || (durationSec >= 0.48 && silentMs >= 200))
            let mid = checks == 1 && durationSec >= Self.midCheckSeconds

            guard paused || full || early || mid else {
                state = .onsetBuffering(buf, silentMs: silentMs, checks: checks)
                break
            }
            checks += 1
            let phrases = phrasesProvider()
            PipLog.debug("wake window seconds=\(durationSec) rms=\(AudioMath.rms(buf[...]))")
            if let match = await scorer.detectWake(in: buf, phrases: phrases, sensitivity: sensitivity) {
                PipLog.info("wake word detected phrase=\"\(match.matchedPhrase)\" trailingChars=\(match.trailingCommand.count)")
                emit(.triggered(phrase: match.matchedPhrase))
                // A repeated wake phrase ("Hello beep. Hello beep.") is not a command.
                let rest = match.trailingCommand
                let spokeCommand = !rest.isEmpty && WakePhraseMatcher.match(rest, phrases: phrases) == nil
                state = .recordingCommand(buf, heardSpeech: spokeCommand, silentMs: spokeCommand ? silentMs : 0)
            } else if paused {
                state = .idle
                vad?.reset()
            } else if full {
                // Still talking: slide on, so a wake phrase across the boundary is heard whole next time.
                state = .onsetBuffering(Array(buf.suffix(Self.overlapSamples)), silentMs: silentMs, checks: 1)
            } else {
                state = .onsetBuffering(buf, silentMs: silentMs, checks: checks)
            }

        case .recordingCommand(var buf, var heardSpeech, var silentMs):
            let room = max(0, Self.maxCommandSamples - buf.count)
            if room > 0 { buf.append(contentsOf: frame.prefix(room)) }
            if isSpeech {
                heardSpeech = true
                silentMs = 0
            } else {
                silentMs += Self.frameMs
            }
            let durationSec = Double(buf.count) / AudioClip.whisperSampleRate
            if (heardSpeech && silentMs >= Self.trailingSilenceMs) || durationSec >= Self.maxCommandSeconds || buf.count >= Self.maxCommandSamples {
                state = .idle
                vad?.reset()
                emit(.commandCaptured(clip: AudioClip(samples: buf)))
            } else if !heardSpeech && silentMs >= Self.noCommandTimeoutMs {
                state = .idle
                vad?.reset()
                emit(.timedOut)
            } else {
                state = .recordingCommand(buf, heardSpeech: heardSpeech, silentMs: silentMs)
            }
        }
        return emitted
    }
}
