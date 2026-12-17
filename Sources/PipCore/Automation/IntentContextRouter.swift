import Foundation

/// Execution routing decision computed in `<1 ms` from the user utterance + `ActiveWindowContext`.
public struct TurnRoutingPlan: Equatable, Sendable {
    /// Keep and send the already-captured screenshot in Turn 1 so visual/canvas apps need zero extra round-trips.
    public var attachScreenshot: Bool
    /// Pre-extract the active app's semantic Accessibility tree (`UISnapshot`) into Turn 1 context.
    public var preloadUISnapshot: Bool
    /// Allow Google Search web grounding (disabled on pure GUI/OS control intents so Gemini calls tools immediately).
    public var enableSearchGrounding: Bool
    /// Deterministic `<50 ms` OS tool call when the command is a single unambiguous OS action (works offline too).
    public var localFastPath: ToolCall?
    /// Diagnostic label for telemetry (`pip.log` / `latency.jsonl`).
    public var reason: String

    public init(attachScreenshot: Bool,
                preloadUISnapshot: Bool,
                enableSearchGrounding: Bool,
                localFastPath: ToolCall? = nil,
                reason: String) {
        self.attachScreenshot = attachScreenshot
        self.preloadUISnapshot = preloadUISnapshot
        self.enableSearchGrounding = enableSearchGrounding
        self.localFastPath = localFastPath
        self.reason = reason
    }
}

/// Context-aware intent router replacing spreadsheet-biased keyword gates:
/// - Infers GUI/editing intent from active window context (Canva, CapCut, DaVinci, WhatsApp, VS Code, Finder…)
/// - Preserves speculative screenshots & preloads semantic UI controls on Turn 1 for 1-pass direct execution
/// - Dispatches atomic OS commands (`open Safari`, `mute volume`, `play/pause`) in `<50 ms` without LLM latency
public enum IntentContextRouter {
    private static let compoundConnectors: Set<String> = [
        "and", "then", "after", "while", "also", "plus",
        "terus", "lalu", "kemudian", "dan", "serta",
    ]

    private static let uiControlVerbs: Set<String> = [
        "click", "tap", "press", "hover", "move", "drag", "drop", "scroll", "swipe", "select", "highlight",
        "type", "insert", "paste", "write", "fill", "enter", "put", "add", "create", "make", "edit", "change",
        "replace", "rename", "format", "bold", "italic", "center", "align", "resize", "crop", "rotate", "flip",
        "split", "trim", "cut", "copy", "duplicate", "export", "download", "save", "share", "send", "reply",
        "delete", "remove", "trash", "close", "zoom", "undo", "redo", "search", "find", "filter", "sort",
        // Indonesian
        "klik", "tekan", "geser", "gulir", "pilih", "ketik", "masukkan", "tempel", "tulis", "tuliskan",
        "isi", "isikan", "tambah", "tambahkan", "buat", "buatkan", "ubah", "ganti", "potong", "salin",
        "ekspor", "simpan", "balas", "kirim", "hapus", "tutup", "cari",
    ]

    private static let uiControlSubstrings: [String] = [
        "playhead", "timeline", "canvas", "sidebar", "toolbar", "layer", "template", "heading", "subtitle",
        "textbox", "text box", "dropdown", "checkbox", "button", "tab", "window", "menu",
        // Japanese UI/editing phrases
        "クリック", "スクロール", "ドラッグ", "入力", "貼り付け", "追加", "作成", "削除", "分割", "書き出し",
        "保存", "返信", "送信", "選択", "ボタン", "画面", "この", "これ", "ここ",
    ]

    private static let pureUtilityPatterns: [String] = [
        "weather", "cuaca", "天気", "temperature", "suhu",
        "what time", "jam berapa", "何時", "what date", "tanggal berapa", "何日",
        "where am i", "di mana saya",
    ]

    public static func route(utterance: String, windowContext: ActiveWindowContext?) -> TurnRoutingPlan {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let words = lower.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let wordSet = Set(words)

        // 1. Check unambiguous atomic OS fast-path commands (<50 ms, zero LLM needed)
        if let fastCall = matchAtomicOSFastPath(trimmed: trimmed, lower: lower, words: words, wordSet: wordSet) {
            return TurnRoutingPlan(
                attachScreenshot: false,
                preloadUISnapshot: false,
                enableSearchGrounding: false,
                localFastPath: fastCall,
                reason: "fast-path:\(fastCall.name)"
            )
        }

        // 2. Pure weather / location / clock queries never need screenshots or UI trees
        if pureUtilityPatterns.contains(where: lower.contains),
           wordSet.isDisjoint(with: ["screen", "layar", "sheet", "canva", "here", "this", "ini"]) {
            return TurnRoutingPlan(
                attachScreenshot: false,
                preloadUISnapshot: false,
                enableSearchGrounding: true,
                reason: "utility-query"
            )
        }

        // 3. Explicit screen, pointing, or GUI/editing control intent
        let hasUIVerb = !wordSet.isDisjoint(with: uiControlVerbs)
        let hasUISubstring = uiControlSubstrings.contains(where: lower.contains)
        let explicitScreen = ScreenRouter.obviouslyAboutScreen(trimmed) || ScreenRouter.mightBeAboutScreen(trimmed)
        let osAction = ActionIntent.looksLikeOSAction(trimmed)

        if hasUIVerb || hasUISubstring || osAction {
            // Pure action intent -> attach screenshot & preload semantic UI tree, disable web search prose drift
            return TurnRoutingPlan(
                attachScreenshot: true,
                preloadUISnapshot: true,
                enableSearchGrounding: false,
                reason: "direct-ui-control"
            )
        }

        if explicitScreen {
            // Screen question ("What does this error mean?", "Summarize this page") -> keep visual + UI tree + grounding
            return TurnRoutingPlan(
                attachScreenshot: true,
                preloadUISnapshot: true,
                enableSearchGrounding: true,
                reason: "screen-context-query"
            )
        }

        // 4. Active-window context inference: short/contextual utterances inside creative, web, or messaging apps
        if let ctx = windowContext {
            switch ctx.category {
            case .browserWebApp(let site) where site != nil:
                // Inside Canva, Figma, Docs, Sheets: ambiguous short imperatives almost always refer to the open project
                if words.count <= 10 && !isGeneralTriviaQuestion(words: words, lower: lower) {
                    return TurnRoutingPlan(
                        attachScreenshot: true,
                        preloadUISnapshot: true,
                        enableSearchGrounding: false,
                        reason: "webapp-context:\(site!)"
                    )
                }
            case .videoOrCreativeEditor:
                if words.count <= 10 && !isGeneralTriviaQuestion(words: words, lower: lower) {
                    return TurnRoutingPlan(
                        attachScreenshot: true,
                        preloadUISnapshot: true,
                        enableSearchGrounding: false,
                        reason: "creative-editor-context"
                    )
                }
            default:
                break
            }
        }

        // 5. General knowledge / conversational query
        return TurnRoutingPlan(
            attachScreenshot: false,
            preloadUISnapshot: false,
            enableSearchGrounding: true,
            reason: "general-knowledge"
        )
    }

    // MARK: Atomic OS Fast-Path Matcher

    private static func matchAtomicOSFastPath(trimmed: String, lower: String, words: [String], wordSet: Set<String>) -> ToolCall? {
        guard !words.isEmpty, !lower.contains("http") else {
            return nil
        }

        // "open Pip settings" / "open control center" / "pip permissions" -> <50 ms Control Center launch
        if let settingsSection = matchOpenSettingsFastPath(lower: lower) {
            return ToolCall(name: ToolName.openSettings.rawValue, argumentsJSON: "{\"section\":\"\(settingsSection)\"}")
        }

        guard wordSet.isDisjoint(with: compoundConnectors) else {
            return nil
        }

        // Volume / Media / Brightness atomic commands
        switch lower.trimmingCharacters(in: .punctuationCharacters) {
        case "volume up", "turn up volume", "turn up the volume", "louder", "naikkan volume", "keraskan suara":
            return makeSystemCall("volume_up")
        case "volume down", "turn down volume", "turn down the volume", "quieter", "turunkan volume", "kecilkan suara":
            return makeSystemCall("volume_down")
        case "mute", "mute volume", "unmute", "toggle mute", "bisukan", "matikan suara":
            return makeSystemCall("mute_toggle")
        case "play", "pause", "resume", "play music", "pause music", "putar musik", "jeda":
            return makeSystemCall("media_play_pause")
        case "next track", "next song", "skip song", "lagu berikutnya":
            return makeSystemCall("media_next")
        case "previous track", "previous song", "lagu sebelumnya":
            return makeSystemCall("media_previous")
        case "brightness up", "increase brightness", "cerahkan layar":
            return makeSystemCall("brightness_up")
        case "brightness down", "decrease brightness", "redupkan layar":
            return makeSystemCall("brightness_down")
        default:
            break
        }

        // "open <App>" / "launch <App>" / "buka <App>" / "switch to <App>" / "focus <App>"
        // Strip conversational polite prefixes ("Can you open my Chrome?", "Please launch Safari", "Tolong buka Notes")
        let politeOriginal = stripPoliteLeadIn(trimmed)
        let politeLower = politeOriginal.lowercased()
        let openPrefixes = ["open ", "launch ", "start ", "buka ", "bukakan "]
        let focusPrefixes = ["switch to ", "focus ", "pindah ke "]
        let excludedTargets: Set<String> = ["url", "website", "link", "tab", "file", "folder", "menu", "this", "that", "it", "ini", "itu", "screen", "window"]

        for prefix in openPrefixes where politeLower.hasPrefix(prefix) {
            if let target = extractAppTarget(from: politeOriginal, dropCount: prefix.count, excluded: excludedTargets) {
                return ToolCall(name: ToolName.openApp.rawValue, argumentsJSON: "{\"app_name\":\"\(escapeJSON(target))\"}")
            }
        }
        for prefix in focusPrefixes where politeLower.hasPrefix(prefix) {
            if let target = extractAppTarget(from: politeOriginal, dropCount: prefix.count, excluded: excludedTargets) {
                return ToolCall(name: ToolName.focusWindow.rawValue, argumentsJSON: "{\"app_name\":\"\(escapeJSON(target))\"}")
            }
        }
        return nil
    }

    private static let politeLeadIns: [String] = [
        "can you please ", "could you please ", "would you please ",
        "can you ", "could you ", "would you ", "will you ", "please ",
        "hey pip ", "hello pip ", "pip ", "tolong ", "coba ", "bisa ",
    ]

    private static let appAliases: [String: String] = [
        "chrome": "Google Chrome",
        "vscode": "Visual Studio Code",
        "vs code": "Visual Studio Code",
        "edge": "Microsoft Edge",
        "word": "Microsoft Word",
        "excel": "Microsoft Excel",
        "powerpoint": "Microsoft PowerPoint",
    ]

    private static func stripPoliteLeadIn(_ original: String) -> String {
        var cur = original.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed {
            changed = false
            let low = cur.lowercased()
            for p in politeLeadIns where low.hasPrefix(p) {
                cur = String(cur.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }
        return cur
    }

    private static func matchOpenSettingsFastPath(lower: String) -> String? {
        let clean = lower.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let settingsTriggers = [
            "open pip settings", "open pip preferences", "open control center", "pip settings",
            "show pip settings", "open settings", "open preferences",
            "buka pengaturan pip", "buka setelan pip", "pengaturan pip",
        ]
        guard settingsTriggers.contains(where: { clean == $0 || clean.hasPrefix($0 + " ") }) ||
              (clean.contains("pip") && (clean.contains("settings") || clean.contains("preferences") || clean.contains("control center") || clean.contains("permission") || clean.contains("pengaturan"))) else {
            return nil
        }
        if clean.contains("permission") || clean.contains("izin") { return "permissions" }
        if clean.contains("voice") || clean.contains("audio") || clean.contains("mic") || clean.contains("tts") { return "voice_audio" }
        if clean.contains("theme") || clean.contains("appearance") || clean.contains("tema") { return "appearance" }
        if clean.contains("diagnostic") || clean.contains("log") { return "diagnostics" }
        if clean.contains("intelligence") || clean.contains("brain") || clean.contains("weather") { return "intelligence" }
        return "overview"
    }

    private static func extractAppTarget(from original: String, dropCount: Int, excluded: Set<String>) -> String? {
        var raw = String(original.dropFirst(dropCount))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        for article in ["my ", "the ", "a ", "an "] where raw.lowercased().hasPrefix(article) {
            raw = String(raw.dropFirst(article.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        let tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard (1...4).contains(tokens.count), !raw.contains(".") else { return nil }
        let lowerTokens = Set(tokens.map { $0.lowercased() })
        guard lowerTokens.isDisjoint(with: excluded) else { return nil }
        return appAliases[raw.lowercased()] ?? raw
    }

    private static func makeSystemCall(_ cmd: String) -> ToolCall {
        ToolCall(name: ToolName.systemControl.rawValue, argumentsJSON: "{\"command\":\"\(cmd)\"}")
    }

    private static func isGeneralTriviaQuestion(words: [String], lower: String) -> Bool {
        guard let first = words.first else { return false }
        let triviaStarters: Set<String> = ["who", "when", "why", "where", "siapa", "kapan", "mengapa", "kenapa", "berapa"]
        if triviaStarters.contains(first) { return true }
        if (first == "what" || first == "apa") && (lower.contains("capital") || lower.contains("ibu kota") || lower.contains("times") || lower.contains("plus")) {
            return true
        }
        return false
    }

    private static func escapeJSON(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
