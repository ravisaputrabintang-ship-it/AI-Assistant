/// Cuts a streamed reply into sentences, so speech can start before the reply is finished.
/// Ends a sentence at ! ? … 。 ！ ？ or a newline, and at "." only when whitespace follows
/// (so "3.5" stays whole). A `POINT {...}` line is for the pointer and is never returned; a
/// `PLAN {...}` or `PASTE {...}` line and everything after it is for the control flow and is never returned.
/// Normal prose starting with uppercase words ("PLAN ahead", "POINT: remember") is preserved.
public struct SentenceSplitter: Sendable {
    private var chars: [Character] = []
    private var start = 0
    private var pos = 0
    private var firstDone = false
    /// Set once a PLAN/PASTE JSON line begins: it and everything after it is never returned.
    private var swallowed = false

    static let terminators: Set<Character> = ["!", "?", "…", "。", "！", "？"]
    static let clauseMarks: Set<Character> = [",", ";", ":", "—", "–"]
    static let cjkClauseMarks: Set<Character> = ["、", "，", "；", "："]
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
            let pointish = Self.looksLikeMachineMarker(chars[start...pos])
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
                guard pos + 1 < chars.count else { break }
                if chars[pos + 1].isWhitespace && length(upTo: pos + 1) >= Self.firstClauseMin {
                    emit(upTo: pos + 1, into: &out)
                    start = pos + 1
                }
            } else if !pointish && c == "." {
                guard pos + 1 < chars.count else { break }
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
        if s.isEmpty || AnswerText.isMachineLine(Substring(s)) { return nil }
        return s
    }

    /// True while the current line prefix could still turn into `POINT {`, `PLAN {`, or `PASTE {`.
    private static func looksLikeMachineMarker(_ slice: ArraySlice<Character>) -> Bool {
        let s = String(slice).trimmingLeadingWhitespace()
        guard !s.isEmpty else { return false }
        for marker in ["POINT", "PLAN", "PASTE"] {
            if marker.hasPrefix(s) { return true }
            if s.hasPrefix(marker) {
                let after = s.dropFirst(marker.count)
                // Only hold back while followed by spaces or `{` (not normal prose words like "PLAN ahead").
                let nonSpace = after.drop(while: { $0 == " " || $0 == "\t" })
                if nonSpace.isEmpty || nonSpace.first == "{" { return true }
            }
        }
        return false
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
