import PipCore

enum TTSChecks {
    static func split(_ parts: [String]) -> ([String], String?) {
        var s = SentenceSplitter()
        var out: [String] = []
        for p in parts { out += s.consume(p) }
        return (out, s.finish())
    }

    static func run() {
        Harness.run("SentenceSplitter") {
            let basic = split(["Halo. Apa kabar? Baik"])
            expectEqual(basic.0, ["Halo.", "Apa kabar?"], "splitBasic sentences")
            expectEqual(basic.1, "Baik", "splitBasic rest")

            let decimal = split(["Versi 3.5 sudah ada. Ok"])
            expectEqual(decimal.0, ["Versi 3.5 sudah ada."], "splitDecimal sentences")
            expectEqual(decimal.1, "Ok", "splitDecimal rest")

            let chunked = split(["Hel", "lo! W", "orld."])
            expectEqual(chunked.0, ["Hello!"], "splitChunked sentences")
            expectEqual(chunked.1, "World.", "splitChunked rest")

            expectEqual(split(["你好。今天好吗？"]).0, ["你好。", "今天好吗？"], "splitCJK")
            expectEqual(split(["今、画面に地図があります。右上に"]).0, ["今、画面に地図があります。"], "splitJapanese")

            // First piece breaks early at a clause mark, so speech starts sooner (user: "voice sounds late").
            let early = split(["The capital of Japan is Tokyo, a very large city. Osaka is also big, and busy. "])
            expectEqual(early.0, ["The capital of Japan is Tokyo,", "a very large city.", "Osaka is also big, and busy."],
                        "splitFirstClauseEarly")
            expectEqual(split(["Yes, it is Tokyo. "]).0, ["Yes, it is Tokyo."], "splitShortClauseKept")
            expectEqual(split(["Japan doesn’t raise the capital — it’s already Tokyo. "]).0,
                        ["Japan doesn’t raise the capital —", "it’s already Tokyo."], "splitFirstClauseDash")
            expectEqual(split(["There are about 1,000,000 people living there in total, roughly. "]).0,
                        ["There are about 1,000,000 people living there in total,", "roughly."], "splitThousandsKept")
            expectEqual(split(["東京は日本の首都で、とても大きな都市です。"]).0,
                        ["東京は日本の首都で、", "とても大きな都市です。"], "splitFirstClauseJapanese")
            expectEqual(split(["The capital of Japan is Tok", "yo, a very large city."]).0,
                        ["The capital of Japan is Tokyo,"], "splitFirstClauseChunked")

            let newlines = split(["a\n\nb"])
            expectEqual(newlines.0, ["a"], "splitNewlines sentences")
            expectEqual(newlines.1, "b", "splitNewlines rest")

            // A POINT line is for the pointer, never spoken.
            let point = split(["It's top right.\nPOINT {\"point_2d\":[900,40],\"label\":\"Wi-Fi\"}\n"])
            expectEqual(point.0, ["It's top right."], "splitSkipsPointLine")
            expectEqual(point.1, nil, "splitSkipsPointLine rest")

            // PLAN / PASTE lines are for the control flow, never spoken (even when streamed in pieces).
            let plan = split(["Sure, I'll do it.\nPL", "AN {\"goal\":\"Budget. Now\",\"steps\":[\"a. b\",", "\"c\"]}\n"])
            expectEqual(plan.0, ["Sure, I'll do it."], "splitSkipsPlanLine")
            expectEqual(plan.1, nil, "splitSkipsPlanLine rest")
            let paste = split(["Here.\nPASTE {\"text\":\"a\tb\n", "1\t2\"}"])
            expectEqual(paste.0, ["Here."], "splitSkipsPasteLine")
            expectEqual(paste.1, nil, "splitSkipsPasteLine rest")
            expect(!(paste.0 + [paste.1 ?? ""]).contains { $0.contains("1\t2") }, "splitNeverYieldsPasteText")
            let mid = split(["Look.\nPOINT {\"point_2d\":[1,2]}\nThen this.\n"])
            expectEqual(mid.0, ["Look.", "Then this."], "splitPointInMiddleKeepsLater")
            let word = split(["PLANNING is fun. ", "Yes."])
            expectEqual(word.0 + [word.1 ?? ""], ["PLANNING is fun.", "Yes."], "splitPlanWordKept")
        }

        Harness.run("AnswerText") {
            // Speech never reads markdown marks out loud.
            expectEqual(AnswerText.spoken("1. Buka aplikasi CapCut, terus klik **Proyek Baru**."),
                        "1. Buka aplikasi CapCut, terus klik Proyek Baru.", "spokenDropsBold")
            expectEqual(AnswerText.spoken("*Crossed* is a horror comic."), "Crossed is a horror comic.", "spokenDropsItalic")
            expectEqual(AnswerText.spoken("## Steps"), "Steps", "spokenDropsHeading")
            expectEqual(AnswerText.spoken("- Open `File` menu"), "Open File menu", "spokenDropsBulletAndCode")
            expectEqual(AnswerText.spoken("3.5 is more than 2, right?"), "3.5 is more than 2, right?", "spokenKeepsPlainText")
            // The bubble shows bold as bold, without the stars, and keeps line breaks and numbering.
            let shown = String(AnswerText.display("Siap!\n\n1. Klik **Proyek Baru**.\n2. Klik **Ekspor**.").characters)
            expectEqual(shown, "Siap!\n\n1. Klik Proyek Baru.\n2. Klik Ekspor.", "displayRendersBold")
            expectEqual(String(AnswerText.display("### Langkah").characters), "Langkah", "displayDropsHeading")
            // Half-streamed bold is shown as-is until it closes, never lost.
            expect(String(AnswerText.display("Klik **Pro").characters).contains("Pro"), "displayKeepsUnclosed")
        }

        Harness.run("SpeechStyle") {
            // A little faster than the macOS default (0.5), not more: 0.53 already shortens speech by 15%.
            expect(SpeechStyle.rate > 0.5 && SpeechStyle.rate < 0.53, "speechRateLittleFaster")
        }

        Harness.run("VoiceRanker") {
            let samantha = VoiceInfo(identifier: "s", name: "Samantha", language: "en-US", quality: 1, isNovelty: false)
            let daniel1 = VoiceInfo(identifier: "d", name: "Daniel", language: "en-GB", quality: 1, isNovelty: false)
            let daniel2 = VoiceInfo(identifier: "d2", name: "Daniel", language: "en-GB", quality: 2, isNovelty: false)
            let grandma = VoiceInfo(identifier: "g", name: "Grandma", language: "en-US", quality: 1, isNovelty: true)
            let damayanti = VoiceInfo(identifier: "dm", name: "Damayanti", language: "id-ID", quality: 1, isNovelty: false)
            let kyoko = VoiceInfo(identifier: "k", name: "Kyoko", language: "ja-JP", quality: 1, isNovelty: false)
            let all = [samantha, daniel2, grandma, damayanti, kyoko]

            expectEqual(VoiceRanker.best(for: "en", among: all, preferredRegion: "US"), daniel2, "rankQualityFirst")
            expectEqual(VoiceRanker.best(for: "en", among: [samantha, daniel1], preferredRegion: "US"), samantha,
                        "rankRegionTie")
            expectEqual(VoiceRanker.best(for: "id", among: all, preferredRegion: nil), damayanti, "rankIndonesian")
            expectEqual(VoiceRanker.best(for: "ja", among: all, preferredRegion: nil), kyoko, "rankJapanese")
            expectEqual(VoiceRanker.best(for: "sw", among: all, preferredRegion: nil), nil, "rankMissing")
            expectEqual(VoiceRanker.best(for: "en", among: [grandma], preferredRegion: nil), nil, "rankOnlyNovelty")
            expectEqual(VoiceRanker.best(for: "zh-CN", among: [samantha], preferredRegion: nil), nil, "rankTagWithRegion")

            // Found on this Mac: a compiled app sees only q1 English voices, and "super-compact"
            // copies sound worse than "compact" ones; name order alone picked super-compact Daniel.
            let samCompact = VoiceInfo(identifier: "com.apple.voice.compact.en-US.Samantha", name: "Samantha",
                                       language: "en-US", quality: 1, isNovelty: false)
            let danSuper = VoiceInfo(identifier: "com.apple.voice.super-compact.en-GB.Daniel", name: "Daniel",
                                     language: "en-GB", quality: 1, isNovelty: false)
            expectEqual(VoiceRanker.best(for: "en", among: [danSuper, samCompact], preferredRegion: "ID"), samCompact,
                        "rankCompactOverSuperCompact")

            // Then legacy MacinTalk voices (Fred…) won on the alphabet; they rank below modern ones.
            let fred = VoiceInfo(identifier: "com.apple.speech.synthesis.voice.Fred", name: "Fred",
                                 language: "en-US", quality: 1, isNovelty: false)
            expectEqual(VoiceRanker.best(for: "en", among: [fred, danSuper, samCompact], preferredRegion: "ID"),
                        samCompact, "rankModernOverLegacy")
            expectEqual(VoiceRanker.best(for: "en", among: [fred, danSuper], preferredRegion: "ID"),
                        danSuper, "rankSuperCompactOverLegacy")

            // Found on this Mac: Eloquence voices (Eddy, Grandma, Rocko…) lack the novelty trait.
            expect(VoiceRanker.isUnsuitable(identifier: "com.apple.eloquence.ja-JP.Eddy", noveltyTrait: false),
                   "unsuitableEloquence")
            expect(VoiceRanker.isUnsuitable(identifier: "com.apple.speech.synthesis.voice.Bubbles", noveltyTrait: true),
                   "unsuitableNovelty")
            expect(!VoiceRanker.isUnsuitable(identifier: "com.apple.voice.compact.ja-JP.Kyoko", noveltyTrait: false),
                   "suitableKyoko")
            expectEqual(VoiceRanker.missingVoiceMessage(languageName: "Japanese"),
                        "No Japanese voice is installed. Add one in System Settings → Accessibility → Spoken Content → System voice → Manage Voices…",
                        "missingVoiceMessage")
        }
    }
}
