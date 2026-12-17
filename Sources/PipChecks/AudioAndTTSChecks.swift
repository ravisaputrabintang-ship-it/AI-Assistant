import Foundation
import os
import PipCore
import PipEngine

/// Deterministic unit & integration test suites for Requirements 2 & 3:
/// - Lock-free atomics, adaptive noise floor, echo-guarded audio ducking & barge-in
/// - Continuous low-latency wake-word pipeline (early checkpoint, trailing command, silence endpointing, barge-in)
/// - Complex technical vocabulary pronunciation normalization + custom lexicon
/// - Streaming neural TTS (1-sentence lookahead prefetch, odd-byte L16 PCM alignment, speed/volume/ducking hooks, fallback)
enum AudioAndTTSChecks {
    static func run() {
        runAudioDuckingAndBargeInChecks()
        runWakeWordPipelineIntegrationChecks()
        runSpeechPronunciationChecks()
        runStreamingNeuralTTSIntegrationChecks()
        runFullVoiceLoopNoSelfTriggerChecks()
    }

    // MARK: 1. Lock-Free Atomics, Noise Floor, Audio Ducking & Echo-Guarded Barge-In

    private static func runAudioDuckingAndBargeInChecks() {
        Harness.run("AudioDuckingAndBargeIn") {
            let atom = AtomicFloatBox(0.125)
            expectNear(Double(atom.load()), 0.125, tol: 1e-6, "atomicFloatInitial")
            atom.store(0.875)
            expectNear(Double(atom.load()), 0.875, tol: 1e-6, "atomicFloatUpdated")

            // Adaptive noise floor drops quickly on silence and rises slowly on steady noise
            var nf = AdaptiveNoiseFloor(initialRMS: 0.02)
            nf.observeAmbient(0.003)
            expect(nf.floorRMS < 0.017, "noiseFloorDropsFastOnQuiet")
            let afterQuiet = nf.floorRMS
            nf.observeAmbient(0.04)
            expect(nf.floorRMS > afterQuiet && nf.floorRMS < afterQuiet + 0.003, "noiseFloorRisesSlowly")
            expect(nf.speechRMSThreshold(sensitivity: 0.85) < nf.speechRMSThreshold(sensitivity: 0.25), "higherSensitivityLowersThreshold")

            // Self-trigger suppression when barge-in is OFF
            var ctrl = AudioDuckingController()
            let d1 = ctrl.evaluate(micRMS: 0.25, vadSpeechProb: 0.95, ttsActive: true, ttsOutputRMS: 0.10,
                                   nowMs: 100, bargeInEnabled: false, duckingEnabled: true, sensitivity: 0.6)
            expectEqual(d1, .suppress, "suppressesTTSWhenBargeInOff")

            // Post-TTS 350 ms echo tail cooldown suppresses room reverb after TTS stops
            let dTail1 = ctrl.evaluate(micRMS: 0.08, vadSpeechProb: 0.80, ttsActive: false, ttsOutputRMS: 0,
                                       nowMs: 180, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
            expectEqual(dTail1, .suppress, "echoTailSuppressesAt0msAfterStop")
            let dTail2 = ctrl.evaluate(micRMS: 0.08, vadSpeechProb: 0.80, ttsActive: false, ttsOutputRMS: 0,
                                       nowMs: 480, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
            expectEqual(dTail2, .suppress, "echoTailSuppressesAt300msAfterStop")
            let dAfterTail = ctrl.evaluate(micRMS: 0.004, vadSpeechProb: 0.10, ttsActive: false, ttsOutputRMS: 0,
                                           nowMs: 600, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
            if case .allowNormal = dAfterTail {
                expect(true, "allowsNormalAfter350msEchoTail")
            } else {
                expect(false, "expectedAllowNormalAfterEchoTail")
            }

            // Speaker-leak echo (micRMS <= ttsOutputRMS * 1.35) does NOT duck or barge-in
            let dLeak = ctrl.evaluate(micRMS: 0.12, vadSpeechProb: 0.90, ttsActive: true, ttsOutputRMS: 0.10,
                                      nowMs: 700, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
            expectEqual(dLeak, .suppress, "ignoresSpeakerLeakBelowEchoMargin")

            // Two-stage ducking -> transient noise unducks smoothly back to 1.0
            _ = ctrl.evaluate(micRMS: 0.22, vadSpeechProb: 0.92, ttsActive: true, ttsOutputRMS: 0.10,
                              nowMs: 780, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
            let dDuck = ctrl.evaluate(micRMS: 0.22, vadSpeechProb: 0.92, ttsActive: true, ttsOutputRMS: 0.10,
                                      nowMs: 860, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
            expectEqual(dDuck, .duckTTS(gain: AudioDuckingController.duckedGain), "ducksAt160msSpeech")

            _ = ctrl.evaluate(micRMS: 0.01, vadSpeechProb: 0.10, ttsActive: true, ttsOutputRMS: 0.05,
                              nowMs: 940, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
            _ = ctrl.evaluate(micRMS: 0.01, vadSpeechProb: 0.10, ttsActive: true, ttsOutputRMS: 0.05,
                              nowMs: 1020, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
            let dUnduck = ctrl.evaluate(micRMS: 0.01, vadSpeechProb: 0.10, ttsActive: true, ttsOutputRMS: 0.05,
                                        nowMs: 1100, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
            expectEqual(dUnduck, .unduckTTS, "unducksAfterTransientNoise")

            // Sustained 320 ms near-field speech confirms barge-in
            var bargeConfirmed = false
            for step in 0..<4 {
                let ev = ctrl.evaluate(micRMS: 0.25, vadSpeechProb: 0.95, ttsActive: true, ttsOutputRMS: 0.10,
                                       nowMs: 1200 + step * 80, bargeInEnabled: true, duckingEnabled: true, sensitivity: 0.6)
                if ev == .confirmBargeIn { bargeConfirmed = true }
            }
            expect(bargeConfirmed, "confirmsBargeInAt320msSustainedSpeech")
        }
    }

    // MARK: 2. Wake-Word Pipeline Integration Checks

    private final class MockVAD: VADFrameScoring, @unchecked Sendable {
        private let lock = NSLock()
        private var prob: Float = 0
        private var count = 0

        /// How many frames the voice model was run on.
        var calls: Int { lock.withLock { count } }
        func setProb(_ p: Float) { lock.withLock { prob = p } }
        func speechProbability(forFrame samples: [Float]) -> Float { lock.withLock { count += 1; return prob } }
        func reset() {}
    }

    private final class MockWakeScorer: WakeWordScorer, @unchecked Sendable {
        private let lock = NSLock()
        private var nextTranscript: String?
        private var _calls = 0

        var calls: Int { lock.withLock { _calls } }
        func setNext(_ t: String?) { lock.withLock { nextTranscript = t } }

        func detectWake(in samples: [Float], phrases: [String], sensitivity: Double) async -> WakePhraseMatcher.MatchResult? {
            let t = lock.withLock { () -> String? in
                _calls += 1
                return nextTranscript
            }
            guard let t else { return nil }
            return WakePhraseMatcher.match(t, phrases: phrases)
        }
    }

    /// Wakes only when the window holds at least `marked` samples of the marker tone.
    private struct MarkerScorer: WakeWordScorer {
        let marked: Int
        func detectWake(in samples: [Float], phrases: [String], sensitivity: Double) async -> WakePhraseMatcher.MatchResult? {
            samples.filter { $0 > 0.15 }.count >= marked ? WakePhraseMatcher.match("hello pip", phrases: phrases) : nil
        }
    }

    private static func wakes(lead: Int, phrase: Int, needs: Int) throws -> Bool {
        try runBlocking { () async -> Bool in
            let vad = MockVAD()
            vad.setProb(0.95)
            let detector = WakeWordDetector(ringBuffer: SPSCRingBuffer(minimumCapacity: 16_384), vad: vad,
                                            scorer: MarkerScorer(marked: needs * WakeWordDetector.frameSize),
                                            phrases: { ["hello pip"] }, sensitivity: { 0.6 }, bargeIn: { false })
            var woke = false
            let frames = [Float](repeating: 0.12, count: lead) + [Float](repeating: 0.2, count: phrase)
                + [Float](repeating: 0.002, count: 8)
            for (i, level) in frames.enumerated() {
                if level < 0.01 { vad.setProb(0.05) }
                let events = await detector.processFrameForTesting(
                    [Float](repeating: level, count: WakeWordDetector.frameSize), nowMs: i * 80)
                for event in events { if case .triggered = event { woke = true } }
            }
            return woke
        }
    }

    private static func runWakeWordPipelineIntegrationChecks() {
        Harness.run("QuietRoomSkipsVoiceModel") {
            let vad = MockVAD()
            vad.setProb(0.9)
            let detector = WakeWordDetector(ringBuffer: SPSCRingBuffer(minimumCapacity: 16_384), vad: vad,
                                            scorer: MarkerScorer(marked: 0), phrases: { ["hello pip"] },
                                            sensitivity: { 0.6 }, bargeIn: { false })
            let hum = [Float](repeating: 0.002, count: WakeWordDetector.frameSize)
            try runBlocking { () async -> Void in
                for i in 0..<50 { _ = await detector.processFrameForTesting(hum, nowMs: i * 80) }
            }
            expectEqual(vad.calls, 0, "quietFramesNeverRunTheVoiceModel")
        }

        Harness.run("WakeWindowCoversRealSpeech") {
            expect(try wakes(lead: 0, phrase: 22, needs: 20), "slowPhraseFitsTheWindow")
            expect(try wakes(lead: 30, phrase: 12, needs: 11), "phraseAfterOtherTalkIsNotCutInHalf")
            for text in ["Ok hello pip.", "Um, hey Pip, what time is it?"] {
                expect(WakePhraseMatcher.match(text, phrases: ["hello pip"]) != nil, "greetingMidWindowWakes \(text)")
            }
            expectEqual(WakePhraseMatcher.match("Um, hey Pip, what time is it?", phrases: ["hello pip"])?.trailingCommand,
                        "what time is it", "commandAfterMidWindowWake")
            expect(WakePhraseMatcher.match("I like to say pip", phrases: ["hello pip"]) == nil, "barePipMidSentenceDoesNotWake")
        }

        Harness.run("WakeWordPipelineIntegration") {
            // Whisper hears the synthetic and many real "Hello Pip" openings as "Hello beep".
            expectEqual(WakePhraseMatcher.match("Hello beep.", phrases: ["pip", "hello pip"])?.matchedPhrase,
                        "hello pip", "greetingPlusBeepWakes")
            expect(WakePhraseMatcher.match("Beep.", phrases: ["pip", "hello pip"]) == nil, "bareBeepDoesNotWake")

            let (idleCalls, spikeCalls, earlyTriggered, capturedEarly, capturedSeconds, bargeDuckSeen, bargeTriggered) = try runBlocking {
                () async -> (Int, Int, Bool, Bool, Double, Bool, Bool) in
                let ring = SPSCRingBuffer(minimumCapacity: 16_384)
                let vad = MockVAD()
                let scorer = MockWakeScorer()
                let ttsRMSBox = AtomicFloatBox(0.08)

                let detector = WakeWordDetector(
                    ringBuffer: ring,
                    vad: vad,
                    scorer: scorer,
                    phrases: { ["pip", "hello pip"] },
                    sensitivity: { 0.6 },
                    bargeIn: { true },
                    duckingEnabled: { true },
                    ttsOutputRMS: { ttsRMSBox.load() }
                )

                let quietFrame = [Float](repeating: 0.002, count: WakeWordDetector.frameSize)
                let speechFrame = [Float](repeating: 0.12, count: WakeWordDetector.frameSize)
                let bargeFrame = [Float](repeating: 0.25, count: WakeWordDetector.frameSize)

                var t = 0
                // 1. Quiet frames -> 0 scorer calls (low idle CPU)
                vad.setProb(0.05)
                for _ in 0..<8 {
                    _ = await detector.processFrameForTesting(quietFrame, nowMs: t)
                    t += 80
                }
                let callsAfterIdle = scorer.calls

                // 2. Single 80 ms click/spike (< 160 ms onsetConfirmFrames) -> still 0 scorer calls
                vad.setProb(0.90)
                _ = await detector.processFrameForTesting(speechFrame, nowMs: t); t += 80
                vad.setProb(0.05)
                _ = await detector.processFrameForTesting(quietFrame, nowMs: t); t += 80
                let callsAfterSpike = scorer.calls

                // 3. The wake window's text only triggers; the command is the full clip, ended by silence
                scorer.setNext("Hello beep. Hello beep.")
                var sawTrigger = false
                var capturedEarly = false
                var capturedSeconds = 0.0
                vad.setProb(0.95)
                for _ in 0..<6 {
                    let evs = await detector.processFrameForTesting(speechFrame, nowMs: t); t += 80
                    for ev in evs { if case .triggered = ev { sawTrigger = true } }
                }
                // A pause right after the wake phrase must not end the turn with the wake phrase as the command
                vad.setProb(0.05)
                for _ in 0..<12 {
                    let evs = await detector.processFrameForTesting(quietFrame, nowMs: t); t += 80
                    for ev in evs { if case .commandCaptured = ev { capturedEarly = true } }
                }
                // Then the command is spoken and 720 ms of silence ends it
                vad.setProb(0.95)
                for _ in 0..<10 {
                    _ = await detector.processFrameForTesting(speechFrame, nowMs: t); t += 80
                }
                vad.setProb(0.05)
                for _ in 0..<10 {
                    let evs = await detector.processFrameForTesting(quietFrame, nowMs: t); t += 80
                    for ev in evs { if case .commandCaptured(let clip) = ev { capturedSeconds = clip.duration } }
                }

                // 4. Active TTS + sustained loud near-field voice -> ducks at 160 ms, confirms barge-in at 320 ms
                await detector.setTTSActive(true)
                vad.setProb(0.95)
                var sawDuck = false
                var sawBarge = false
                for _ in 0..<5 {
                    let evs = await detector.processFrameForTesting(bargeFrame, nowMs: t); t += 80
                    for ev in evs {
                        if case .duckingChanged(let g) = ev, g < 0.5 { sawDuck = true }
                        if case .bargeInTriggered = ev { sawBarge = true }
                    }
                }
                return (callsAfterIdle, callsAfterSpike, sawTrigger, capturedEarly, capturedSeconds, sawDuck, sawBarge)
            }

            expectEqual(idleCalls, 0, "idleSilenceNeverInvokesScorer")
            expectEqual(spikeCalls, 0, "single80msSpikeIgnored")
            expect(earlyTriggered, "earlyCheckpointTriggersWakeWord")
            expect(!capturedEarly, "pauseAfterWakePhraseDoesNotEndTheTurn")
            expect(capturedSeconds > 1.5, "commandClipHoldsTheSpokenCommand")
            expect(bargeDuckSeen, "emitsDuckingBeforeBargeIn")
            expect(bargeTriggered, "emitsBargeInTriggeredOnSustainedSpeech")
        }
    }

    // MARK: 3. Complex Vocabulary Pronunciation Normalization Checks

    private static func runSpeechPronunciationChecks() {
        Harness.run("SpeechPronunciation") {
            let neural1 = SpeechPronunciationNormalizer.normalize(
                "Weather is 29°C with 15 km/h wind; latency is 42ms at 24kHz for $49.99.",
                profile: .neural
            )
            expect(neural1.contains("29 degrees Celsius"), "normalizesCelsius")
            expect(neural1.contains("15 kilometers per hour"), "normalizesKmh")
            expect(neural1.contains("42 milliseconds"), "normalizesMs")
            expect(neural1.contains("24 kilohertz"), "normalizesKHz")
            expect(neural1.contains("49 dollars and 99 cents"), "normalizesCurrency")

            let neuralKeys = SpeechPronunciationNormalizer.normalize("Press ⌘⇧Space to open v2.14.3.", profile: .neural)
            expect(neuralKeys.contains("Command Shift Space"), "normalizesKeyboardGlyphs")
            expect(neuralKeys.contains("version 2 point 14 point 3"), "normalizesVersionTag")

            let neuralURL = SpeechPronunciationNormalizer.normalize("Check https://api.open-meteo.com/v1/forecast?lat=0&lon=0 now.", profile: .neural)
            expect(neuralURL.contains("api dot open-meteo dot com") && !neuralURL.contains("forecast"), "condensesBareURL")

            let neuralCode = SpeechPronunciationNormalizer.normalize(
                "AudioDuckingController updates audio_ducking_gain on MacBook YouTube SwiftUI GitHub.",
                profile: .neural
            )
            expect(neuralCode.contains("Audio Ducking Controller"), "splitsCamelCaseIdentifier")
            expect(neuralCode.contains("audio ducking gain"), "splitsSnakeCaseIdentifier")
            expect(neuralCode.contains("MacBook") && neuralCode.contains("YouTube") && neuralCode.contains("SwiftUI") && neuralCode.contains("GitHub"), "preservesBrandProperNouns")

            // System profile expands technical acronyms; neural profile keeps them clean
            let sysTech = SpeechPronunciationNormalizer.normalize("Run kubectl and nginx on macOS with SQL and API.", profile: .system)
            expect(sysTech.contains("kube control") && sysTech.contains("engine X") && sysTech.contains("Mac O S") && sysTech.contains("sequel") && sysTech.contains("A P I"), "systemExpandsTechTerms")

            let neuralTech = SpeechPronunciationNormalizer.normalize("Run kubectl on macOS.", profile: .neural)
            expect(neuralTech.contains("kubectl") && neuralTech.contains("macOS"), "neuralKeepsNaturalTechTerms")

            // Custom pronunciation override wins case-insensitively
            let custom = SpeechPronunciationNormalizer.normalize("Open Canva now.", profile: .neural, overrides: ["canva": "Can-vah"])
            expectEqual(custom, "Open Can-vah now.", "customOverrideApplied")
        }
    }

    // MARK: 4. Streaming Neural TTS Pipelining, Odd-Byte Alignment & Config Hooks

    private final class MockNeuralTTSClient: NeuralTTSStreamingClient, @unchecked Sendable {
        struct Request: Sendable {
            let text: String
            let voice: String
            let style: String?
        }

        private let lock = NSLock()
        private var _requests: [Request] = []
        private var _failNext = false
        private let chunksByText: [String: [Data]]
        private let delayMs: Int

        init(chunksByText: [String: [Data]] = [:], delayMs: Int = 20) {
            self.chunksByText = chunksByText
            self.delayMs = delayMs
        }

        var requests: [Request] { lock.withLock { _requests } }
        func setFail(_ fail: Bool) { lock.withLock { _failNext = fail } }

        func streamNeuralTTS(text: String, voice: String, style: String?, ttsModel: String) -> AsyncThrowingStream<Data, Error> {
            let shouldFail = lock.withLock { () -> Bool in
                _requests.append(Request(text: text, voice: voice, style: style))
                return _failNext
            }
            let payload = chunksByText[text] ?? [Data([0x00, 0x10, 0x00, 0x20])]
            let dMs = delayMs
            return AsyncThrowingStream { cont in
                let task = Task {
                    if shouldFail {
                        cont.finish(throwing: URLError(.notConnectedToInternet))
                        return
                    }
                    for chunk in payload {
                        if Task.isCancelled {
                            cont.finish(throwing: CancellationError())
                            return
                        }
                        if dMs > 0 { try? await Task.sleep(for: .milliseconds(dMs)) }
                        cont.yield(chunk)
                    }
                    cont.finish()
                }
                cont.onTermination = { _ in task.cancel() }
            }
        }
    }

    @MainActor
    private final class MockPCMStreamPlayer: PCMStreamPlayer {
        private let rmsBox = AtomicFloatBox(0)
        public private(set) var receivedChunks: [Data] = []
        public private(set) var appliedSpeed: Float = 1.0
        public private(set) var appliedVolume: Float = 1.0
        public private(set) var lastDuckGain: Float = 1.0
        public private(set) var stopCount = 0
        public private(set) var chimeCount = 0
        public private(set) var isPlaying = false

        var onPlaybackStarted: (() -> Void)?
        var onPlaybackDrained: (() -> Void)?
        nonisolated var currentOutputRMS: Float { rmsBox.load() }
        var holdPlaybackUntilManualDrain = false
        private(set) var streamCompleted = false

        func enqueuePCM24kMonoL16(_ pcmData: Data, generation: UInt64) {
            let wasPlaying = isPlaying
            isPlaying = true
            receivedChunks.append(pcmData)
            rmsBox.store(0.25)
            if !wasPlaying { onPlaybackStarted?() }
        }

        func markStreamComplete(generation: UInt64) {
            streamCompleted = true
            guard !holdPlaybackUntilManualDrain else { return }
            isPlaying = false
            rmsBox.store(0)
            onPlaybackDrained?()
        }

        func finishPlayback() {
            isPlaying = false
            rmsBox.store(0)
            onPlaybackDrained?()
        }

        func applyConfig(speed: Float, volume: Float) {
            appliedSpeed = speed
            appliedVolume = volume
        }

        func setDuckingGain(_ gain: Float, rampMs: Int) {
            lastDuckGain = gain
        }

        func playWakeChime(volume: Float) {
            chimeCount += 1
        }

        func stop() {
            stopCount += 1
            isPlaying = false
            rmsBox.store(0)
        }
    }

    @MainActor
    private final class MockFallbackTTS: TTSEngine {
        var isSpeaking = false
        var onFirstAudio: (() -> Void)?
        var onFinished: (() -> Void)?
        private(set) var spoken: [String] = []
        private(set) var lastConfig: TTSConfig?
        private(set) var lastDuckGain: Float = 1.0

        func enqueue(_ sentence: String, languageCode: String) {
            spoken.append(sentence)
            onFirstAudio?()
            onFinished?()
        }
        func applyConfig(_ config: TTSConfig) { lastConfig = config }
        func setDuckingGain(_ gain: Float, rampMs: Int) { lastDuckGain = gain }
        func stop() { isSpeaking = false }
    }

    private static func runStreamingNeuralTTSIntegrationChecks() {
        Harness.run("StreamingNeuralTTS") {
            // 1. Odd-byte 16-bit L16 PCM chunk alignment (3 bytes + 5 bytes = 4 exact samples, zero loss)
            var carry: UInt8? = nil
            // Samples: 0x0100 (256), 0x0200 (512), 0x0300 (768), -32768 (0x8000)
            let chunkA = Data([0x00, 0x01, 0x00])             // 1 full sample + 1 odd byte (0x00)
            let chunkB = Data([0x02, 0x00, 0x03, 0x00, 0x80]) // completes sample 2 + samples 3 & 4
            let sA = AVAudioPCMStreamPlayer.decodeAlignedL16Samples(chunkA, pendingOddByte: &carry)
            expectEqual(sA.count, 1, "oddChunkADecodes1Sample")
            expectEqual(carry, 0x00, "oddChunkACarriesLastByte")
            let sB = AVAudioPCMStreamPlayer.decodeAlignedL16Samples(chunkB, pendingOddByte: &carry)
            expectEqual(sB.count, 3, "oddChunkBDecodes3AlignedSamples")
            expectEqual(carry, nil, "carryClearedAfterAlignment")
            expectNear(Double(sA[0]), 256.0 / 32768.0, tol: 1e-6, "sample1Exact")
            expectNear(Double(sB[0]), 512.0 / 32768.0, tol: 1e-6, "sample2ExactAcrossBoundary")
            expectNear(Double(sB[1]), 768.0 / 32768.0, tol: 1e-6, "sample3Exact")
            expectNear(Double(sB[2]), -1.0, tol: 1e-6, "sample4MinInt16Exact")

            // 2. TTSConfig speed/volume/style & PipSettings round-trip
            let fastCfg = TTSConfig(voiceName: "Zephyr", speakingSpeed: 1.35, volume: 0.72)
            expect(fastCfg.avSpeechRate > SpeechStyle.rate, "fastSpeedRaisesAVSpeechRate")
            expect(fastCfg.effectiveGeminiStyle.contains("speaking briskly"), "fastSpeedAddsGeminiPacingStyle")
            let slowCfg = TTSConfig(voiceName: "Aoede", speakingSpeed: 0.80, volume: 0.50)
            expect(slowCfg.avSpeechRate < SpeechStyle.rate, "slowSpeedLowersAVSpeechRate")
            expect(slowCfg.effectiveGeminiStyle.contains("unhurriedly"), "slowSpeedAddsGeminiPacingStyle")

            let suite = "pip.audio.tts.checks.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = PipSettings(defaults: defaults)
            settings.ttsSpeed = 1.25
            settings.ttsVolume = 0.65
            settings.ttsDuckingEnabled = false
            settings.wakeChimeEnabled = false
            settings.pronunciationOverrides = ["Canva": "Can-vah"]
            let reread = PipSettings(defaults: defaults)
            expectNear(Double(reread.ttsSpeed), 1.25, tol: 0.001, "roundTripTTSSpeed")
            expectNear(Double(reread.ttsVolume), 0.65, tol: 0.001, "roundTripTTSVolume")
            expectEqual(reread.ttsDuckingEnabled, false, "roundTripTTSDucking")
            expectEqual(reread.wakeChimeEnabled, false, "roundTripWakeChime")
            expectEqual(reread.pronunciationOverrides, ["Canva": "Can-vah"], "roundTripPronunciations")

            // 3. End-to-end pipelined GeminiNeuralTTSEngine + TTSRouter integration test
            let summary = try runMainActorBlocking { () async -> (
                chunks: [Data],
                reqCount: Int,
                voiceUsed: String?,
                speedApplied: Float,
                volApplied: Float,
                duckApplied: Float,
                finishedCount: Int,
                fallbackSpoken: [String]
            ) in
                let c1 = Data([0x01, 0x00, 0x02, 0x00])
                let c2 = Data([0x03, 0x00, 0x04, 0x00])
                let mockClient = MockNeuralTTSClient(
                    chunksByText: [
                        "First check took 42 milliseconds.": [c1],
                        "Second sentence is prefetched.": [c2],
                    ],
                    delayMs: 15
                )
                let player = MockPCMStreamPlayer()
                let fallback = MockFallbackTTS()
                var cfg = TTSConfig(voiceName: "Zephyr", speakingSpeed: 1.2, volume: 0.8)

                let neural = GeminiNeuralTTSEngine(
                    clientProvider: { mockClient },
                    configProvider: { cfg },
                    pcmPlayer: player,
                    fallback: fallback
                )
                let router = TTSRouter(
                    neural: neural,
                    system: fallback,
                    providerChoice: { .auto },
                    isOnline: { true }
                )

                var doneCount = 0
                router.onFinished = { doneCount += 1 }
                cfg.speakingSpeed = 1.3
                cfg.volume = 0.75
                router.applyConfig(cfg)
                router.setDuckingGain(0.20, rampMs: 25)

                router.enqueue("First check took 42ms.", languageCode: "en")
                router.enqueue("Second sentence is prefetched.", languageCode: "en")

                // Wait until both pipelined sentences finish streaming and draining
                for _ in 0..<40 {
                    if doneCount > 0 { break }
                    try? await Task.sleep(for: .milliseconds(15))
                }

                // Trigger fallback when neural client fails before yielding audio
                mockClient.setFail(true)
                router.enqueue("Fallback sentence.", languageCode: "en")
                for _ in 0..<25 {
                    if !fallback.spoken.isEmpty { break }
                    try? await Task.sleep(for: .milliseconds(15))
                }

                return (
                    player.receivedChunks,
                    mockClient.requests.count,
                    mockClient.requests.first?.voice,
                    player.appliedSpeed,
                    player.appliedVolume,
                    player.lastDuckGain,
                    doneCount,
                    fallback.spoken
                )
            }

            expectEqual(summary.chunks, [Data([0x01, 0x00, 0x02, 0x00]), Data([0x03, 0x00, 0x04, 0x00])], "streamsPipelinedChunksInStrictOrder")
            expectEqual(summary.reqCount, 3, "sentTwoPipelinedPlusOneFailedRequest")
            expectEqual(summary.voiceUsed, "Zephyr", "propagatedConfiguredVoice")
            expectNear(Double(summary.speedApplied), 1.3, tol: 0.001, "propagatedSpeakingSpeed")
            expectNear(Double(summary.volApplied), 0.75, tol: 0.001, "propagatedOutputVolume")
            expectNear(Double(summary.duckApplied), 0.20, tol: 0.001, "propagatedDuckingGain")
            expect(summary.finishedCount >= 1, "firedOnFinishedAfterDrain")
            expectEqual(summary.fallbackSpoken, ["Fallback sentence."], "fellBackCleanlyOnNeuralError")
        }
    }

    // MARK: 5. Full Loop: Wake-Word -> STT -> Response -> Streaming Neural TTS -> Zero Self-Trigger

    private static func runFullVoiceLoopNoSelfTriggerChecks() {
        Harness.run("FullVoiceLoopNoSelfTrigger") {
            let result = try runMainActorBlocking { () async -> (
                triggeredPhrase: String?,
                capturedCommand: Bool,
                streamedSentences: [String],
                echoScorerCalls: Int,
                echoSelfTriggers: Int,
                tailSelfTriggers: Int,
                reTriggeredAfterCooldown: Bool
            ) in
                let ring = SPSCRingBuffer(minimumCapacity: 16_384)
                let vad = MockVAD()
                let scorer = MockWakeScorer()

                let c1 = Data([0x10, 0x00, 0x20, 0x00])
                let c2 = Data([0x30, 0x00, 0x40, 0x00])
                let mockClient = MockNeuralTTSClient(
                    chunksByText: [
                        "It is 29 degrees Celsius in Jakarta.": [c1],
                        "Have a great day!": [c2],
                    ],
                    delayMs: 15
                )
                let player = MockPCMStreamPlayer()
                player.holdPlaybackUntilManualDrain = true
                let fallback = MockFallbackTTS()
                let cfg = TTSConfig(voiceName: "Kore", speakingSpeed: 1.0, volume: 0.95)
                let neural = GeminiNeuralTTSEngine(
                    clientProvider: { mockClient },
                    configProvider: { cfg },
                    pcmPlayer: player,
                    fallback: fallback
                )
                let router = TTSRouter(
                    neural: neural,
                    system: fallback,
                    providerChoice: { .auto },
                    isOnline: { true }
                )

                let detector = WakeWordDetector(
                    ringBuffer: ring,
                    vad: vad,
                    scorer: scorer,
                    phrases: { ["pip", "hello pip"] },
                    sensitivity: { 0.6 },
                    bargeIn: { true },
                    duckingEnabled: { true },
                    ttsOutputRMS: { player.currentOutputRMS }
                )

                router.onFirstAudio = {
                    Task { await detector.setTTSActive(true) }
                }
                router.onFinished = {
                    Task { await detector.setTTSActive(false) }
                }

                // 1. User says "Hello Pip, what's the weather?"
                let speechFrame = [Float](repeating: 0.14, count: WakeWordDetector.frameSize)
                let quietFrame = [Float](repeating: 0.002, count: WakeWordDetector.frameSize)
                scorer.setNext("Hello Pip, what's the weather?")
                vad.setProb(0.95)
                var t = 0
                var trigPhrase: String?
                var capturedCmd = false

                for _ in 0..<6 {
                    let evs = await detector.processFrameForTesting(speechFrame, nowMs: t); t += 80
                    for ev in evs {
                        if case .triggered(let p) = ev { trigPhrase = p }
                        if case .commandCaptured = ev { capturedCmd = true }
                    }
                }
                vad.setProb(0.05)
                for _ in 0..<10 {
                    let evs = await detector.processFrameForTesting(quietFrame, nowMs: t); t += 80
                    for ev in evs {
                        if case .triggered(let p) = ev { trigPhrase = p }
                        if case .commandCaptured = ev { capturedCmd = true }
                    }
                }

                // 2. Response streams through SentenceSplitter + AnswerText.spoken -> TTSRouter -> Neural TTS
                var splitter = SentenceSplitter()
                let llmResponse = "It is **29°C** in Jakarta. Have a great day!"
                for s in splitter.consume(llmResponse) {
                    let clean = AnswerText.spoken(s)
                    if !clean.isEmpty { router.enqueue(clean, languageCode: "en") }
                }
                if let rest = splitter.finish() {
                    let clean = AnswerText.spoken(rest)
                    if !clean.isEmpty { router.enqueue(clean, languageCode: "en") }
                }

                // Wait for streaming synthesis to enqueue into player while speaker playback remains active
                for _ in 0..<40 {
                    if player.streamCompleted { break }
                    try? await Task.sleep(for: .milliseconds(15))
                }
                await detector.setTTSActive(true)

                // 3. While TTS is active, feed speaker-echo frames (micRMS 0.20 <= 0.25 * 1.35) even with scorer primed to "Pip"
                scorer.setNext("Pip")
                let callsBeforeEcho = scorer.calls
                let echoFrame = [Float](repeating: 0.20, count: WakeWordDetector.frameSize)
                vad.setProb(0.95)
                var echoTriggers = 0
                for _ in 0..<8 {
                    let evs = await detector.processFrameForTesting(echoFrame, nowMs: t); t += 80
                    for ev in evs {
                        switch ev {
                        case .triggered, .bargeInTriggered, .commandCaptured:
                            echoTriggers += 1
                        default:
                            break
                        }
                    }
                }
                let echoCalls = scorer.calls - callsBeforeEcho

                // Simulate speaker hardware finishing playback -> sets ttsActive = false at `t`
                player.finishPlayback()
                await detector.setTTSActive(false)
                // Feed one frame at `t` to arm the 350 ms echo-tail cooldown from `t`, then 3 more frames (< 350 ms)
                var tailTriggers = 0
                for _ in 0..<4 { // 4 * 80 ms = 320 ms < 350 ms tail guard
                    let evs = await detector.processFrameForTesting(echoFrame, nowMs: t); t += 80
                    for ev in evs {
                        if case .triggered = ev { tailTriggers += 1 }
                    }
                }

                // 5. After echo-tail cooldown expires, user says "Pip" again -> triggers normally
                t += 120
                var reTriggered = false
                for _ in 0..<8 {
                    let evs = await detector.processFrameForTesting(speechFrame, nowMs: t); t += 80
                    for ev in evs {
                        if case .triggered = ev { reTriggered = true }
                    }
                }

                return (
                    trigPhrase,
                    capturedCmd,
                    mockClient.requests.map(\.text),
                    echoCalls,
                    echoTriggers,
                    tailTriggers,
                    reTriggered
                )
            }

            expectEqual(result.triggeredPhrase, "hello pip", "loopTriggersHelloPip")
            expect(result.capturedCommand, "loopCapturesCommand")
            expectEqual(result.streamedSentences, ["It is 29 degrees Celsius in Jakarta.", "Have a great day!"], "loopNormalizesAndStreamsSentences")
            expectEqual(result.echoScorerCalls, 0, "loopZeroScorerCallsDuringTTSEcho")
            expectEqual(result.echoSelfTriggers, 0, "loopZeroSelfTriggersDuringTTS")
            expectEqual(result.tailSelfTriggers, 0, "loopZeroSelfTriggersDuringEchoTail")
            expect(result.reTriggeredAfterCooldown, "loopResumesWakeDetectionAfterCooldown")
        }
    }
}
