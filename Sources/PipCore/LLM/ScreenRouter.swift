/// Word lists that say whether a question is about the screen. A screen word settles it at once; the
/// pointing words (this, button, tombol…) say it might be.
public enum ScreenRouter {
    static let screenWords: Set<String> = ["screen", "screens", "screenshot", "display", "monitor", "layar",
                                              // Indonesian speakers say "skrin"; whisper also writes "skrim" (12/12).
                                              "skrin", "skrim"]
    static let screenSubstrings = ["画面"]

    /// Words that point at something (this, here, ini, この…) or name a part of an app (button,
    /// tombol, ボタン…). A question with none of them is almost never about the screen.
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
