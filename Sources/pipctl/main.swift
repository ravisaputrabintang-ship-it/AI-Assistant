// pipctl: headless checks of PipEngine from the command line. Nothing here leaves localhost.
import Foundation
import PipCore
import PipEngine

func usage() -> Never {
    print("""
    usage:
      pipctl stt [--langs en,id,ja] <audio file>...   transcribe + detect language
      pipctl stt-profile [--model PATH] [--audio-ctx N] [--runs N] <audio file>...
                                                      time detection and transcription separately
    """)
    exit(64)
}

func ms(_ d: Duration) -> Int {
    Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
}

func stt(_ args: [String]) throws {
    var langs = PipSettings.defaultLanguages
    var files: [String] = []
    var i = 0
    while i < args.count {
        if args[i] == "--langs", i + 1 < args.count {
            langs = args[i + 1].split(separator: ",").map(String.init)
            i += 2
        } else {
            files.append(args[i])
            i += 1
        }
    }
    guard !files.isEmpty else { usage() }

    WhisperEngine.silenceLogs()
    let loadStart = ContinuousClock.now
    let recognizer = try SpeechRecognizer()
    print("model loaded in \(ms(ContinuousClock.now - loadStart))ms; preferred=\(langs.joined(separator: ","))")

    for file in files {
        let clip = AudioMath.trimSilence(try AudioFileIO.load(URL(fileURLWithPath: file)))
        let name = (file as NSString).lastPathComponent
        guard let t = try recognizer.recognize(clip, preferred: langs) else {
            print("\(name): (no speech) clip=\(String(format: "%.2f", clip.duration))s")
            continue
        }
        let top = t.topLanguages.map { "\($0.0)=\(String(format: "%.2f", $0.1))" }.joined(separator: " ")
        let ns = t.noSpeechProb.map { String(format: "%.2f", $0) } ?? "-"
        print("\(name): lang=\(t.language)\(t.overridden ? " (overridden)" : "") top=[\(top)] "
              + "noSpeech=\(ns) clip=\(String(format: "%.2f", clip.duration))s stt=\(t.ms)ms")
        print("  text: \(t.text)")
    }
}

/// Measurement only: times each whisper step on its own, optionally with another model or a
/// smaller audio context, so speed changes are decided on numbers rather than guesses.
func sttProfile(_ args: [String]) throws {
    var model = AppPaths.modelsDir().appendingPathComponent(SpeechRecognizer.modelFileName).path
    var audioCtx: Int32 = 0
    var runs = 1
    var files: [String] = []
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--model" where i + 1 < args.count: model = args[i + 1]; i += 2
        case "--audio-ctx" where i + 1 < args.count: audioCtx = Int32(args[i + 1]) ?? 0; i += 2
        case "--runs" where i + 1 < args.count: runs = Int(args[i + 1]) ?? 1; i += 2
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
            let lang = probs.max(by: { $0.value < $1.value })?.key ?? "en"
            let (text, _) = try engine.transcribe(clip.samples, language: lang, audioContext: audioCtx)
            let c = ContinuousClock.now
            print("\((file as NSString).lastPathComponent) run\(run): detect=\(ms(b - a))ms "
                  + "transcribe=\(ms(c - b))ms total=\(ms(c - a))ms lang=\(lang) text=\(text)")
        }
    }
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { usage() }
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
