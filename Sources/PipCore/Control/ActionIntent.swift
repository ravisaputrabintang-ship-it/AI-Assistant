import Foundation

/// Cheap check for "do this on my screen" questions, so they get the screenshot and the PLAN sentence.
public enum ActionIntent {
    static let verbs: Set<String> = [
        "put", "fill", "paste", "type", "insert", "enter", "add", "make", "create", "write", "format",
        "masukkan", "isi", "isikan", "tempel", "ketik", "tambahkan", "buat", "buatkan", "tulis", "tuliskan",
    ]
    static let places: Set<String> = [
        "this", "here", "sheet", "spreadsheet", "cell", "cells", "doc", "document", "field", "box",
        "column", "row", "table", "form",
        "ini", "sini", "sel", "kolom", "baris", "tabel", "dokumen", "formulir",
    ]

    public static func looksLikeDoRequest(_ q: String) -> Bool {
        let words = Set(q.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        return !words.isDisjoint(with: verbs) && !words.isDisjoint(with: places)
    }
}
