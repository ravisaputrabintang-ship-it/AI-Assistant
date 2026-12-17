import Foundation

public struct ControlPlan: Equatable, Sendable {
    public let goal: String
    public let steps: [String]

    public init(goal: String, steps: [String]) {
        self.goal = goal
        self.steps = steps
    }
}

public enum Modifier: String, CaseIterable, Sendable {
    case cmd, shift, option, ctrl

    public static let aliases: [String: Modifier] = [
        "cmd": .cmd, "command": .cmd, "⌘": .cmd,
        "ctrl": .ctrl, "control": .ctrl,
        "option": .option, "alt": .option, "opt": .option, "⌥": .option,
        "shift": .shift,
    ]

    /// Parses modifier names from an array such as `["shift", "cmd"]`.
    public static func parseList(_ items: [String]) -> Set<Modifier> {
        var out: Set<Modifier> = []
        for item in items {
            for part in item.split(whereSeparator: { $0 == "+" || $0 == "," || $0.isWhitespace }) {
                if let m = aliases[part.lowercased()] { out.insert(m) }
            }
        }
        return out
    }

    /// Parses modifier names from a string such as `"shift+cmd"` or `"option, shift"`.
    public static func parseList(_ raw: String?) -> Set<Modifier> {
        guard let raw, !raw.isEmpty else { return [] }
        return parseList([raw])
    }
}

/// One key press with modifiers, written like `cmd+shift+v`.
public struct KeyCombo: Hashable, Sendable, CustomStringConvertible {
    public let key: String
    public let modifiers: Set<Modifier>

    public init(key: String, modifiers: Set<Modifier>) {
        self.key = key
        self.modifiers = modifiers
    }

    public static let allowedKeys: [String] = {
        var keys = (97...122).map { String(UnicodeScalar($0)!) }       // a–z
        keys += (0...9).map(String.init)
        keys += ["return", "tab", "escape", "delete", "forwarddelete", "space",
                 "up", "down", "left", "right", "home", "end", "pageup", "pagedown"]
        keys += (1...12).map { "f\($0)" }
        keys += ["-", "=", "[", "]", ";", "'", ",", ".", "/", "\\", "`"]
        return keys
    }()

    private static let keyAliases: [String: String] = [
        "enter": "return", "esc": "escape", "backspace": "delete",
    ]

    /// Case-insensitive, `+`-separated: any modifiers and exactly one allowed key. Anything else is nil.
    public static func parse(_ s: String) -> KeyCombo? {
        var modifiers: Set<Modifier> = []
        var key: String?
        for raw in s.split(separator: "+", omittingEmptySubsequences: false) {
            let token = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if let m = Modifier.aliases[token] {
                modifiers.insert(m)
                continue
            }
            let name = keyAliases[token] ?? token
            guard key == nil, allowedKeys.contains(name) else { return nil }
            key = name
        }
        guard let key else { return nil }
        return KeyCombo(key: key, modifiers: modifiers)
    }

    /// Parses one or more comma-separated shortcuts (e.g. `"cmd+a, delete"` or `"cmd+k, return"`).
    /// Also supports a single comma key (`","` or `"cmd+,"`). Returns `nil` if empty or any segment is invalid.
    public static func parseSequence(_ s: String) -> [KeyCombo]? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Fast path: if the whole string parses as a single combo (including "," or "cmd+,"), return it.
        if let single = parse(trimmed) { return [single] }
        let segments = trimmed.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !segments.isEmpty else { return nil }
        var combos: [KeyCombo] = []
        for seg in segments {
            guard let c = parse(seg) else { return nil }
            combos.append(c)
        }
        return combos.isEmpty ? nil : combos
    }

    /// Modifiers in the order cmd, ctrl, option, shift, then the key: `cmd+shift+q`.
    public var description: String {
        let order: [Modifier] = [.cmd, .ctrl, .option, .shift]
        return (order.filter { modifiers.contains($0) }.map(\.rawValue) + [key]).joined(separator: "+")
    }
}

public enum ScrollDirection: String, Sendable {
    case up, down, left, right
}

public enum ControlAction: Equatable, Sendable {
    case keys(KeyCombo)
    case type(String)
    case paste(String)
    /// `target` is the model's own name for what it clicks ("Share button"), at most 80 characters, or nil.
    case click(Double, Double, target: String?)
    case scroll(ScrollDirection, Int)
    case done(String)
    case ask(String)

    /// For logs: kind, coordinates and text length only, never the text.
    public var logDescription: String {
        switch self {
        case .keys(let combo): return "keys \(combo)"
        case .type(let t): return "type len=\(t.count)"
        case .paste(let t): return "paste len=\(t.count)"
        case .click(let a, let b, let target):
            // The target can echo screen content, so only its length is logged.
            return "click \(Self.number(a)),\(Self.number(b)) target=\(target?.count ?? 0)"
        case .scroll(let d, let n): return "scroll \(d.rawValue) \(n)"
        case .done: return "done"
        case .ask: return "ask"
        }
    }

    /// For the model's "Done so far" lines: text cut to 80 characters.
    public var promptDescription: String {
        switch self {
        case .keys(let combo): return "keys \(combo)"
        case .type(let t): return "type \"\(Self.cut(t))\""
        case .paste(let t): return "paste \"\(Self.cut(t))\""
        case .click(let a, let b, let target):
            let base = "click point_2d [\(Self.number(a)),\(Self.number(b))]"
            return target.map { base + " target \"\(Self.cut($0))\"" } ?? base
        case .scroll(let d, let n): return "scroll \(d.rawValue) \(n)"
        case .done(let s): return "done: \(Self.cut(s))"
        case .ask(let s): return "ask: \(Self.cut(s))"
        }
    }

    private static func number(_ v: Double) -> String {
        v == v.rounded() && abs(v) < 1e9 ? String(Int(v)) : String(v)
    }

    private static func cut(_ s: String) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\t", with: "\\t")
        return flat.count > 80 ? String(flat.prefix(80)) + "…" : flat
    }
}

public enum ControlProtocol {
    /// The last `PLAN {...}` line (JSON read from the marker to the end of the reply).
    public static func plan(fromReply reply: String) -> ControlPlan? {
        guard let json = jsonObject(afterLastMarker: "PLAN", in: reply),
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let goal = (obj["goal"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !goal.isEmpty,
              let steps = obj["steps"] as? [String], (1...10).contains(steps.count),
              steps.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return nil }
        return ControlPlan(goal: goal, steps: steps)
    }

    /// The last `PASTE {"text":"..."}` line; non-empty text only.
    public static func paste(fromReply reply: String) -> String? {
        guard let json = jsonObject(afterLastMarker: "PASTE", in: reply),
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let text = obj["text"] as? String, !text.isEmpty
        else { return nil }
        return text
    }

    /// The first balanced `{...}` object in the reply (fences and prose around it are ignored).
    public static func action(fromReply reply: String) -> ControlAction? {
        guard let json = firstObject(in: reply[...]),
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let kind = obj["action"] as? String else { return nil }
        switch kind {
        case "keys":
            guard let s = obj["keys"] as? String, let combo = KeyCombo.parse(s) else { return nil }
            return .keys(combo)
        case "type", "paste":
            guard let text = obj["text"] as? String, !text.isEmpty else { return nil }
            return kind == "type" ? .type(text) : .paste(text)
        case "click":
            guard let p = obj["point_2d"] as? [Any], p.count == 2,
                  let a = number(p[0]), let b = number(p[1]),
                  (0...1000).contains(a), (0...1000).contains(b) else { return nil }
            return .click(a, b, target: clickTarget(obj["target"]))
        case "scroll":
            guard let d = (obj["direction"] as? String).flatMap(ScrollDirection.init(rawValue:)) else { return nil }
            let amount = obj["amount"].flatMap(number).map { Int(min(max($0, 1), 10)) } ?? 3
            return .scroll(d, amount)
        case "done":
            return .done(obj["summary"] as? String ?? "")
        case "ask":
            guard let reason = obj["reason"] as? String, !reason.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return .ask(reason)
        default:
            return nil
        }
    }

    /// The optional click `target`: a string, trimmed, cut to 80 characters; empty or not a string is nil.
    private static func clickTarget(_ v: Any?) -> String? {
        guard let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return String(s.prefix(80))
    }

    private static func number(_ v: Any) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    /// From the last line that starts with `marker` (then a space or `{`) to the end of the reply:
    /// the first JSON object in it, raw control characters inside strings escaped.
    private static func jsonObject(afterLastMarker marker: String, in reply: String) -> String? {
        let lines = reply.split(separator: "\n", omittingEmptySubsequences: false)
        var found: Int?
        for (i, line) in lines.enumerated() where isMarkerLine(line, marker) { found = i }
        guard let i = found else { return nil }
        let first = lines[i].drop(while: \.isWhitespace).dropFirst(marker.count)
        let rest = ([first] + lines[(i + 1)...]).joined(separator: "\n")
        return firstObject(in: rest[...])
    }

    private static func isMarkerLine(_ line: Substring, _ marker: String) -> Bool {
        let t = line.drop(while: \.isWhitespace)
        guard t.hasPrefix(marker), let next = t.dropFirst(marker.count).first else { return false }
        return next == " " || next == "{"
    }

    /// The first balanced `{...}` (string-aware), with raw control characters inside string literals
    /// replaced by their JSON escapes so a model's literal newline or tab still decodes.
    static func firstObject(in text: Substring) -> String? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var out = ""
        var depth = 0
        var inString = false
        var escaped = false
        for c in text[start...] {
            if inString {
                if escaped {
                    escaped = false
                    out.append(c)
                } else if c == "\\" {
                    escaped = true
                    out.append(c)
                } else if c == "\"" {
                    inString = false
                    out.append(c)
                } else if c == "\n" { out += "\\n" }
                else if c == "\r" { out += "\\r" }
                else if c == "\t" { out += "\\t" }
                else if let a = c.asciiValue, a < 0x20 { out += String(format: "\\u%04x", a) }
                else { out.append(c) }
                continue
            }
            out.append(c)
            switch c {
            case "\"": inString = true
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return out }
            default: break
            }
        }
        return nil
    }
}

public enum TypingChunk: Equatable, Sendable {
    case text(String)
    case key(String)
}

public enum ControlText {
    /// One line for the approval panel: line breaks become spaces, and anything longer than `limit`
    /// characters ends in "…" (so model or page text can't blow the panel up).
    public static func clip(_ s: String, limit: Int = 120) -> String {
        let flat = s.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard flat.count > limit else { return flat }
        return String(flat.prefix(limit - 1)) + "…"
    }

    /// Preview rows for the paste panel: tabs shown as " | ", each row clipped, at most the first 5,
    /// then "… and <k> more rows". An empty trailing line is ignored.
    public static func pasteRows(_ text: String, maxRows: Int = 5) -> [String] {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        while lines.last?.isEmpty == true { lines.removeLast() }
        let rows = lines.map { clip($0.replacingOccurrences(of: "\t", with: " | ")) }
        guard rows.count > maxRows else { return rows }
        return Array(rows.prefix(maxRows)) + ["… and \(rows.count - maxRows) more rows"]
    }

    /// Splits text for typing: a line break becomes a Return press, a tab a Tab press, the rest stays text.
    public static func typingChunks(_ s: String) -> [TypingChunk] {
        var out: [TypingChunk] = []
        var run = ""
        func flush() {
            if !run.isEmpty { out.append(.text(run)); run = "" }
        }
        for c in s {   // "\r\n" is one Character in Swift
            switch c {
            case "\n", "\r\n", "\r": flush(); out.append(.key("return"))
            case "\t": flush(); out.append(.key("tab"))
            default: run.append(c)
            }
        }
        flush()
        return out
    }
}
