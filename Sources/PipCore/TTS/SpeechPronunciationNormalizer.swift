import Foundation

/// Selects how aggressively technical vocabulary is phonetically expanded before synthesis.
public enum TTSNormalizationProfile: String, Equatable, Sendable {
    /// Natural neural voice engines (Gemini 3.8 Flash-Lite TTS) already pronounce English & multilingual prose
    /// accurately; normalize raw URLs, units, symbols, versions, code identifiers, and custom overrides only.
    case neural
    /// OS system voices (AVSpeechSynthesizer) benefit from additional phonetic expansions for technical terms.
    case system
}

/// Pure, deterministic speech preprocessor that improves pronunciation of technical vocabulary, units,
/// currency, version numbers, keyboard symbols, URLs, and code identifiers before TTS synthesis.
public enum SpeechPronunciationNormalizer {
    /// Brand / proper-noun camelCase tokens that should NEVER be split into separate words.
    private static let preservedProperNouns: Set<String> = [
        "youtube", "macbook", "iphone", "ipad", "macos", "ios", "ipados", "watchos", "tvos", "visionos",
        "openai", "javascript", "typescript", "github", "gitlab", "swiftui", "appkit", "uikit",
        "coreaudio", "corelocation", "coregraphics", "davinci", "capcut", "whatsapp", "tiktok",
        "linkedin", "powerpoint", "onedrive", "postgresql", "mysql", "sqlite", "websocket", "websockets",
        "graphql", "fastapi", "nextjs", "nodejs", "airpods", "icloud", "facetime", "imessage", "keynote",
        "chatgpt", "deepmind", "antigravity", "openmeteo", "homebrew", "silero", "whisper",
    ]

    /// Phonetic expansions applied ONLY for `.system` (AVSpeechSynthesizer) fallback voices.
    private static let systemTechnicalExpansions: [(pattern: String, replacement: String)] = [
        ("(?i)\\bmacOS\\b", "Mac O S"),
        ("(?i)\\biOS\\b", "I O S"),
        ("(?i)\\bkubectl\\b", "kube control"),
        ("(?i)\\bnginx\\b", "engine X"),
        ("(?i)\\bPostgreSQL\\b", "Postgres Q L"),
        ("(?i)\\bSQL\\b", "sequel"),
        ("(?i)\\bUI/UX\\b", "U I and U X"),
        ("(?i)\\bOAuth\\b", "O Auth"),
        ("(?i)\\bYAML\\b", "yammel"),
        ("(?i)\\bJSON\\b", "jay-sawn"),
        ("(?i)\\bffmpeg\\b", "F F em-peg"),
        ("(?i)\\bCMake\\b", "C Make"),
        ("(?i)\\basync/await\\b", "async await"),
        ("(?i)\\bAPI\\b", "A P I"),
        ("(?i)\\bCLI\\b", "C L I"),
        ("(?i)\\bTTS\\b", "T T S"),
        ("(?i)\\bSTT\\b", "S T T"),
        ("(?i)\\bVAD\\b", "V A D"),
        ("(?i)\\bLLM\\b", "L L M"),
        ("(?i)\\bPCM\\b", "P C M"),
    ]

    public static func normalize(_ text: String,
                                 profile: TTSNormalizationProfile,
                                 overrides: [String: String] = [:]) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !out.isEmpty else { return "" }

        // 1. User-supplied custom pronunciation overrides (highest priority, whole-word case-insensitive).
        if !overrides.isEmpty {
            let sortedKeys = overrides.keys.sorted { $0.count > $1.count }
            for key in sortedKeys {
                let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanKey.isEmpty, let repl = overrides[key], !repl.isEmpty else { continue }
                let escaped = NSRegularExpression.escapedPattern(for: cleanKey)
                out = replaceRegex(out, pattern: "(?i)\\b\(escaped)\\b", template: NSRegularExpression.escapedTemplate(for: repl))
            }
        }

        // 2. Condense bare http(s) URLs to spoken hostnames so TTS never spells query strings aloud.
        out = condenseBareURLs(out)

        // 3. Keyboard shortcut glyphs (⌘⌥⌃⇧⌫↵).
        out = expandKeyboardGlyphs(out)

        // 4. Version tags (e.g. v2.14.3 -> "version 2 point 14 point 3").
        out = expandVersionNumbers(out)

        // 5. Currency ($49.99 -> "49 dollars and 99 cents", $100 -> "100 dollars").
        out = expandCurrency(out)

        // 6. Temperatures and technical units (29°C, 72°F, 15 km/h, 42ms, 24kHz, 16GB).
        out = expandUnits(out)

        // 7. Split embedded snake_case and non-brand camelCase code identifiers into natural words.
        out = splitCodeIdentifiers(out)

        // 8. System-voice-only phonetic expansions for robotic OS voices.
        if profile == .system {
            for rule in systemTechnicalExpansions {
                out = replaceRegex(out, pattern: rule.pattern, template: rule.replacement)
            }
        }

        // Collapse duplicate spaces without destroying sentence newlines.
        out = replaceRegex(out, pattern: "[ \\t]{2,}", template: " ")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Normalization Passes

    private static func condenseBareURLs(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "https?://[^\\s)\\]>\"']+") else { return s }
        let ns = s as NSString
        let matches = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return s }
        var result = s
        for m in matches.reversed() {
            let raw = ns.substring(with: m.range)
            let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;!?"))
            let trailing = String(raw.dropFirst(trimmed.count))
            if let host = URL(string: trimmed)?.host, !host.isEmpty {
                let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
                let spokenHost = cleanHost.replacingOccurrences(of: ".", with: " dot ")
                if let range = Range(m.range, in: result) {
                    result.replaceSubrange(range, with: spokenHost + trailing)
                }
            }
        }
        return result
    }

    private static func expandKeyboardGlyphs(_ s: String) -> String {
        let map: [(String, String)] = [
            ("⌘", " Command "),
            ("⌥", " Option "),
            ("⌃", " Control "),
            ("⇧", " Shift "),
            ("⌫", " Delete "),
            ("⌦", " Forward Delete "),
            ("↵", " Return "),
            ("⏎", " Return "),
            ("⎋", " Escape "),
        ]
        var out = s
        for (glyph, word) in map where out.contains(glyph) {
            out = out.replacingOccurrences(of: glyph, with: word)
        }
        return out
    }

    private static func expandVersionNumbers(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "\\bv(\\d+(?:\\.\\d+)+)\\b") else { return s }
        let ns = s as NSString
        let matches = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return s }
        var result = s
        for m in matches.reversed() {
            let digits = ns.substring(with: m.range(at: 1))
            let spoken = "version " + digits.replacingOccurrences(of: ".", with: " point ")
            if let range = Range(m.range, in: result) {
                result.replaceSubrange(range, with: spoken)
            }
        }
        return result
    }

    private static func expandCurrency(_ s: String) -> String {
        var out = s
        // $49.99 -> "49 dollars and 99 cents"
        if let re = try? NSRegularExpression(pattern: "\\$(\\d+)\\.(\\d{2})\\b") {
            let ns = out as NSString
            let matches = re.matches(in: out, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let dollars = ns.substring(with: m.range(at: 1))
                let cents = ns.substring(with: m.range(at: 2))
                let spoken = cents == "00" ? "\(dollars) dollars" : "\(dollars) dollars and \(cents) cents"
                if let range = Range(m.range, in: out) {
                    out.replaceSubrange(range, with: spoken)
                }
            }
        }
        // $100 -> "100 dollars"
        out = replaceRegex(out, pattern: "\\$(\\d+(?:,\\d{3})*)\\b", template: "$1 dollars")
        return out
    }

    private static func expandUnits(_ s: String) -> String {
        var out = s
        let unitRules: [(String, String)] = [
            ("(-?\\d+(?:\\.\\d+)?)\\s*°C\\b", "$1 degrees Celsius"),
            ("(-?\\d+(?:\\.\\d+)?)\\s*°F\\b", "$1 degrees Fahrenheit"),
            ("(\\d+(?:\\.\\d+)?)\\s*km/h\\b", "$1 kilometers per hour"),
            ("(\\d+(?:\\.\\d+)?)\\s*mph\\b", "$1 miles per hour"),
            ("(\\d+(?:\\.\\d+)?)\\s*ms\\b", "$1 milliseconds"),
            ("(\\d+(?:\\.\\d+)?)\\s*kHz\\b", "$1 kilohertz"),
            ("(\\d+(?:\\.\\d+)?)\\s*MHz\\b", "$1 megahertz"),
            ("(\\d+(?:\\.\\d+)?)\\s*GHz\\b", "$1 gigahertz"),
            ("(\\d+(?:\\.\\d+)?)\\s*TB\\b", "$1 terabytes"),
            ("(\\d+(?:\\.\\d+)?)\\s*GB\\b", "$1 gigabytes"),
            ("(\\d+(?:\\.\\d+)?)\\s*MB\\b", "$1 megabytes"),
            ("(\\d+(?:\\.\\d+)?)\\s*KB\\b", "$1 kilobytes"),
        ]
        for (pattern, repl) in unitRules {
            out = replaceRegex(out, pattern: pattern, template: repl)
        }
        return out
    }

    private static func splitCodeIdentifiers(_ s: String) -> String {
        // Split tokens containing underscores (`audio_ducking_gain`) or internal camelCase transitions (`AudioDuckingController`)
        guard let re = try? NSRegularExpression(pattern: "\\b[A-Za-z][A-Za-z0-9_]*\\b") else { return s }
        let ns = s as NSString
        let matches = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return s }
        var result = s
        for m in matches.reversed() {
            let token = ns.substring(with: m.range)
            if preservedProperNouns.contains(token.lowercased()) { continue }
            var transformed: String?
            if token.contains("_") {
                transformed = token.split(separator: "_").joined(separator: " ")
            } else if hasCamelCaseBoundary(token) {
                transformed = splitCamel(token)
            }
            if let transformed, transformed != token, let range = Range(m.range, in: result) {
                result.replaceSubrange(range, with: transformed)
            }
        }
        return result
    }

    private static func hasCamelCaseBoundary(_ token: String) -> Bool {
        let chars = Array(token)
        guard chars.count >= 4 else { return false }
        for i in 1..<chars.count {
            if chars[i - 1].isLowercase && chars[i].isUppercase {
                return true
            }
        }
        return false
    }

    private static func splitCamel(_ token: String) -> String {
        let chars = Array(token)
        var out = ""
        out.reserveCapacity(chars.count + 4)
        for i in chars.indices {
            if i > 0 {
                let prev = chars[i - 1]
                let cur = chars[i]
                let nextIsLower = (i + 1 < chars.count) && chars[i + 1].isLowercase
                if (prev.isLowercase && cur.isUppercase) || (prev.isUppercase && cur.isUppercase && nextIsLower) {
                    out.append(" ")
                }
            }
            out.append(chars[i])
        }
        return out
    }

    private static func replaceRegex(_ s: String, pattern: String, template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let range = NSRange(location: 0, length: (s as NSString).length)
        return re.stringByReplacingMatches(in: s, range: range, withTemplate: template)
    }
}
