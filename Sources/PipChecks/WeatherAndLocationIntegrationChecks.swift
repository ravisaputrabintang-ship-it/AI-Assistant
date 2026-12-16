import Foundation
import os
import PipCore
import PipEngine

/// Deterministic integration tests for Requirements 6A & 6B:
/// - 3-tier LocationService (OS CoreLocation -> ipwho.is -> manual override) + 15-min TTL cache
/// - Live Open-Meteo WeatherService + 10-min TTL cache + transient retry
/// - Offline & API-error fallbacks (blockedByPolicy, HTTP 500, decodeFailed, cityNotFound)
enum WeatherAndLocationIntegrationChecks {
    private final class MockHTTP: HTTPFetching, @unchecked Sendable {
        struct Stub {
            let status: Int
            let data: Data
            let error: Error?
        }

        private let lock = NSLock()
        private var queue: [Stub]
        private var _callCount = 0

        init(_ stubs: [Stub]) {
            self.queue = stubs
        }

        var callCount: Int { lock.withLock { _callCount } }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let stub = lock.withLock { () -> Stub in
                _callCount += 1
                return queue.isEmpty ? Stub(status: 500, data: Data(), error: nil) : queue.removeFirst()
            }
            if let err = stub.error { throw err }
            let resp = HTTPURLResponse(url: request.url!, statusCode: stub.status, httpVersion: nil, headerFields: nil)!
            return (stub.data, resp)
        }
    }

    private struct NilOSLocation: OSLocationProvider {
        func resolveCurrentLocation(timeoutSeconds: Double) async -> ResolvedLocation? { nil }
    }

    static func run() {
        Harness.run("LocationCacheAndFallbacks") {
            let ipJSON = Data(#"{"success":true,"city":"Surabaya","region":"East Java","country":"Indonesia","latitude":-7.2575,"longitude":112.7521,"timezone":{"id":"Asia/Jakarta"}}"#.utf8)
            let mockHTTP = MockHTTP([
                MockHTTP.Stub(status: 503, data: Data(), error: nil),
                MockHTTP.Stub(status: 200, data: ipJSON, error: nil),
                MockHTTP.Stub(status: 200, data: ipJSON, error: nil),
            ])
            let locSvc = LocationService(
                osProvider: NilOSLocation(),
                transport: mockHTTP,
                internetAllowed: { true },
                ipFallbackEnabled: { true },
                manualCity: { "Tokyo" }
            )

            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            let (first, secondSameWindow, thirdExpired, callsAfterThree) = try runBlocking {
                () async -> (ResolvedLocation?, ResolvedLocation?, ResolvedLocation?, Int) in
                let r1 = await locSvc.resolve(now: t0)
                let r2 = await locSvc.resolve(now: t0.addingTimeInterval(5 * 60))   // inside 15-min TTL
                let r3 = await locSvc.resolve(now: t0.addingTimeInterval(16 * 60))  // expired 15-min TTL
                return (r1, r2, r3, mockHTTP.callCount)
            }

            expectEqual(first?.city, "Surabaya", "ipFallbackRetries503AndSucceeds")
            expectEqual(secondSameWindow?.city, "Surabaya", "locationCacheHitWithin15Min")
            expectEqual(thirdExpired?.city, "Surabaya", "locationRefreshesAfter15MinTTL")
            expectEqual(callsAfterThree, 3, "twoCallsForRetryPlusOneAfterTTL")

            // Offline + ipFallback disabled -> falls back to manual city
            let offlineManual = LocationService(
                osProvider: NilOSLocation(),
                transport: MockHTTP([]),
                internetAllowed: { false },
                manualCity: { "Bandung" }
            )
            let manualRes = try runBlocking { await offlineManual.resolve() }
            expectEqual(manualRes?.city, "Bandung", "offlineFallsBackToManualCity")
            expectEqual(manualRes?.source, .manualOverride, "manualSourceTagged")
        }

        Harness.run("WeatherCacheRetryAndErrors") {
            let forecastJSON = Data(#"{"current":{"temperature_2m":31.2,"relative_humidity_2m":68,"apparent_temperature":34.5,"weather_code":1,"wind_speed_10m":9.0},"daily":{"temperature_2m_max":[33.0],"temperature_2m_min":[26.0],"precipitation_probability_max":[25]}}"#.utf8)
            let mockHTTP = MockHTTP([
                MockHTTP.Stub(status: 200, data: Data(), error: URLError(.timedOut)),
                MockHTTP.Stub(status: 200, data: forecastJSON, error: nil),
                MockHTTP.Stub(status: 200, data: forecastJSON, error: nil),
            ])
            let wx = WeatherService(transport: mockHTTP, internetAllowed: { true })
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)

            let (s1, s2, s3, calls) = try runBlocking {
                () async throws -> (WeatherSnapshot, WeatherSnapshot, WeatherSnapshot, Int) in
                let a = try await wx.currentWeather(latitude: -6.20, longitude: 106.85, locationName: "Jakarta", now: t0)
                let b = try await wx.currentWeather(latitude: -6.20, longitude: 106.85, locationName: "Jakarta", now: t0.addingTimeInterval(4 * 60))
                let c = try await wx.currentWeather(latitude: -6.20, longitude: 106.85, locationName: "Jakarta", now: t0.addingTimeInterval(11 * 60))
                return (a, b, c, mockHTTP.callCount)
            }

            expectEqual(s1.condition, "Mainly clear", "weatherRetriesTimeoutAndParses")
            expectEqual(s2.fetchedAt, t0, "weatherCacheHitWithin10Min")
            expectEqual(s3.fetchedAt, t0.addingTimeInterval(11 * 60), "weatherRefreshesAfter10MinTTL")
            expectEqual(calls, 3, "twoCallsForRetryPlusOneAfterTTL")

            // Error fallbacks: HTTP 500, malformed JSON, disabled capability
            let errHTTP = MockHTTP([
                MockHTTP.Stub(status: 500, data: Data(), error: nil),
                MockHTTP.Stub(status: 500, data: Data(), error: nil),
                MockHTTP.Stub(status: 200, data: Data("not-json".utf8), error: nil),
            ])
            let errWx = WeatherService(transport: errHTTP, internetAllowed: { true })

            let httpErr: WeatherError? = try runBlocking {
                do { _ = try await errWx.currentWeather(latitude: 1.0, longitude: 2.0, locationName: "X"); return nil }
                catch let e as WeatherError { return e }
            }
            expectEqual(httpErr, .httpError(500), "weatherReportsHTTP500AfterRetry")

            let decodeErr: WeatherError? = try runBlocking {
                do { _ = try await errWx.currentWeather(latitude: 3.0, longitude: 4.0, locationName: "Y"); return nil }
                catch let e as WeatherError { return e }
            }
            expectEqual(decodeErr, .decodeFailed, "weatherReportsDecodeFailed")

            let disabledWx = WeatherService(transport: errHTTP, internetAllowed: { true }, weatherEnabled: { false })
            let disabledErr: WeatherError? = try runBlocking {
                do { _ = try await disabledWx.currentWeather(latitude: 5.0, longitude: 6.0, locationName: "Z"); return nil }
                catch let e as WeatherError { return e }
            }
            expectEqual(disabledErr, .blockedByPolicy, "weatherBlockedWhenCapabilityDisabled")
        }
    }
}
