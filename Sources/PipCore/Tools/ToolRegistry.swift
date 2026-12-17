import Foundation

/// A single structured tool invocation emitted by the LLM (Gemini Function Calling).
public struct ToolCall: Equatable, Sendable {
    public var id: String
    public var name: String
    /// JSON-encoded argument dictionary string (kept as String for strict `Sendable` conformance).
    public var argumentsJSON: String
    /// Opaque token Gemini attaches to a call; it must be sent back with that call.
    public var thoughtSignature: String?

    public init(id: String = UUID().uuidString, name: String, argumentsJSON: String, thoughtSignature: String? = nil) {
        self.thoughtSignature = thoughtSignature
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }

    public func decodeArguments() -> [String: Any] {
        guard let data = argumentsJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    public func stringArg(_ key: String) -> String? {
        decodeArguments()[key] as? String
    }

    public func intArg(_ key: String) -> Int? {
        if let i = decodeArguments()[key] as? Int { return i }
        if let d = decodeArguments()[key] as? Double { return Int(d.rounded()) }
        return nil
    }

    public func doubleArg(_ key: String) -> Double? {
        if let d = decodeArguments()[key] as? Double { return d }
        if let i = decodeArguments()[key] as? Int { return Double(i) }
        return nil
    }

    public func boolArg(_ key: String) -> Bool? {
        decodeArguments()[key] as? Bool
    }

    public func stringArrayArg(_ key: String) -> [String] {
        let args = decodeArguments()
        if let arr = args[key] as? [String] { return arr }
        if let s = args[key] as? String, !s.isEmpty { return [s] }
        return []
    }

    public func modifiersArg(_ key: String = "modifiers") -> Set<Modifier> {
        Modifier.parseList(stringArrayArg(key))
    }
}

/// Identifies an OS privacy permission required by a tool that was not granted.
public enum MissingPermissionKind: String, Equatable, Sendable, Codable {
    case accessibility
    case screenRecording
    case automation
}

/// The result returned to the LLM after executing a tool.
public struct ToolExecutionResult: Equatable, Sendable {
    public var callID: String
    public var toolName: String
    public var succeeded: Bool
    public var summary: String
    /// Optional structured payload JSON string fed back to the model.
    public var outputJSON: String
    /// Set when an OS permission was missing (even if a graceful fallback like clipboard copy succeeded).
    public var missingPermission: MissingPermissionKind?
    /// True when the tool completed via a graceful fallback (e.g. clipboard copy or visual screenshot).
    public var usedFallback: Bool

    public init(callID: String,
                toolName: String,
                succeeded: Bool,
                summary: String,
                outputJSON: String? = nil,
                missingPermission: MissingPermissionKind? = nil,
                usedFallback: Bool = false) {
        self.callID = callID
        self.toolName = toolName
        self.succeeded = succeeded
        self.summary = summary
        self.missingPermission = missingPermission
        self.usedFallback = usedFallback
        if let outputJSON {
            self.outputJSON = outputJSON
        } else {
            let escaped = summary.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            var extra = ""
            if let perm = missingPermission { extra += ",\"missing_permission\":\"\(perm.rawValue)\"" }
            if usedFallback { extra += ",\"used_fallback\":true" }
            self.outputJSON = "{\"ok\":\(succeeded ? "true" : "false"),\"result\":\"\(escaped)\"\(extra)}"
        }
    }
}

/// Risk tier enforced in code (never prompt-only) before any tool executes.
public enum ExecutionTier: Int, Comparable, Sendable {
    /// Read-only queries (weather, location, screen inspect, read selection): always immediate.
    case tier0ReadOnly = 0
    /// Safe reversible direct intents (open app/URL, volume/media, direct text inject into non-password field).
    case tier1SafeDirect = 1
    /// Multi-step or stateful UI mutations (click/type/drag/scroll loop): autonomous with Esc stop or configurable confirm.
    case tier2StatefulUI = 2
    /// Irreversible / sensitive actions (send, delete, buy, quit app, password field): always hard-gated in code.
    case tier3HardGated = 3

    public static func < (lhs: ExecutionTier, rhs: ExecutionTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum ToolName: String, CaseIterable, Sendable {
    case getWeather = "get_weather"
    case getCurrentLocation = "get_current_location"
    case openApp = "open_app"
    case openURL = "open_url"
    case openSettings = "open_settings"
    case focusWindow = "focus_window"
    case systemControl = "system_control"
    case injectText = "inject_text"
    case readSelectedText = "read_selected_text"
    case inspectActiveUI = "inspect_active_ui"
    case captureScreen = "capture_screen"
    case uiMoveMouse = "ui_move_mouse"
    case uiClick = "ui_click"
    case uiDoubleClick = "ui_double_click"
    case uiRightClick = "ui_right_click"
    case uiDrag = "ui_drag"
    case uiType = "ui_type"
    case uiKeys = "ui_keys"
    case uiScroll = "ui_scroll"
    case pointAt = "point_at"
    case wait = "wait"
    case requestConfirmation = "request_confirmation"

    public var baseTier: ExecutionTier {
        switch self {
        case .getWeather, .getCurrentLocation, .readSelectedText, .inspectActiveUI, .captureScreen, .pointAt, .wait:
            return .tier0ReadOnly
        case .openApp, .openURL, .openSettings, .focusWindow, .systemControl, .injectText:
            return .tier1SafeDirect
        case .uiMoveMouse, .uiClick, .uiDoubleClick, .uiRightClick, .uiDrag, .uiType, .uiKeys, .uiScroll:
            return .tier2StatefulUI
        case .requestConfirmation:
            return .tier3HardGated
        }
    }
}

/// Generates Gemini `functionDeclarations` for Pip's built-in toolset.
public enum ToolRegistry {
    public struct Param: Sendable {
        public let name: String
        public let type: String
        public let description: String
        public let enumValues: [String]?
        public let itemsType: String?
        public let required: Bool

        public init(_ name: String,
                    _ type: String,
                    _ description: String,
                    enumValues: [String]? = nil,
                    itemsType: String? = nil,
                    required: Bool = false) {
            self.name = name
            self.type = type
            self.description = description
            self.enumValues = enumValues
            self.itemsType = itemsType
            self.required = required
        }
    }

    public struct Definition: Sendable {
        public let name: ToolName
        public let description: String
        public let params: [Param]

        public init(_ name: ToolName, _ description: String, _ params: [Param]) {
            self.name = name
            self.description = description
            self.params = params
        }
    }

    public static func definitions(weatherEnabled: Bool, screenControlEnabled: Bool) -> [Definition] {
        var list: [Definition] = [
            Definition(.getCurrentLocation,
                       "Returns the user's real-time city, region, country, coordinates, and timezone.",
                       []),
            Definition(.openApp,
                       "Launches or brings a desktop application to the front (e.g., Safari, Google Chrome, CapCut, WhatsApp, Notes, Spotify, Finder, Visual Studio Code).",
                       [Param("app_name", "string", "Application name to open or focus.", required: true)]),
            Definition(.openURL,
                       "Opens an https:// URL in the user's default web browser.",
                       [Param("url", "string", "Full https:// URL to open.", required: true)]),
            Definition(.openSettings,
                       "Opens Pip's standalone Control Center settings window to a specific section.",
                       [Param("section", "string", "Optional Control Center section to display.",
                              enumValues: ["overview", "permissions", "voice_audio", "intelligence", "appearance", "diagnostics"])]),
            Definition(.focusWindow,
                       "Switches focus to an open application and optionally raises a specific window matching window_title substring (e.g. 'Canva', 'Timeline', 'WhatsApp').",
                       [Param("app_name", "string", "Application name.", required: true),
                        Param("window_title", "string", "Optional case-insensitive substring of the target window title to raise.")]),
            Definition(.systemControl,
                       "Controls macOS system media, audio volume, or display settings.",
                       [Param("command", "string", "System action to run.",
                              enumValues: ["volume_up", "volume_down", "volume_set", "mute_toggle", "media_play_pause", "media_next", "media_previous", "brightness_up", "brightness_down"],
                              required: true),
                        Param("level", "integer", "Optional percentage 0-100 for volume_set.")]),
            Definition(.injectText,
                       "Directly inserts generated text, reply, email draft, code, or tab-separated table into the currently focused field of the active window.",
                       [Param("text", "string", "The exact text to insert. For spreadsheet tables use \\t between columns and \\n between rows.", required: true),
                        Param("format", "string", "Formatting hint.", enumValues: ["plain", "tabular", "markdown", "keystrokes"])]),
            Definition(.readSelectedText,
                       "Reads the currently highlighted/selected text from the active desktop application.",
                       []),
        ]

        if weatherEnabled {
            list.insert(Definition(.getWeather,
                                   "Gets live real-time weather conditions and forecast. Omit city to use the user's current location.",
                                   [Param("city", "string", "Optional city name (e.g., Tokyo, Jakarta). Omit for current location.")]),
                        at: 0)
        }

        if screenControlEnabled {
            list += [
                Definition(.inspectActiveUI,
                           "Reads the Accessibility tree of interactive buttons, fields, tabs, and menus in the active app with exact element IDs and screen coordinates. Automatically falls back to a visual screenshot on canvas/WebGL apps.",
                           []),
                Definition(.captureScreen,
                           "Captures a fresh screenshot of the active display when visual context is needed.",
                           []),
                Definition(.uiMoveMouse,
                           "Moves/hovers the mouse cursor to an element_id or normalized [y,x] coordinate without clicking (useful to reveal Canva hover controls, scrub video timelines, or open hover menus).",
                           [Param("element_id", "integer", "Element ID from inspect_active_ui (preferred)."),
                            Param("y", "number", "Normalized y (0-1000 from top) if element_id unavailable."),
                            Param("x", "number", "Normalized x (0-1000 from left) if element_id unavailable."),
                            Param("target", "string", "Short 2-5 word name of what is being hovered.", required: true)]),
                Definition(.uiClick,
                           "Clicks a UI element either by semantic element_id from inspect_active_ui or by normalized [y,x] 0-1000 coordinates. Supports optional modifier keys and multi-click count.",
                           [Param("element_id", "integer", "Element ID from inspect_active_ui (preferred)."),
                            Param("y", "number", "Normalized y (0-1000 from top) if element_id unavailable."),
                            Param("x", "number", "Normalized x (0-1000 from left) if element_id unavailable."),
                            Param("target", "string", "Short 2-5 word name of what is being clicked (e.g. 'Export button', 'Add a heading').", required: true),
                            Param("modifiers", "array", "Optional held modifiers during click (e.g. ['shift'] or ['cmd'] for multi-select).", itemsType: "string"),
                            Param("click_count", "integer", "Optional click count 1-3 (default 1; 2=double, 3=triple-click paragraph).")]),
                Definition(.uiDoubleClick,
                           "Double-clicks at an element_id or normalized [y,x] coordinate.",
                           [Param("element_id", "integer", "Element ID from inspect_active_ui."),
                            Param("y", "number", "Normalized y (0-1000)."),
                            Param("x", "number", "Normalized x (0-1000)."),
                            Param("target", "string", "Short label of the click target.", required: true)]),
                Definition(.uiRightClick,
                           "Right-clicks (context menu) at an element_id or normalized [y,x] coordinate.",
                           [Param("element_id", "integer", "Element ID from inspect_active_ui."),
                            Param("y", "number", "Normalized y (0-1000)."),
                            Param("x", "number", "Normalized x (0-1000)."),
                            Param("target", "string", "Short label of the target.", required: true)]),
                Definition(.uiDrag,
                           "Drags the mouse from [from_y, from_x] to [to_y, to_x] in 0-1000 normalized screen coordinates. Supports optional held modifiers (e.g. ['option'] to duplicate or ['shift'] to constrain axis).",
                           [Param("from_y", "number", "Start y (0-1000).", required: true),
                            Param("from_x", "number", "Start x (0-1000).", required: true),
                            Param("to_y", "number", "End y (0-1000).", required: true),
                            Param("to_x", "number", "End x (0-1000).", required: true),
                            Param("modifiers", "array", "Optional modifiers held during drag (e.g. ['option'], ['shift']).", itemsType: "string")]),
                Definition(.uiType,
                           "Types keystrokes into the active app. Use \\t for Tab and \\n for Return.",
                           [Param("text", "string", "Text to type.", required: true)]),
                Definition(.uiKeys,
                           "Presses a keyboard shortcut or comma-separated chord sequence such as 'cmd+c', 'cmd+l', 'cmd+shift+t', 'cmd+a, delete', 'return', 'escape'.",
                           [Param("keys", "string", "Shortcut string or comma-separated sequence of shortcuts.", required: true),
                            Param("steps", "array", "Optional array of sequential shortcut strings (alternative to comma-separated keys).", itemsType: "string")]),
                Definition(.uiScroll,
                           "Scrolls the active window or a specific pane/sidebar/timeline by optionally positioning the cursor at element_id or [y,x] first.",
                           [Param("direction", "string", "Scroll direction.", enumValues: ["up", "down", "left", "right"], required: true),
                            Param("amount", "integer", "Scroll lines (1-10) or pixel ticks (1-100 when unit='pixel')."),
                            Param("element_id", "integer", "Optional element_id of the pane/sidebar to hover before scrolling."),
                            Param("y", "number", "Optional normalized y (0-1000) to hover before scrolling."),
                            Param("x", "number", "Optional normalized x (0-1000) to hover before scrolling."),
                            Param("unit", "string", "Scroll unit.", enumValues: ["line", "pixel"])]),
                Definition(.pointAt,
                           "Highlights a location on screen with a visual pointer without clicking.",
                           [Param("y", "number", "Normalized y (0-1000 from top).", required: true),
                            Param("x", "number", "Normalized x (0-1000 from left).", required: true),
                            Param("label", "string", "Short label to show next to the pointer.", required: true)]),
                Definition(.wait,
                           "Waits briefly for an app or page to finish loading (100-3000 ms).",
                           [Param("ms", "integer", "Milliseconds to wait (100-3000).", required: true)]),
                Definition(.requestConfirmation,
                           "Requests explicit user approval ONLY for destructive/irreversible actions or genuinely unresolvable high-impact target ambiguity (e.g. 'Delete that file' when multiple files are visible and none is selected). Never use for safe reversible edits.",
                           [Param("reason", "string", "Concise explanation of the destructive action or ambiguity requiring confirmation.", required: true),
                            Param("proposed_action", "string", "Short description of the exact action awaiting approval.", required: true)]),
            ]
        }
        return list
    }

    /// Encodes tool definitions for Gemini `tools: [{"functionDeclarations": [...]}]`.
    public static func geminiFunctionDeclarations(weatherEnabled: Bool, screenControlEnabled: Bool) -> [[String: Any]] {
        definitions(weatherEnabled: weatherEnabled, screenControlEnabled: screenControlEnabled).map { def in
            var properties: [String: Any] = [:]
            var required: [String] = []
            for p in def.params {
                var prop: [String: Any] = [
                    "type": p.type.uppercased(),
                    "description": p.description,
                ]
                if let vals = p.enumValues { prop["enum"] = vals }
                if let itemType = p.itemsType { prop["items"] = ["type": itemType.uppercased()] }
                properties[p.name] = prop
                if p.required { required.append(p.name) }
            }
            var paramsSchema: [String: Any] = [
                "type": "OBJECT",
                "properties": properties,
            ]
            if !required.isEmpty { paramsSchema["required"] = required }
            return [
                "name": def.name.rawValue,
                "description": def.description,
                "parameters": paramsSchema,
            ]
        }
    }
}
