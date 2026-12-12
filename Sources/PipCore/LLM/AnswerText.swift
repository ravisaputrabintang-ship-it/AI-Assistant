import Foundation

/// Cleans up the markdown that online models put in answers (**bold**, *italic*, `code`, # headings,
/// - bullets), so the voice never reads the marks out and the bubble shows bold instead of stars.
public enum AnswerText {
    /// Text for the voice: markdown marks removed. Works on any piece of a reply (the speech gets
    /// one sentence or line at a time), because it removes every * and ` rather than matching pairs.
    public static func spoken(_ s: String) -> String {
        let lines = s.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            var l = dropHeading(Substring(line))
            if let first = l.first, "-*•".contains(first), l.dropFirst().first == " " {
                l = l.dropFirst(2)
            }
            return String(l.filter { $0 != "*" && $0 != "`" })
        }
        return lines.joined(separator: "\n")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Text for the bubble: inline markdown (bold, italic, code) shown as styles, heading marks
    /// dropped, line breaks and list numbers kept. Unfinished marks in a half-streamed reply stay
    /// as typed until they close.
    public static func display(_ s: String) -> AttributedString {
        let text = s.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String(dropHeading($0)) }
            .joined(separator: "\n")
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    /// "## Title" → "Title" (one to six # followed by a space, as markdown defines a heading).
    private static func dropHeading(_ line: Substring) -> Substring {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return line }
        return line.dropFirst(hashes + 1)
    }
}
