// pipctl: headless CLI for PipEngine (STT, routing, voices, TTS, weather, location, UI inspection).
import Foundation
import PipCore
import PipEngine
import PipServices

func usage() -> Never {
    print("""
    usage:
      pipctl stt [--langs en,id,ja] <audio file>...   transcribe + detect language
      pipctl route "<question>" ...                   could it be about the screen? (yes/no, by words)
      pipctl voices [--langs en,id,ja]                 chosen voice per language
      pipctl say --lang <code> [--stream] "<text>"     speak (--stream: 20 chars / 50 ms)
      pipctl weather [--online] [city]                 live Open-Meteo weather check
      pipctl stt-profile [--model PATH] [--audio-ctx N] [--runs N] <audio file>...
      pipctl wake <audio file>...                      replay through the hands-free wake detector
    """)
    exit(64)
}

func ms(_ d: Duration) -> Int {
    Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
}

func stt(_ args: [String]) throws {
    var langs = PipSettings.defaultLanguages
    var homeArg: String?
    var files: [String] = []
    var i = 0
    while i < args.count {
        if args[i] == "--langs", i + 1 < args.count {
            langs = args[i + 1].split(separator: ",").map(String.init)
            i += 2
        } else if args[i] == "--home", i + 1 < args.count {
            homeArg = args[i + 1] == "none" ? "" : args[i + 1]
            i += 2
        } else {
            files.append(args[i])
            i += 1
        }
    }
    guard !files.isEmpty else { usage() }
    let home = homeArg.map { $0.isEmpty ? nil : $0 }
        ?? LanguageCheck.homeLanguage(systemLanguages: Locale.preferredLanguages, preferred: langs)

    WhisperEngine.silenceLogs()
    let loadStart = ContinuousClock.now
    let recognizer = try SpeechRecognizer()
    print("model loaded in \(ms(ContinuousClock.now - loadStart))ms; preferred=\(langs.joined(separator: ",")) home=\(home ?? "none")")

    for file in files {
        let clip = AudioMath.trimSilence(try AudioFileIO.load(URL(fileURLWithPath: file)))
        let name = (file as NSString).lastPathComponent
        guard let t = try recognizer.recognize(clip, preferred: langs, home: home) else {
            print("\(name): (no speech) clip=\(String(format: "%.2f", clip.duration))s")
            continue
        }
        let top = t.topLanguages.map { "\($0.0)=\(String(format: "%.2f", $0.1))" }.joined(separator: " ")
        let ns = t.noSpeechProb.map { String(format: "%.2f", $0) } ?? "-"
        print("\(name): lang=\(t.language)\(t.overridden ? " (overridden\(t.reason.map { ": " + $0 } ?? ""))" : "") top=[\(top)] "
              + "noSpeech=\(ns) clip=\(String(format: "%.2f", clip.duration))s stt=\(t.ms)ms")
        print("  text: \(t.text)")
    }
}

func sttProfile(_ args: [String]) throws {
    var model = AppPaths.modelsDir().appendingPathComponent(SpeechRecognizer.modelFileName).path
    var audioCtx: Int32 = 0
    var runs = 1
    var forced: String?
    var files: [String] = []
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--model" where i + 1 < args.count: model = args[i + 1]; i += 2
        case "--audio-ctx" where i + 1 < args.count: audioCtx = Int32(args[i + 1]) ?? 0; i += 2
        case "--runs" where i + 1 < args.count: runs = Int(args[i + 1]) ?? 1; i += 2
        case "--force-lang" where i + 1 < args.count: forced = args[i + 1]; i += 2
        default: files.append(args[i]); i += 1
        }
    }
    guard !files.isEmpty else { usage() }

    WhisperEngine.silenceLogs()
    let t0 = ContinuousClock.now
    let engine = try WhisperEngine(modelPath: model)
    print("model=\((model as NSString).lastPathComponent) load=\(ms(ContinuousClock.now - t0))ms audio_ctx=\(audioCtx)")

    for file in files {
        let clip = AudioMath.trimSilence(try AudioFileIO.load(URL(fileURLWithPath: file)))
        for run in 1...runs {
            let a = ContinuousClock.now
            let probs = try engine.detectLanguage(clip.samples)
            let b = ContinuousClock.now
            let lang = forced ?? probs.max(by: { $0.value < $1.value })?.key ?? "en"
            let r = try engine.transcribeScored(clip.samples, language: lang, audioContext: audioCtx)
            let c = ContinuousClock.now
            let top = probs.sorted { $0.value > $1.value }.prefix(3).map { "\($0.key)=\(String(format: "%.2f", $0.value))" }
            print("\((file as NSString).lastPathComponent) run\(run): detect=\(ms(b - a))ms "
                  + "transcribe=\(ms(c - b))ms total=\(ms(c - a))ms audio=[\(top.joined(separator: " "))] lang=\(lang) "
                  + "p=\(r.meanTokenProb.map { String(format: "%.3f", $0) } ?? "-") text=\(r.text)")
        }
    }
}

/// The real Whisper wake scorer, printing each window the detector asks about.
struct LoggingWakeScorer: WakeWordScorer {
    let engine: WhisperEngine
    func detectWake(in samples: [Float], phrases: [String], sensitivity: Double) async -> WakePhraseMatcher.MatchResult? {
        let text = await engine.transcribeWakeWindowAsync(samples, phrases: phrases) ?? "(nil)"
        print("    detector window \(String(format: "%.2f", Double(samples.count) / AudioClip.whisperSampleRate))s: \"\(text.prefix(60))\"")
        return WakePhraseMatcher.match(text, phrases: phrases)
    }
}

/// Replays a clip through the hands-free detector exactly as the app feeds it (80 ms frames),
/// printing what the voice detector and the wake transcription produced.
func wake(_ files: [String]) async throws {
    guard !files.isEmpty else { usage() }
    WhisperEngine.silenceLogs()
    let recognizer = try SpeechRecognizer()
    let vad = SileroVAD()
    print("vad loaded=\(vad != nil)")
    for file in files {
        let samples = try AudioFileIO.load(URL(fileURLWithPath: file)).samples
            + [Float](repeating: 0, count: 16_000) // trailing silence so the detector can finish
        let frames = stride(from: 0, to: samples.count, by: WakeWordDetector.frameSize).map {
            Array(samples[$0..<min($0 + WakeWordDetector.frameSize, samples.count)])
        }
        let probs = frames.map { vad?.speechProbability(forFrame: $0) ?? -1 }
        vad?.reset()
        let rms = frames.map { AudioMath.rms($0[...]) }
        print("\((file as NSString).lastPathComponent): frames=\(frames.count) "
              + "maxProb=\(String(format: "%.2f", probs.max() ?? 0)) framesOver0.55=\(probs.filter { $0 >= 0.55 }.count) "
              + "maxRMS=\(String(format: "%.3f", rms.max() ?? 0))")
        for seconds in [WakeWordDetector.earlyCheckSeconds, WakeWordDetector.fullCheckSeconds] {
            let window = Array(samples.prefix(Int(seconds * AudioClip.whisperSampleRate)))
            let a = ContinuousClock.now
            let text = await recognizer.engine.transcribeWakeWindowAsync(window) ?? "(nil)"
            print("  wake text of first \(seconds) s (\(ms(ContinuousClock.now - a))ms): \"\(text)\"")
        }
        let settings = PipSettings()
        let detector = WakeWordDetector(
            ringBuffer: SPSCRingBuffer(minimumCapacity: 1024), vad: vad,
            scorer: LoggingWakeScorer(engine: recognizer.engine),
            phrases: { settings.wakeWordPhrases }, sensitivity: { settings.wakeWordSensitivity },
            bargeIn: { false })
        var events: [String] = []
        for (i, frame) in frames.enumerated() {
            for e in await detector.processFrameForTesting(frame, nowMs: i * WakeWordDetector.frameMs) {
                switch e {
                case .triggered(let p): events.append("\(i * 80)ms triggered(\(p))")
                case .commandCaptured(let c): events.append("\(i * 80)ms command \(String(format: "%.1f", c.duration))s")
                case .timedOut: events.append("\(i * 80)ms timedOut")
                default: break
                }
            }
        }
        print("  events: \(events.isEmpty ? "none" : events.joined(separator: ", "))")
    }
}

func weather(_ args: [String]) async throws {
    let allowNet = args.contains("--online") || PipSettings().allowInternet
    let city = args.filter { $0 != "--online" }.joined(separator: " ")
    let wx = WeatherService(internetAllowed: { allowNet }, weatherEnabled: { true })
    let loc = LocationService(weatherService: wx, internetAllowed: { allowNet }, ipFallbackEnabled: { true })
    let resolved = city.isEmpty ? await loc.resolve() : nil
    let snap = try await wx.weather(forCity: city.isEmpty ? nil : city, fallbackLocation: resolved)
    print(snap.summary(unit: PipSettings().temperatureUnit))
}

@MainActor
func voices(_ args: [String]) {
    var langs = PipSettings.defaultLanguages
    if let i = args.firstIndex(of: "--langs"), i + 1 < args.count { langs = args[i + 1].split(separator: ",").map(String.init) }
    let speaker = Speaker()
    for code in langs {
        let (voice, missing) = speaker.voice(for: code)
        let name = LanguageInfo.englishName(for: code)
        if missing {
            print("\(code): MISSING — \(VoiceRanker.missingVoiceMessage(languageName: name))")
        } else if let v = voice {
            print("\(code): \(v.name) (\(v.language), quality \(v.quality.rawValue)) \(v.identifier)")
        }
    }
}

@MainActor
func say(_ args: [String]) {
    var lang = "en"
    var stream = false
    var words: [String] = []
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--lang" where i + 1 < args.count: lang = args[i + 1]; i += 2
        case "--stream": stream = true; i += 1
        default: words.append(args[i]); i += 1
        }
    }
    let text = words.joined(separator: " ")
    guard !text.isEmpty else { usage() }
    let speaker = Speaker()
    let start = ContinuousClock.now
    var firstAudio: Int?
    var finished = false
    speaker.onFirstAudio = { firstAudio = ms(ContinuousClock.now - start) }
    speaker.onFinished = { finished = true }
    func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    if stream {
        var splitter = SentenceSplitter()
        var rest = Substring(text)
        while !rest.isEmpty {
            let piece = rest.prefix(20)
            rest = rest.dropFirst(20)
            for s in splitter.consume(String(piece)) { speaker.enqueue(s, languageCode: lang) }
            pump(0.05)
        }
        if let last = splitter.finish() { speaker.enqueue(last, languageCode: lang) }
        print("stream_end=\(ms(ContinuousClock.now - start))ms")
    } else {
        speaker.enqueue(text, languageCode: lang)
    }
    while !finished { pump(0.05) }
    print("first_audio=\(firstAudio.map(String.init) ?? "-")ms done=\(ms(ContinuousClock.now - start))ms")
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { usage() }
if command == "voices" { voices(Array(args.dropFirst())); exit(0) }
if command == "say" { say(Array(args.dropFirst())); exit(0) }
if command == "weather" {
    do {
        try await weather(Array(args.dropFirst()))
    } catch {
        FileHandle.standardError.write("pipctl weather: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
    exit(0)
}
if command == "route" {
    for q in args.dropFirst() {
        let obvious = ScreenRouter.obviouslyAboutScreen(q)
        let might = obvious || ScreenRouter.mightBeAboutScreen(q)
        print("\(might ? "yes" : "no ")  \(obvious ? "screen-word" : (might ? "pointing-word" : "no-pointing-words"))  \(q)")
    }
    exit(0)
}
if command == "wake" {
    do {
        try await wake(Array(args.dropFirst()))
    } catch {
        FileHandle.standardError.write("pipctl: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
    exit(0)
}
do {
    switch command {
    case "stt": try stt(Array(args.dropFirst()))
    case "stt-profile": try sttProfile(Array(args.dropFirst()))
    default: usage()
    }
} catch {
    FileHandle.standardError.write("pipctl: \(error)\n".data(using: .utf8)!)
    exit(1)
}
