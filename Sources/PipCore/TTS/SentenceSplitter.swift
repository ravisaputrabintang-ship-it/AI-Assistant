/// Cuts a streamed reply into sentences, so speech can start before the reply is finished.
/// Ends a sentence at ! ? … 。 ！ ？ or a newline, and at "." only when whitespace follows
/// (so "3.5" stays whole). A `POINT {...}` line is for the pointer and is never returned; a
/// `PLAN {...}` or `PASTE {...}` line and everything after it is for the control flow and is never returned.
/// The first piece of a reply may also end at a clause mark (, ; : — before whitespace, or 、，)
/// once it is long enough to sound natural, so speech starts sooner.
public struct SentenceSplitter: Sendable {
    private var chars: [Character] = []
    private var start = 0
    private var pos = 0
    private var firstDone = false
    /// Set once a PLAN/PASTE line begins: it and everything after it is never returned.
    private var swallowed = false

    static let terminators: Set<Character> = ["!", "?", "…", "。", "！", "？"]
    static let clauseMarks: Set<Character> = [",", ";", ":", "—", "–"]
    static let cjkClauseMarks: Set<Character> = ["、", "，", "；", "："]
    /// Shortest first piece that may end at a clause mark (CJK packs more into each character).
    static let firstClauseMin = 24
    static let firstClauseMinCJK = 10

    public init() {}

    public mutating func consume(_ t: String) -> [String] {
        if swallowed { return [] }
        chars.append(contentsOf: t)
        var out: [String] = []
        while pos < chars.count {
            if AnswerText.isPlanOrPasteLine(Substring(String(chars[start...pos]))) {
                swallowed = true
                chars = []; start = 0; pos = 0
                return out
            }
            let c = chars[pos]
            let pointish = Self.looksLikePoint(chars[start..<pos])
            if c == "\n" {
                emit(upTo: pos, into: &out)
                start = pos + 1
            } else if !pointish && Self.terminators.contains(c) {
                emit(upTo: pos + 1, into: &out)
                start = pos + 1
            } else if !firstDone && !pointish && Self.cjkClauseMarks.contains(c) {
                if length(upTo: pos + 1) >= Self.firstClauseMinCJK {
                    emit(upTo: pos + 1, into: &out)
                    start = pos + 1
                }
            } else if !firstDone && !pointish && Self.clauseMarks.contains(c) {
                guard pos + 1 < chars.count else { break }   // wait to see what follows
                if chars[pos + 1].isWhitespace && length(upTo: pos + 1) >= Self.firstClauseMin {
                    emit(upTo: pos + 1, into: &out)
                    start = pos + 1
                }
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
        defer { chars = []; start = 0; pos = 0; firstDone = false; swallowed = false }
        if swallowed { return nil }
        return Self.clean(chars[start...])
    }

    private mutating func emit(upTo end: Int, into out: inout [String]) {
        if let s = Self.clean(chars[start..<end]) {
            out.append(s)
            firstDone = true
        }
    }

    private func length(upTo end: Int) -> Int {
        String(chars[start..<end]).trimmingWhitespace().count
    }

    private static func clean(_ slice: ArraySlice<Character>) -> String? {
        let s = String(slice).trimmingWhitespace()
        if s.isEmpty || s.hasPrefix("POINT") { return nil }
        return s
    }

    /// True while the current segment is (or could still become) a POINT, PLAN or PASTE line.
    private static func looksLikePoint(_ slice: ArraySlice<Character>) -> Bool {
        let s = String(slice).trimmingLeadingWhitespace()
        guard !s.isEmpty else { return false }
        if s.hasPrefix("POINT") || "POINT".hasPrefix(s) { return true }
        for marker in ["PLAN", "PASTE"] where marker.hasPrefix(s) { return true }
        return AnswerText.isPlanOrPasteLine(Substring(s))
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
