import Foundation
import PipCore

/// Minimal `Sendable` HTTP transport protocol so `WeatherService` and `LocationService` can be tested
/// deterministically without live network calls.
public protocol HTTPFetching: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: HTTPFetching {}

public enum WeatherError: Error, Equatable, Sendable, CustomStringConvertible {
    case blockedByPolicy
    case cityNotFound(String)
    case httpError(Int)
    case decodeFailed
    case locationUnavailable

    public var description: String {
        switch self {
        case .blockedByPolicy: "Weather lookup is disabled or Allow Internet is off."
        case .cityNotFound(let c): "Could not find a location named \"\(c)\"."
        case .httpError(let code): "Weather service returned HTTP \(code)."
        case .decodeFailed: "Could not parse weather forecast data."
        case .locationUnavailable: "Location is unavailable; enable Location Services or specify a city."
        }
    }
}

/// Real-time weather & city geocoding via Open-Meteo (free, keyless, global HTTPS API).
public actor WeatherService {
    public static let cacheTTL: TimeInterval = 10 * 60

    private let transport: any HTTPFetching
    private let internetAllowed: @Sendable () -> Bool
    private let weatherEnabled: @Sendable () -> Bool
    private var cache: [String: WeatherSnapshot] = [:]

    public init(session: URLSession = .shared,
                transport: (any HTTPFetching)? = nil,
                internetAllowed: @escaping @Sendable () -> Bool,
                weatherEnabled: @escaping @Sendable () -> Bool = { true }) {
        self.transport = transport ?? session
        self.internetAllowed = internetAllowed
        self.weatherEnabled = weatherEnabled
    }

    private func allowedCapabilities() -> Set<NetworkCapability> {
        weatherEnabled() ? [.weather] : []
    }

    /// Geocodes a city name to coordinates via Open-Meteo Geocoding API.
    public func geocode(city: String) async throws -> ResolvedLocation {
        let trimmed = city.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://\(NetworkPolicy.openMeteoGeocodingHost)/v1/search?name=\(encoded)&count=1&language=en&format=json") else {
            throw WeatherError.cityNotFound(city)
        }
        guard NetworkPolicy.isAllowed(url, internetAllowed: internetAllowed(), enabledCapabilities: allowedCapabilities()) else {
            throw WeatherError.blockedByPolicy
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        let (data, status) = try await fetchWithRetry(req)
        guard status == 200 else { throw WeatherError.httpError(status) }

        struct GeoResp: Decodable {
            struct Item: Decodable {
                let name: String
                let admin1: String?
                let country: String?
                let latitude: Double
                let longitude: Double
                let timezone: String?
            }
            let results: [Item]?
        }
        guard let parsed = try? JSONDecoder().decode(GeoResp.self, from: data),
              let first = parsed.results?.first else {
            throw WeatherError.cityNotFound(trimmed)
        }
        return ResolvedLocation(
            city: first.name,
            region: first.admin1,
            country: first.country ?? "",
            latitude: first.latitude,
            longitude: first.longitude,
            timeZone: first.timezone ?? TimeZone.current.identifier,
            source: .manualOverride
        )
    }

    /// Fetches live current conditions + today's high/low/rain chance for the given coordinates.
    public func currentWeather(latitude: Double, longitude: Double, locationName: String,
                               now: Date = Date()) async throws -> WeatherSnapshot {
        let key = String(format: "%.2f,%.2f", latitude, longitude)
        if let cached = cache[key], now.timeIntervalSince(cached.fetchedAt) < Self.cacheTTL {
            return cached
        }
        let urlStr = "https://\(NetworkPolicy.openMeteoHost)/v1/forecast"
            + "?latitude=\(latitude)&longitude=\(longitude)"
            + "&current=temperature_2m,relative_humidity_2m,apparent_temperature,weather_code,wind_speed_10m"
            + "&daily=temperature_2m_max,temperature_2m_min,precipitation_probability_max"
            + "&timezone=auto&forecast_days=1"
        guard let url = URL(string: urlStr),
              NetworkPolicy.isAllowed(url, internetAllowed: internetAllowed(), enabledCapabilities: allowedCapabilities()) else {
            throw WeatherError.blockedByPolicy
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        let (data, status) = try await fetchWithRetry(req)
        guard status == 200 else { throw WeatherError.httpError(status) }

        let snap = try Self.parseForecast(data, locationName: locationName, now: now)
        cache[key] = snap
        return snap
    }

    /// Executes an HTTP request with 1 bounded retry on transient network errors or HTTP 429/5xx responses.
    private func fetchWithRetry(_ req: URLRequest) async throws -> (Data, Int) {
        for attempt in 0..<2 {
            do {
                let (data, resp) = try await transport.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 || (status != 429 && status < 500) || attempt == 1 {
                    return (data, status)
                }
            } catch {
                if attempt == 1 { throw error }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return (Data(), 0)
    }

    /// Convenience: resolves either an explicit city or a `ResolvedLocation` into a live `WeatherSnapshot`.
    public func weather(forCity city: String?, fallbackLocation: ResolvedLocation?) async throws -> WeatherSnapshot {
        if let city, !city.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let geo = try await geocode(city: city)
            return try await currentWeather(latitude: geo.latitude, longitude: geo.longitude, locationName: geo.displayName)
        }
        guard let loc = fallbackLocation else { throw WeatherError.locationUnavailable }
        return try await currentWeather(latitude: loc.latitude, longitude: loc.longitude, locationName: loc.displayName)
    }

    /// Pure forecast decoder (exposed for unit tests in `PipChecks`).
    public static func parseForecast(_ data: Data, locationName: String, now: Date = Date()) throws -> WeatherSnapshot {
        struct Resp: Decodable {
            struct Current: Decodable {
                let temperature_2m: Double
                let relative_humidity_2m: Int?
                let apparent_temperature: Double?
                let weather_code: Int?
                let wind_speed_10m: Double?
            }
            struct Daily: Decodable {
                let temperature_2m_max: [Double]?
                let temperature_2m_min: [Double]?
                let precipitation_probability_max: [Int]?
            }
            let current: Current
            let daily: Daily?
        }
        guard let r = try? JSONDecoder().decode(Resp.self, from: data) else {
            throw WeatherError.decodeFailed
        }
        let code = r.current.weather_code ?? 0
        return WeatherSnapshot(
            locationName: locationName,
            temperatureC: r.current.temperature_2m,
            feelsLikeC: r.current.apparent_temperature ?? r.current.temperature_2m,
            humidityPercent: r.current.relative_humidity_2m ?? 0,
            windKmh: r.current.wind_speed_10m ?? 0,
            weatherCode: code,
            condition: WeatherSnapshot.describeWMOCode(code),
            highC: r.daily?.temperature_2m_max?.first,
            lowC: r.daily?.temperature_2m_min?.first,
            precipitationProbPercent: r.daily?.precipitation_probability_max?.first,
            fetchedAt: now
        )
    }
}
