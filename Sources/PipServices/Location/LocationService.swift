import Foundation
import PipCore

/// Platform-provided native geolocation hook (implemented via CoreLocation on macOS/iOS, WinRT on Windows).
public protocol OSLocationProvider: Sendable {
    func resolveCurrentLocation(timeoutSeconds: Double) async -> ResolvedLocation?
}

/// Three-tier real-time location service:
/// 1. OS native geolocation (`OSLocationProvider`, e.g., CoreLocation)
/// 2. Keyless HTTPS IP geolocation fallback (`https://ipwho.is/`) when internet + IP capability enabled
/// 3. User-configured manual city override (geocoded via Open-Meteo when online)
public actor LocationService {
    public static let cacheTTL: TimeInterval = 15 * 60

    private let osProvider: (any OSLocationProvider)?
    private let weatherService: WeatherService?
    private let transport: any HTTPFetching
    private let internetAllowed: @Sendable () -> Bool
    private let ipFallbackEnabled: @Sendable () -> Bool
    private let manualCity: @Sendable () -> String
    private var cached: ResolvedLocation?

    public init(osProvider: (any OSLocationProvider)? = nil,
                weatherService: WeatherService? = nil,
                session: URLSession = .shared,
                transport: (any HTTPFetching)? = nil,
                internetAllowed: @escaping @Sendable () -> Bool,
                ipFallbackEnabled: @escaping @Sendable () -> Bool = { true },
                manualCity: @escaping @Sendable () -> String = { "" }) {
        self.osProvider = osProvider
        self.weatherService = weatherService
        self.transport = transport ?? session
        self.internetAllowed = internetAllowed
        self.ipFallbackEnabled = ipFallbackEnabled
        self.manualCity = manualCity
    }

    /// Returns cached location immediately if fresh (0 ms), for injecting into `ContextEnvelope`.
    public func cachedLocation(now: Date = Date()) -> ResolvedLocation? {
        guard let cached, now.timeIntervalSince(cached.resolvedAt) < Self.cacheTTL else { return nil }
        return cached
    }

    public func clearCache() {
        cached = nil
    }

    /// Resolves live location across the 3-tier chain and updates the TTL cache.
    public func resolve(forceRefresh: Bool = false, now: Date = Date()) async -> ResolvedLocation? {
        if !forceRefresh, let fresh = cachedLocation(now: now) {
            return fresh
        }

        // Tier 1: Native OS geolocation
        if let osProvider, let osLoc = await osProvider.resolveCurrentLocation(timeoutSeconds: 3.0) {
            cached = osLoc
            PipLog.info("location resolved via OS (\(osLoc.city), \(osLoc.country))")
            return osLoc
        }

        // Tier 2: Keyless HTTPS IP geolocation fallback
        if let ipLoc = await fetchIPLocation(now: now) {
            cached = ipLoc
            PipLog.info("location resolved via IP fallback (\(ipLoc.city), \(ipLoc.country))")
            return ipLoc
        }

        // Tier 3: Manual city override
        let city = manualCity().trimmingCharacters(in: .whitespacesAndNewlines)
        if !city.isEmpty {
            if let weatherService, let geocoded = try? await weatherService.geocode(city: city) {
                cached = geocoded
                return geocoded
            }
            let manual = ResolvedLocation(
                city: city,
                region: nil,
                country: "",
                latitude: 0,
                longitude: 0,
                timeZone: TimeZone.current.identifier,
                source: .manualOverride,
                resolvedAt: now
            )
            cached = manual
            return manual
        }
        return nil
    }

    private func fetchIPLocation(now: Date) async -> ResolvedLocation? {
        guard ipFallbackEnabled(),
              let url = URL(string: "https://\(NetworkPolicy.ipGeoHost)/"),
              NetworkPolicy.isAllowed(url, internetAllowed: internetAllowed(), enabledCapabilities: [.ipGeolocation]) else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        for attempt in 0..<2 {
            if let (data, resp) = try? await transport.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let parsed = Self.parseIPWhoIs(data, now: now) {
                return parsed
            }
            if attempt == 0 {
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        return nil
    }

    /// Pure parser for `ipwho.is` JSON response (exposed for `PipChecks`).
    public static func parseIPWhoIs(_ data: Data, now: Date = Date()) -> ResolvedLocation? {
        struct IPResp: Decodable {
            struct TZ: Decodable { let id: String? }
            let success: Bool?
            let city: String?
            let region: String?
            let country: String?
            let latitude: Double?
            let longitude: Double?
            let timezone: TZ?
        }
        guard let r = try? JSONDecoder().decode(IPResp.self, from: data),
              r.success != false,
              let city = r.city, !city.isEmpty,
              let lat = r.latitude, let lon = r.longitude else {
            return nil
        }
        return ResolvedLocation(
            city: city,
            region: r.region,
            country: r.country ?? "",
            latitude: lat,
            longitude: lon,
            timeZone: r.timezone?.id ?? TimeZone.current.identifier,
            source: .ipFallback,
            resolvedAt: now
        )
    }
}
