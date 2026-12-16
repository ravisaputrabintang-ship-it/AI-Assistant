import CoreLocation
import Foundation
import PipCore
import PipServices

/// Native macOS CoreLocation provider implementing `OSLocationProvider` with reverse geocoding
/// and a bounded async timeout so location lookups never block the assistant pipeline.
public final class CoreLocationProvider: NSObject, OSLocationProvider, CLLocationManagerDelegate, @unchecked Sendable {
    private let manager: CLLocationManager
    private let lock = NSLock()
    private var pendingContinuation: CheckedContinuation<CLLocation?, Never>?

    public override init() {
        self.manager = CLLocationManager()
        super.init()
        self.manager.desiredAccuracy = kCLLocationAccuracyKilometer
        self.manager.delegate = self
    }

    public func authorizationStatus() -> CLAuthorizationStatus {
        manager.authorizationStatus
    }

    public func requestAuthorization() {
        DispatchQueue.main.async {
            self.manager.requestWhenInUseAuthorization()
        }
    }

    public func resolveCurrentLocation(timeoutSeconds: Double = 3.0) async -> ResolvedLocation? {
        let status = manager.authorizationStatus
        guard status == .authorizedAlways || status == .authorized else {
            return nil
        }

        let location: CLLocation? = await withTaskGroup(of: CLLocation?.self) { group in
            group.addTask {
                await self.requestSingleFix()
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                self.cancelPendingFix()
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        guard let location else { return nil }
        let geocoder = CLGeocoder()
        let placemark = try? await geocoder.reverseGeocodeLocation(location).first
        let city = placemark?.locality ?? placemark?.subAdministrativeArea ?? placemark?.administrativeArea ?? "Current Location"
        let region = placemark?.administrativeArea
        let country = placemark?.country ?? ""
        let tz = placemark?.timeZone?.identifier ?? TimeZone.current.identifier
        return ResolvedLocation(
            city: city,
            region: region,
            country: country,
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            timeZone: tz,
            source: .osCoreLocation
        )
    }

    private func requestSingleFix() async -> CLLocation? {
        await withCheckedContinuation { cont in
            lock.withLock {
                pendingContinuation?.resume(returning: nil)
                pendingContinuation = cont
            }
            DispatchQueue.main.async {
                self.manager.requestLocation()
            }
        }
    }

    private func cancelPendingFix() {
        let cont: CheckedContinuation<CLLocation?, Never>? = lock.withLock {
            let c = pendingContinuation
            pendingContinuation = nil
            return c
        }
        cont?.resume(returning: nil)
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let loc = locations.last
        let cont: CheckedContinuation<CLLocation?, Never>? = lock.withLock {
            let c = pendingContinuation
            pendingContinuation = nil
            return c
        }
        cont?.resume(returning: loc)
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        PipLog.info("CoreLocation fix failed: \(error.localizedDescription)")
        cancelPendingFix()
    }
}
