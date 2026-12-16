import Foundation

/// Cleans up the markdown that online models put in answers (**bold**, *italic*, `code`, # headings,
/// - bullets, [links](url), ```code fences```), so speech sounds natural and the output panel renders cleanly.
public enum AnswerText {
    /// Text for the voice: markdown marks removed while preserving standalone math `*` operators.
    public static func spoken(_ s: String) -> String {
        var inCodeFence = false
        var outLines: [String] = []
        for rawLine in s.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inCodeFence.toggle()
                continue
            }
            if inCodeFence { continue }
            var l = dropHeading(Substring(rawLine))
            if let first = l.first, "-*•".contains(first), l.dropFirst().first == " " {
                l = l.dropFirst(2)
            }
            var str = stripMarkdownLinks(String(l))
            str = stripInlineEmphasis(str)
            outLines.append(str)
        }
        return outLines.joined(separator: "\n")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Converts `[label](https://...)` into `label` so TTS never reads URLs aloud.
    private static func stripMarkdownLinks(_ text: String) -> String {
        text.replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^)]+\\)", with: "$1", options: .regularExpression)
    }

    /// Removes markdown `*`, `` ` ``, and `~~` without destroying spaced math multiplication like `2 * 3 = 6`.
    private static func stripInlineEmphasis(_ text: String) -> String {
        let chars = Array(text)
        var out = ""
        out.reserveCapacity(chars.count)
        for i in chars.indices {
            let c = chars[i]
            if c == "`" { continue }
            if c == "~" {
                let prevTilde = i > 0 && chars[i - 1] == "~"
                let nextTilde = i + 1 < chars.count && chars[i + 1] == "~"
                if prevTilde || nextTilde { continue }
            }
            if c == "*" {
                let prevSpace = i > 0 && chars[i - 1] == " "
                let nextSpace = i + 1 < chars.count && chars[i + 1] == " "
                // Keep standalone spaced multiplication operator (`2 * 3`).
                if prevSpace && nextSpace {
                    out.append(c)
                }
                continue
            }
            out.append(c)
        }
        return out
    }

    /// Text for the output panel: inline markdown (bold, italic, code) shown as styles, heading marks
    /// dropped, line breaks and list numbers kept. Unfinished marks in a half-streamed reply stay
    /// as typed until they close.
    public static func display(_ s: String) -> AttributedString {
        let text = s.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String(dropHeading($0)) }
            .joined(separator: "\n")
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    /// A line for the program, not the user: `POINT {…}`, `PLAN {…}`, or `PASTE {…}`.
    /// Requires a `{` after optional whitespace so normal uppercase prose (e.g. "PLAN ahead", "POINT: note")
    /// is never falsely hidden.
    public static func isMachineLine(_ line: Substring) -> Bool {
        let t = line.drop(while: \.isWhitespace)
        return isMarkerJSONLine(t, marker: "POINT") || isPlanOrPasteLine(t)
    }

    static func isPlanOrPasteLine(_ line: Substring) -> Bool {
        let t = line.drop(while: \.isWhitespace)
        return isMarkerJSONLine(t, marker: "PLAN") || isMarkerJSONLine(t, marker: "PASTE")
    }

    private static func isMarkerJSONLine(_ trimmed: Substring, marker: String) -> Bool {
        guard trimmed.hasPrefix(marker) else { return false }
        let after = trimmed.dropFirst(marker.count)
        guard let firstNonSpace = after.drop(while: { $0 == " " || $0 == "\t" }).first else { return false }
        return firstNonSpace == "{"
    }

    /// What the user reads and the history keeps: the lines before the first PLAN/PASTE line, POINT lines dropped.
    public static func visible(_ reply: String) -> String {
        var kept: [Substring] = []
        for line in reply.split(separator: "\n", omittingEmptySubsequences: false) {
            if isPlanOrPasteLine(line) { break }
            if isMarkerJSONLine(line.drop(while: \.isWhitespace), marker: "POINT") { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "## Title" → "Title" (one to six # followed by a space, as markdown defines a heading).
    private static func dropHeading(_ line: Substring) -> Substring {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return line }
        return line.dropFirst(hashes + 1)
    }
}
