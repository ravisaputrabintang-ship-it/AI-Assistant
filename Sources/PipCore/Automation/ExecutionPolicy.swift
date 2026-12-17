import CoreGraphics
import Foundation

/// A compact, platform-agnostic representation of an interactive UI element extracted from
/// macOS Accessibility (`AXUIElement`) or Windows UI Automation (`IUIAutomation`).
public struct UIElementNode: Equatable, Sendable, Codable {
    public var id: Int
    public var role: String
    public var title: String
    public var valuePreview: String?
    /// Screen frame in global top-left coordinates.
    public var frame: CGRect
    public var isEnabled: Bool
    public var isFocused: Bool

    public init(id: Int, role: String, title: String, valuePreview: String? = nil,
                frame: CGRect, isEnabled: Bool = true, isFocused: Bool = false) {
        self.id = id
        self.role = role
        self.title = title
        self.valuePreview = valuePreview
        self.frame = frame
        self.isEnabled = isEnabled
        self.isFocused = isFocused
    }

    public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    public var compactLine: String {
        let focusMark = isFocused ? " [FOCUSED]" : ""
        let val = valuePreview.map { " val=\"\(String($0.prefix(30)))\"" } ?? ""
        return "[\(id)] \(role) \"\(String(title.prefix(50)))\"\(val)\(focusMark) (\(Int(frame.midX)),\(Int(frame.midY)))"
    }
}

/// Snapshot of the frontmost application's semantic UI tree.
public struct UISnapshot: Equatable, Sendable {
    public var appName: String
    public var bundleID: String
    public var windowTitle: String?
    public var elements: [UIElementNode]
    public var capturedAt: Date

    public init(appName: String, bundleID: String, windowTitle: String?,
                elements: [UIElementNode], capturedAt: Date = Date()) {
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.elements = elements
        self.capturedAt = capturedAt
    }

    public func element(withID id: Int) -> UIElementNode? {
        elements.first { $0.id == id }
    }

    /// Formats a token-efficient summary (max 60 elements) for LLM tool responses.
    public func promptSummary(limit: Int = 60) -> String {
        var header = "App: \(appName) (\(bundleID))"
        if let w = windowTitle, !w.isEmpty { header += " | Window: \"\(String(w.prefix(80)))\"" }
        guard !elements.isEmpty else { return header + "\nNo semantic elements exposed (use screenshot + coordinates)." }
        let lines = elements.prefix(limit).map(\.compactLine)
        return ([header] + lines).joined(separator: "\n")
    }
}

/// Result of evaluating a proposed tool call against Pip's hard-coded safety tiers.
public enum PolicyVerdict: Equatable, Sendable {
    /// Execute immediately with no confirmation dialog.
    case allowDirect
    /// Require explicit user confirmation with the given reason.
    case requireConfirmation(reason: String)
    /// Ask once before the request's first typing or clicking; one yes covers the rest of that request.
    case requirePlanApproval(reason: String)
    /// Hard-block execution (e.g., password field or forbidden URL scheme).
    case block(reason: String)
}

/// Context-aware destructive-action classifier used by `ExecutionPolicy` so safe, reversible UI edits
/// execute with zero friction while irreversible or high-impact actions always require explicit user confirmation.
public enum DestructiveActionGate {
    /// Shortcuts that permanently quit, force-quit, or trash/delete items regardless of app.
    public static let alwaysDestructiveShortcuts: Set<KeyCombo> = {
        let raw = [
            "cmd+q", "cmd+shift+q", "cmd+option+shift+q", "ctrl+cmd+q", "cmd+option+escape",
            "cmd+delete", "cmd+shift+delete", "cmd+option+delete",
        ]
        return Set(raw.compactMap(KeyCombo.parse))
    }()

    /// Destructive / irreversible click target keywords (Latin whole-word phrases + CJK substrings).
    public static let destructiveClickTerms: [String] = [
        // File / content deletion
        "delete", "remove", "trash", "move to trash", "empty trash", "erase", "format",
        // External send / publish
        "send", "submit", "post", "publish", "broadcast",
        // Payments / checkout
        "buy", "pay", "purchase", "order", "checkout", "place order", "subscribe",
        // Overwriting / discarding / signing out
        "overwrite", "replace", "discard", "don't save", "dont save", "revert", "sign out", "log out",
        // Indonesian
        "kirim", "hapus", "beli", "bayar", "pesan", "terbitkan", "keluar", "timpa",
        // Japanese
        "送信", "削除", "購入", "公開", "上書き",
    ]

    /// "Share" terms only gate outside creative/document web-app editors where "Share" merely opens an export/share popover.
    private static let shareTerms: [String] = ["share", "bagikan", "共有"]

    public static func destructiveShortcutReason(_ combo: KeyCombo, windowContext: ActiveWindowContext?) -> String? {
        if alwaysDestructiveShortcuts.contains(combo) {
            return "This shortcut can quit or delete things: \(combo)"
        }
        // In messaging / email clients (or unknown context), Cmd+Return transmits an external message.
        if combo == KeyCombo(key: "return", modifiers: [.cmd]) {
            if windowContext == nil || windowContext?.category == .messagingOrMail {
                return "This shortcut sends an external message: \(combo)"
            }
        }
        return nil
    }

    public static func isDestructiveClickLabel(_ label: String, windowContext: ActiveWindowContext?) -> Bool {
        if matchesAnyTerm(destructiveClickTerms, in: label) {
            return true
        }
        // In Canva, Figma, Docs, Sheets, or creative/video editors, clicking the top-bar "Share" button
        // opens a non-destructive export/share menu (actual Send/Publish buttons inside are gated above).
        if matchesAnyTerm(shareTerms, in: label) {
            if let cat = windowContext?.category {
                switch cat {
                case .browserWebApp, .videoOrCreativeEditor:
                    return false
                default:
                    return true
                }
            }
            return true
        }
        return false
    }

    private static func matchesAnyTerm(_ terms: [String], in raw: String) -> Bool {
        let lower = raw.lowercased()
        let tokens = lower.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") }).map(String.init)
        for term in terms {
            if term.unicodeScalars.contains(where: { !$0.isASCII }) {
                if lower.contains(term) { return true }
                continue
            }
            let phrase = term.split(separator: " ").map(String.init)
            guard !phrase.isEmpty, tokens.count >= phrase.count else { continue }
            for start in 0...(tokens.count - phrase.count)
            where Array(tokens[start..<(start + phrase.count)]) == phrase {
                return true
            }
        }
        return false
    }
}

/// Hard-coded execution policy enforced in Swift before any tool call runs.
public enum ExecutionPolicy {
    public static func evaluate(call: ToolCall,
                                mode: ExecutionSafetyMode,
                                windowContext: ActiveWindowContext? = nil,
                                focusSecurity: FocusSecurity = .notSecure,
                                clickedLabel: String? = nil) -> PolicyVerdict {
        guard let tool = ToolName(rawValue: call.name) else {
            return .block(reason: "Unknown tool: \(call.name)")
        }

        // 0. Explicit model ambiguity / destructive confirmation request
        if tool == .requestConfirmation {
            let reason = call.stringArg("reason")?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .requireConfirmation(reason: (reason?.isEmpty == false) ? reason! : "Please confirm this action.")
        }

        // 1. URL scheme validation
        if tool == .openURL {
            guard let raw = call.stringArg("url"),
                  let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  ["https", "http"].contains(scheme) else {
                return .block(reason: "Only http:// and https:// URLs can be opened directly.")
            }
        }

        // 2. Hard password-field protection (never bypassed regardless of mode)
        let mutatesText: Bool = (tool == .injectText || tool == .uiType || tool == .uiKeys)
        if mutatesText {
            if focusSecurity == .passwordField {
                return .block(reason: ControlRules.secureMessage(.passwordField) ?? "Password field detected.")
            }
            if focusSecurity == .secureInputOn {
                // Allow pure navigation keys even under secure input
                if tool == .uiKeys {
                    let combos = parseKeyCallCombos(call)
                    if !combos.isEmpty, combos.allSatisfy({
                        ($0.modifiers.isEmpty && ["tab", "escape", "left", "right", "up", "down"].contains($0.key))
                            || ($0.modifiers == [.shift] && $0.key == "tab")
                    }) {
                        return .allowDirect
                    }
                }
                return .block(reason: ControlRules.secureMessage(.secureInputOn) ?? "Secure input is enabled.")
            }
        }

        // 3. Tier 3 hard-gated destructive shortcuts & destructive click targets (context-aware)
        if tool == .uiKeys {
            let combos = parseKeyCallCombos(call)
            for combo in combos {
                if let reason = DestructiveActionGate.destructiveShortcutReason(combo, windowContext: windowContext) {
                    return .requireConfirmation(reason: reason)
                }
            }
        }

        if tool == .uiClick || tool == .uiDoubleClick || tool == .uiRightClick {
            if let label = clickedLabel, DestructiveActionGate.isDestructiveClickLabel(label, windowContext: windowContext) {
                return .requireConfirmation(reason: "This looks like a \"\(ControlText.clip(label, limit: 60))\" button.")
            }
            if let target = call.stringArg("target"), DestructiveActionGate.isDestructiveClickLabel(target, windowContext: windowContext) {
                return .requireConfirmation(reason: "I'm about to click \"\(ControlText.clip(target, limit: 60))\".")
            }
        }

        // 4. Risk-tier evaluation against user's ExecutionSafetyMode
        let tier = tool.baseTier
        switch (tier, mode) {
        case (.tier0ReadOnly, _):
            return .allowDirect
        case (.tier1SafeDirect, .confirmMultiStep) where tool == .injectText,
             (.tier2StatefulUI, .confirmMultiStep) where tool != .uiScroll && tool != .uiMoveMouse:
            return .requirePlanApproval(reason: "Let me type and click for this request?")
        case (.tier1SafeDirect, .direct), (.tier1SafeDirect, .confirmMultiStep):
            return .allowDirect
        case (.tier1SafeDirect, .strict):
            return .requireConfirmation(reason: "Allow Pip to run \(tool.rawValue)?")
        case (.tier2StatefulUI, .direct), (.tier2StatefulUI, .confirmMultiStep):
            return .allowDirect
        case (.tier2StatefulUI, .strict):
            let desc = call.stringArg("target") ?? tool.rawValue
            return .requireConfirmation(reason: "Allow UI action: \(ControlText.clip(desc, limit: 60))?")
        case (.tier3HardGated, _):
            return .requireConfirmation(reason: "Confirm sensitive action: \(tool.rawValue)")
        }
    }

    private static func parseKeyCallCombos(_ call: ToolCall) -> [KeyCombo] {
        let steps = call.stringArrayArg("steps")
        if !steps.isEmpty {
            return steps.compactMap { KeyCombo.parseSequence($0) }.flatMap { $0 }
        }
        if let raw = call.stringArg("keys") {
            return KeyCombo.parseSequence(raw) ?? []
        }
        return []
    }
}

/// Normalized real-time weather snapshot returned by `WeatherService`.
public struct WeatherSnapshot: Equatable, Sendable, Codable {
    public var locationName: String
    public var temperatureC: Double
    public var feelsLikeC: Double
    public var humidityPercent: Int
    public var windKmh: Double
    public var weatherCode: Int
    public var condition: String
    public var highC: Double?
    public var lowC: Double?
    public var precipitationProbPercent: Int?
    public var fetchedAt: Date

    public init(locationName: String, temperatureC: Double, feelsLikeC: Double,
                humidityPercent: Int, windKmh: Double, weatherCode: Int, condition: String,
                highC: Double? = nil, lowC: Double? = nil, precipitationProbPercent: Int? = nil,
                fetchedAt: Date = Date()) {
        self.locationName = locationName
        self.temperatureC = temperatureC
        self.feelsLikeC = feelsLikeC
        self.humidityPercent = humidityPercent
        self.windKmh = windKmh
        self.weatherCode = weatherCode
        self.condition = condition
        self.highC = highC
        self.lowC = lowC
        self.precipitationProbPercent = precipitationProbPercent
        self.fetchedAt = fetchedAt
    }

    public func formattedTemperature(_ c: Double, unit: TemperatureUnit) -> String {
        let v = unit == .celsius ? c : (c * 9.0 / 5.0 + 32.0)
        return "\(Int(v.rounded()))\(unit.symbol)"
    }

    public func summary(unit: TemperatureUnit) -> String {
        var s = "\(locationName): \(formattedTemperature(temperatureC, unit: unit)), \(condition) (feels like \(formattedTemperature(feelsLikeC, unit: unit)), humidity \(humidityPercent)%, wind \(Int(windKmh.rounded())) km/h)"
        if let hi = highC, let lo = lowC {
            s += ", today's high \(formattedTemperature(hi, unit: unit)) / low \(formattedTemperature(lo, unit: unit))"
        }
        if let rain = precipitationProbPercent {
            s += ", rain chance \(rain)%"
        }
        return s
    }

    /// Maps standard WMO weather interpretation codes (used by Open-Meteo) to readable text.
    public static func describeWMOCode(_ code: Int) -> String {
        switch code {
        case 0: "Clear sky"
        case 1: "Mainly clear"
        case 2: "Partly cloudy"
        case 3: "Overcast"
        case 45, 48: "Foggy"
        case 51, 53, 55: "Drizzle"
        case 56, 57: "Freezing drizzle"
        case 61, 63, 65: "Rain"
        case 66, 67: "Freezing rain"
        case 71, 73, 75, 77: "Snow"
        case 80, 81, 82: "Rain showers"
        case 85, 86: "Snow showers"
        case 95: "Thunderstorm"
        case 96, 99: "Thunderstorm with hail"
        default: "Cloudy"
        }
    }
}

/// Real-time location resolved from OS CoreLocation, keyless IP fallback, or manual override.
public struct ResolvedLocation: Equatable, Sendable, Codable {
    public enum Source: String, Sendable, Codable {
        case osCoreLocation
        case ipFallback
        case manualOverride
    }

    public var city: String
    public var region: String?
    public var country: String
    public var latitude: Double
    public var longitude: Double
    public var timeZone: String
    public var source: Source
    public var resolvedAt: Date

    public init(city: String, region: String? = nil, country: String,
                latitude: Double, longitude: Double, timeZone: String,
                source: Source, resolvedAt: Date = Date()) {
        self.city = city
        self.region = region
        self.country = country
        self.latitude = latitude
        self.longitude = longitude
        self.timeZone = timeZone
        self.source = source
        self.resolvedAt = resolvedAt
    }

    public var displayName: String {
        if let region, !region.isEmpty, region != city {
            return "\(city), \(region), \(country)"
        }
        return country.isEmpty ? city : "\(city), \(country)"
    }
}
