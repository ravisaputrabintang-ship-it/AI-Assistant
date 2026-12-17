import Foundation

/// Capabilities that may contact external HTTPS hosts when Allow Internet is turned on.
/// Every external host requires both `internetAllowed == true` and its capability enabled.
public enum NetworkCapability: String, CaseIterable, Hashable, Sendable {
    /// Google Gemini API (LLM, Function Calling, Grounding, Neural TTS).
    case gemini
    /// Open-Meteo live weather & geocoding API (free, keyless).
    case weather
    /// Keyless IP geolocation fallback when OS location services are unavailable.
    case ipGeolocation
    /// Opt-in encrypted remote companion relay (LAN mDNS stays local without this).
    case companionRelay

    public var displayName: String {
        switch self {
        case .gemini: "Google Gemini AI & Neural TTS"
        case .weather: "Live Weather (Open-Meteo)"
        case .ipGeolocation: "IP Geolocation Fallback (ipwho.is)"
        case .companionRelay: "Mobile Companion Relay"
        }
    }

    public var allowedHosts: Set<String> {
        switch self {
        case .gemini: [NetworkPolicy.geminiHost]
        case .weather: [NetworkPolicy.openMeteoHost, NetworkPolicy.openMeteoGeocodingHost]
        case .ipGeolocation: [NetworkPolicy.ipGeoHost]
        case .companionRelay: []
        }
    }
}

/// Which hosts Pip may talk to. Every HTTP request is checked here before it is sent.
/// Localhost is always allowed. External HTTPS hosts require `internetAllowed == true`
/// AND the corresponding `NetworkCapability` enabled.
public enum NetworkPolicy {
    public static let geminiHost = "generativelanguage.googleapis.com"
    public static let openMeteoHost = "api.open-meteo.com"
    public static let openMeteoGeocodingHost = "geocoding-api.open-meteo.com"
    public static let ipGeoHost = "ipwho.is"

    /// Default capability check (backward compatible: checks `.gemini` only).
    public static func isAllowed(_ url: URL, internetAllowed: Bool) -> Bool {
        isAllowed(url, internetAllowed: internetAllowed, enabledCapabilities: [.gemini])
    }

    /// Full capability-scoped allowlist check.
    public static func isAllowed(_ url: URL, internetAllowed: Bool,
                                 enabledCapabilities: Set<NetworkCapability>) -> Bool {
        guard let host = url.host(percentEncoded: false)?.lowercased() else { return false }
        if url.scheme?.lowercased() == "http", ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) {
            return true
        }
        guard internetAllowed, url.scheme?.lowercased() == "https" else { return false }
        for capability in enabledCapabilities {
            if capability.allowedHosts.contains(host) { return true }
        }
        return false
    }

    /// Human-readable summary of currently permitted external hosts for the Control Center Privacy view.
    public static func permittedExternalHosts(internetAllowed: Bool,
                                              enabledCapabilities: Set<NetworkCapability>) -> [String] {
        guard internetAllowed else { return [] }
        var hosts: Set<String> = []
        for cap in enabledCapabilities {
            hosts.formUnion(cap.allowedHosts)
        }
        return hosts.sorted()
    }
}

/// Pip talks to nothing but this Mac unless Allow Internet is on. Kept for local-only callers.
public enum LocalOnly {
    public static func isAllowed(_ url: URL) -> Bool {
        NetworkPolicy.isAllowed(url, internetAllowed: false, enabledCapabilities: [])
    }
}
