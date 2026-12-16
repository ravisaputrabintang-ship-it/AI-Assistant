// pipctl: headless CLI for PipEngine (STT, LLM, routing, voices, TTS, weather, location, UI inspection).
import Foundation
import PipCore
import PipEngine

func usage() -> Never {
    print("""
    usage:
      pipctl stt [--langs en,id,ja] <audio file>...   transcribe + detect language
      pipctl ask [--model m] [--image file] [--lang Name] [--ctx N] [--prewarm] [--placement system|afterImage] "<question>"
      pipctl route "<question>" ...                   does it need the screen? (yes/no)
      pipctl voices [--langs en,id,ja]                 chosen voice per language
      pipctl say --lang <code> [--stream] "<text>"     speak (--stream: 20 chars / 50 ms)
      pipctl weather [--online] [city]                 live Open-Meteo weather check
      pipctl stt-profile [--model PATH] [--audio-ctx N] [--runs N] <audio file>...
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

func ask(_ args: [String]) async throws {
    var model = PipSettings.defaultModel
    var imagePath: String?
    var prewarm = false
    var placement = LanguagePlacement.system
    var language = "English"
    var numCtx = 8192
    var question: [String] = []
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--model" where i + 1 < args.count: model = args[i + 1]; i += 2
        case "--image" where i + 1 < args.count: imagePath = args[i + 1]; i += 2
        case "--lang" where i + 1 < args.count: language = args[i + 1]; i += 2
        case "--placement" where i + 1 < args.count:
            placement = args[i + 1] == "afterImage" ? .afterImage : .system; i += 2
        case "--ctx" where i + 1 < args.count: numCtx = Int(args[i + 1]) ?? 8192; i += 2
        case "--prewarm": prewarm = true; i += 1
        default: question.append(args[i]); i += 1
        }
    }
    guard !question.isEmpty else { usage() }
    let image = try imagePath.map { try Data(contentsOf: URL(fileURLWithPath: $0)).base64EncodedString() }
    let client = OllamaClient()
    guard await client.isRunning() else {
        print(OllamaError.notRunning.userMessage)
        exit(3)
    }

    if prewarm {
        var warm = PromptBuilder.messages(history: [], userText: "", languageName: language,
                                          imageBase64: image, placement: placement)
        warm[warm.count - 1].content = ""
        let t = ContinuousClock.now
        for try await _ in client.chat(ChatRequest(model: model, messages: warm, options: ChatOptions(num_predict: 1))) {}
        print("prewarm: \(ms(ContinuousClock.now - t))ms")
    }

    let messages = PromptBuilder.messages(history: [], userText: question.joined(separator: " "),
                                          languageName: language, imageBase64: image, placement: placement)
    let start = ContinuousClock.now
    var firstToken: Int?
    var last: ChatChunk?
    var options = ChatOptions()
    options.num_ctx = numCtx
    for try await chunk in client.chat(ChatRequest(model: model, messages: messages, options: options)) {
        if let text = chunk.message?.content, !text.isEmpty {
            if firstToken == nil { firstToken = ms(ContinuousClock.now - start) }
            print(text, terminator: "")
            fflush(stdout)
        }
        last = chunk
    }
    let nsToMs = { (v: Int64?) in v.map { "\($0 / 1_000_000)" } ?? "-" }
    print("\n---\nfirst_token=\(firstToken.map(String.init) ?? "-")ms prompt_eval_count=\(last?.prompt_eval_count.map(String.init) ?? "-") "
          + "prompt_eval=\(nsToMs(last?.prompt_eval_duration))ms load=\(nsToMs(last?.load_duration))ms "
          + "eval_count=\(last?.eval_count.map(String.init) ?? "-") total=\(ms(ContinuousClock.now - start))ms")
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
    let client = OllamaClient()
    guard await client.isRunning() else { print(OllamaError.notRunning.userMessage); exit(3) }
    let model = PipSettings().model
    for q in args.dropFirst() {
        let (yes, how, ms) = await ScreenRouterClient.needsScreen(client: client, model: model, question: q)
        print("\(yes ? "yes" : "no ")  \(ms)ms  \(how)  \(q)")
    }
    exit(0)
}
if command == "ask" {
    do {
        try await ask(Array(args.dropFirst()))
    } catch let e as OllamaError {
        print(e.userMessage)
        exit(e == .notRunning ? 3 : 1)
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
