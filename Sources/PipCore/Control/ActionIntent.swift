import Foundation

/// Fast, offline heuristic classifier for screen/OS action requests across English, Indonesian, and Japanese.
public enum ActionIntent {
    static let verbs: Set<String> = [
        "put", "fill", "paste", "type", "insert", "enter", "add", "make", "create", "write", "format",
        "click", "press", "select", "scroll", "drag", "copy", "cut", "delete", "rename", "replace",
        "masukkan", "isi", "isikan", "tempel", "ketik", "tambahkan", "buat", "buatkan", "tulis", "tuliskan",
        "klik", "tekan", "pilih", "salin", "hapus", "ganti",
    ]
    static let places: Set<String> = [
        "this", "here", "sheet", "spreadsheet", "cell", "cells", "doc", "document", "field", "box",
        "column", "row", "table", "form", "window", "tab", "page", "app", "editor", "email", "note",
        "ini", "sini", "sel", "kolom", "baris", "tabel", "dokumen", "formulir", "jendela", "halaman",
        "aplikasi", "catatan",
    ]
    static let osDirectVerbs: Set<String> = [
        "open", "launch", "start", "switch", "focus", "mute", "unmute", "pause", "resume", "play",
        "buka", "bukakan", "nyalakan", "matikan", "bisukan", "putar", "jeda",
    ]
    static let osDirectSubstrings: [String] = [
        "turn up", "turn down", "volume up", "volume down", "brightness", "next track", "previous track",
        "開いて", "開く", "閉じて", "音量", "再生", "一時停止", "クリック", "入力して",
    ]

    /// True for screen/document mutation requests ("make a budget in this sheet", "insert into this note").
    public static func looksLikeDoRequest(_ q: String) -> Bool {
        let lower = q.lowercased()
        let words = Set(lower.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        return !words.isDisjoint(with: verbs) && !words.isDisjoint(with: places)
    }

    /// True for direct OS-level intents (app launch, media/volume/brightness, or Japanese UI commands).
    public static func looksLikeOSAction(_ q: String) -> Bool {
        if looksLikeDoRequest(q) { return true }
        let lower = q.lowercased()
        if osDirectSubstrings.contains(where: lower.contains) { return true }
        let words = lower.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard let first = words.first else { return false }
        return osDirectVerbs.contains(first)
    }
}
