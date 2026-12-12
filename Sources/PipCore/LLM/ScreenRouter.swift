/// Decides whether a question needs the screenshot. On the user's 8 GB Mac the model needs 8–13 s
/// to read a new screenshot and that can't be cancelled (measured 2026-12-12), so Pip sends it only
/// when needed (the user's choice). A screen word in the question settles it at once; otherwise a
/// one-word question to the model, text only.
public enum ScreenRouter {
    static let screenWords: Set<String> = ["screen", "screens", "screenshot", "display", "monitor", "layar",
                                              // Indonesian speakers say "skrin"; whisper also writes "skrim" (12/12).
                                              "skrin", "skrim"]
    static let screenSubstrings = ["画面"]

    public static let systemPrompt = """
    You are a classifier. You never answer the question itself. You say whether answering it needs a \
    picture of the user's computer screen: "yes" if it is about something visible or open on the \
    computer (this page, this error, that button, an open app or document), "no" for general \
    knowledge, maths, jokes, recipes, chat or advice, and for writing or designing something new \
    (a document, story, poem, poster) unless it is about something on the screen. Reply with one \
    word: yes or no.
    """

    /// Worked examples as earlier turns: a 2b model ignored them inside the instructions and said
    /// "yes" to everything, or answered the question (measured 2026-12-12, 14 of 31 wrong).
    static let examples: [(String, String)] = [
        ("What is on this page?", "yes"),
        ("What is 12 times 7?", "no"),
        ("Tombol mana yang harus saya klik?", "yes"),
        ("Apa ibu kota Jepang?", "no"),
        ("このメールを要約して", "yes"),
        ("冗談を言って", "no"),
        ("Tell me a joke.", "no"),
        ("Is there a typo here?", "yes"),
        ("Write me a short story about a dog.", "no"),
        ("Reply to this email for me.", "yes"),
        ("Buatkan desain poster untuk acara musik.", "no"),
    ]

    static func wrap(_ question: String) -> String { "Question: \"\(question)\"\nNeeds the screen?" }

    public static func messages(question: String) -> [ChatMessage] {
        var m = [ChatMessage(role: "system", content: systemPrompt)]
        for (q, a) in examples {
            m.append(ChatMessage(role: "user", content: wrap(q)))
            m.append(ChatMessage(role: "assistant", content: a))
        }
        m.append(ChatMessage(role: "user", content: wrap(question)))
        return m
    }

    /// true = yes, false = no, nil = the reply was neither.
    public static func parse(_ reply: String) -> Bool? {
        let first = reply.lowercased().split(whereSeparator: { !$0.isLetter }).first.map(String.init)
        switch first {
        case "yes", "ya": return true
        case "no", "tidak": return false
        default: return nil
        }
    }

    /// Words that point at something (this, here, ini, この…) or name a part of an app (button,
    /// tombol, ボタン…). A question with none of them is almost never about the screen, and the 2b
    /// model says "yes" to many of those anyway (6 of 32 on 12/12, each costing 8–13 s), so it isn't asked.
    static let pointingWords: Set<String> = [
        "this", "these", "that", "those", "here", "open", "looking", "selected", "highlighted",
        "button", "click", "tab", "window", "menu", "icon", "link", "error", "page", "app", "file",
        "ini", "itu", "sini", "situ", "tombol", "klik", "halaman", "aplikasi", "jendela", "ikon", "tautan",
    ]
    static let pointingSubstrings = ["この", "これ", "ここ", "その", "それ", "そこ", "あの", "あれ",
                                     "ボタン", "クリック", "ページ", "アプリ", "エラー", "メニュー", "タブ"]

    public static func mightBeAboutScreen(_ question: String) -> Bool {
        if obviouslyAboutScreen(question) || pointingSubstrings.contains(where: question.contains) { return true }
        return question.lowercased().split(whereSeparator: { !$0.isLetter }).contains { pointingWords.contains(String($0)) }
    }

    public static func obviouslyAboutScreen(_ question: String) -> Bool {
        if screenSubstrings.contains(where: question.contains) { return true }
        return question.lowercased().split(whereSeparator: { !$0.isLetter }).contains { screenWords.contains(String($0)) }
    }
}
