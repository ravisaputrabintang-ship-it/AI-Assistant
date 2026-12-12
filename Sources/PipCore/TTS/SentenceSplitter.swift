/// Cuts a streamed reply into sentences, so speech can start before the reply is finished.
/// Ends a sentence at ! ? … 。 ！ ？ or a newline, and at "." only when whitespace follows
/// (so "3.5" stays whole). A `POINT {...}` line is for the pointer and is never returned.
public struct SentenceSplitter: Sendable {
    private var chars: [Character] = []
    private var start = 0
    private var pos = 0

    static let terminators: Set<Character> = ["!", "?", "…", "。", "！", "？"]

    public init() {}

    public mutating func consume(_ t: String) -> [String] {
        chars.append(contentsOf: t)
        var out: [String] = []
        while pos < chars.count {
            let c = chars[pos]
            let pointish = Self.looksLikePoint(chars[start..<pos])
            if c == "\n" {
                emit(upTo: pos, into: &out)
                start = pos + 1
            } else if !pointish && Self.terminators.contains(c) {
                emit(upTo: pos + 1, into: &out)
                start = pos + 1
            } else if !pointish && c == "." {
                guard pos + 1 < chars.count else { break }   // wait to see what follows
                if chars[pos + 1].isWhitespace {
                    emit(upTo: pos + 1, into: &out)
                    start = pos + 1
                }
            }
            pos += 1
        }
        if start > 0 {
            chars.removeFirst(start)
            pos -= start
            start = 0
        }
        return out
    }

    public mutating func finish() -> String? {
        defer { chars = []; start = 0; pos = 0 }
        return Self.clean(chars[start...])
    }

    private mutating func emit(upTo end: Int, into out: inout [String]) {
        if let s = Self.clean(chars[start..<end]) { out.append(s) }
    }

    private static func clean(_ slice: ArraySlice<Character>) -> String? {
        let s = String(slice).trimmingWhitespace()
        if s.isEmpty || s.hasPrefix("POINT") { return nil }
        return s
    }

    /// True while the current segment is (or could still become) a POINT line.
    private static func looksLikePoint(_ slice: ArraySlice<Character>) -> Bool {
        let s = String(slice).trimmingLeadingWhitespace()
        guard !s.isEmpty else { return false }
        return s.hasPrefix("POINT") || "POINT".hasPrefix(s)
    }
}

extension String {
    func trimmingLeadingWhitespace() -> String {
        String(drop(while: \.isWhitespace))
    }

    func trimmingWhitespace() -> String {
        var s = Substring(self).drop(while: \.isWhitespace)
        while let last = s.last, last.isWhitespace { s = s.dropLast() }
        return String(s)
    }
}
