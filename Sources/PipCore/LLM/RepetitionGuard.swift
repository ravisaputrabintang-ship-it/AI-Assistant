import Foundation

/// Spots a reply that has started going round in circles (the 2b model sometimes does, e.g.
/// "satu tomu satu raba / satu tumbuh satu raba / …" for 30 s on 12/12), so Pip can stop it.
public enum RepetitionGuard {
    /// How many of the last words (or CJK characters) to look at.
    public static let window = 40
    /// Below this share of different words in the window, the reply is looping.
    public static let minDistinctShare = 0.4
    /// This many identical non-empty lines in a row is a loop too (catches short lines).
    public static let sameLines = 4

    public static func isLooping(_ text: String) -> Bool {
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if lines.count >= sameLines, Set(lines.suffix(sameLines)).count == 1 { return true }
        let units = self.units(text)
        guard units.count >= window else { return false }
        let last = units.suffix(window)
        return Double(Set(last).count) / Double(window) < minDistinctShare
    }

    /// Lower-cased words; each Chinese/Japanese/Korean character counts as one word.
    static func units(_ text: String) -> [String] {
        var out: [String] = []
        var word = ""
        for ch in text.lowercased() {
            if isCJK(ch) {
                if !word.isEmpty { out.append(word); word = "" }
                out.append(String(ch))
            } else if ch.isLetter || ch.isNumber {
                word.append(ch)
            } else if !word.isEmpty {
                out.append(word); word = ""
            }
        }
        if !word.isEmpty { out.append(word) }
        return out
    }

    private static func isCJK(_ ch: Character) -> Bool {
        guard let v = ch.unicodeScalars.first?.value else { return false }
        return (0x3040...0x30FF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
    }
}
