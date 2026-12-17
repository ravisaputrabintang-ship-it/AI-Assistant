import Foundation

/// Factual runtime context injected into every turn so the model never hallucinates the date,
/// OS platform, active desktop app/category, focused input control, preloaded UI elements, or user location.
public struct ContextEnvelope: Equatable, Sendable {
    public var timestamp: Date
    public var timeZoneIdentifier: String
    public var osDescription: String
    public var activeAppName: String?
    public var activeAppBundleID: String?
    public var activeWindowTitle: String?
    public var windowContext: ActiveWindowContext?
    public var preloadedUISummary: String?
    public var locationSummary: String?
    public var temperatureUnit: TemperatureUnit

    public init(timestamp: Date = Date(),
                timeZoneIdentifier: String = TimeZone.current.identifier,
                osDescription: String = ProcessInfo.processInfo.operatingSystemVersionString,
                activeAppName: String? = nil,
                activeAppBundleID: String? = nil,
                activeWindowTitle: String? = nil,
                windowContext: ActiveWindowContext? = nil,
                preloadedUISummary: String? = nil,
                locationSummary: String? = nil,
                temperatureUnit: TemperatureUnit = .celsius) {
        self.timestamp = timestamp
        self.timeZoneIdentifier = timeZoneIdentifier
        self.osDescription = osDescription
        self.activeAppName = activeAppName ?? windowContext?.appName
        self.activeAppBundleID = activeAppBundleID ?? windowContext?.bundleID
        self.activeWindowTitle = activeWindowTitle ?? windowContext?.windowTitle
        self.windowContext = windowContext
        self.preloadedUISummary = preloadedUISummary
        self.locationSummary = locationSummary
        self.temperatureUnit = temperatureUnit
    }

    /// Compact grounding block appended to the system prompt.
    public func promptBlock() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? .current
        df.dateFormat = "EEEE, yyyy-MM-dd HH:mm"
        var parts = [
            "Current local time: \(df.string(from: timestamp)) (\(timeZoneIdentifier)).",
            "Platform: macOS (\(osDescription)).",
            "Preferred temperature unit: \(temperatureUnit.symbol).",
        ]
        if let windowContext {
            parts.append("Frontmost app: \(windowContext.promptSummary()).")
        } else if let app = activeAppName, !app.isEmpty {
            if let title = activeWindowTitle, !title.isEmpty {
                parts.append("Frontmost app: \(app) — window \"\(String(title.prefix(80)))\".")
            } else {
                parts.append("Frontmost app: \(app).")
            }
        }
        if let loc = locationSummary, !loc.isEmpty {
            parts.append("User location: \(loc).")
        }
        var out = "[Runtime Context] " + parts.joined(separator: " ")
        if let ui = preloadedUISummary, !ui.isEmpty {
            out += "\n[Active Window UI Elements]\n" + ui
        }
        return out
    }
}
