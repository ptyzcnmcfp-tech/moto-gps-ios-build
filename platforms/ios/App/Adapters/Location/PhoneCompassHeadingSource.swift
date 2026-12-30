import CoreLocation
import Foundation

/// Raw phone heading and motion facts used by the compass telemetry link.
///
/// This source is independent from navigation guidance: the round display needs
/// a stationary/low-speed absolute heading anchor even when no route is active.
/// The calibration offset and GPS-course selection are applied by the caller.
@MainActor
final class PhoneCompassHeadingSource: NSObject {
    struct Sample: Equatable {
        var trueHeadingDeg: Double?
        var headingAccuracyDeg: Double?
        var speedMps: Double?
        var courseDeg: Double?
        var timestamp: Date

        var hasUsableHeading: Bool {
            guard let trueHeadingDeg, trueHeadingDeg.isFinite else { return false }
            if let headingAccuracyDeg, headingAccuracyDeg >= 0 {
                return true
            }
            return false
        }
    }

    var onSample: (@MainActor (Sample) -> Void)?

    private let manager = CLLocationManager()
    private var latestHeading: CLHeading?
    private var latestLocation: CLLocation?
    private var wantsUpdates = false

    override init() {
        super.init()
        manager.delegate = self
        manager.activityType = .automotiveNavigation
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.headingFilter = 1
        manager.headingOrientation = .portrait
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        #if os(iOS)
        manager.showsBackgroundLocationIndicator = true
        #endif
    }

    func start() {
        wantsUpdates = true
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            startCoreLocationUpdates()
        case .restricted, .denied:
            // Compass telemetry is optional until the rider grants location.
            // The settings sheet explains the permission requirement.
            break
        @unknown default:
            break
        }
    }

    func stop() {
        wantsUpdates = false
        manager.stopUpdatingHeading()
        manager.stopUpdatingLocation()
        latestHeading = nil
        latestLocation = nil
    }

    private func startCoreLocationUpdates() {
        if CLLocationManager.headingAvailable() {
            manager.startUpdatingHeading()
        }
        manager.startUpdatingLocation()
        emitCurrentSample()
    }

    private func emitCurrentSample() {
        guard wantsUpdates else { return }
        let heading = latestHeading
        let location = latestLocation
        let trueHeading: Double? = {
            guard let value = heading?.trueHeading, value >= 0 else { return nil }
            return value
        }()
        let speed: Double? = {
            guard let value = location?.speed, value >= 0 else { return nil }
            return value
        }()
        let course: Double? = {
            guard let value = location?.course, value >= 0 else { return nil }
            return value
        }()
        let timestamp = max(heading?.timestamp ?? .distantPast,
                            location?.timestamp ?? .distantPast)
        let sample = Sample(
            trueHeadingDeg: trueHeading,
            headingAccuracyDeg: heading?.headingAccuracy,
            speedMps: speed,
            courseDeg: course,
            timestamp: timestamp
        )
        onSample?(sample)
    }
}

extension PhoneCompassHeadingSource: @preconcurrency CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard wantsUpdates else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            startCoreLocationUpdates()
        case .restricted, .denied, .notDetermined:
            manager.stopUpdatingHeading()
            manager.stopUpdatingLocation()
        @unknown default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard newHeading.trueHeading >= 0 else { return }
        latestHeading = newHeading
        emitCurrentSample()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations
            .filter({ $0.horizontalAccuracy >= 0 && $0.timestamp.timeIntervalSinceNow >= -15 })
            .max(by: { $0.timestamp < $1.timestamp })
        else { return }
        latestLocation = location
        emitCurrentSample()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // `locationUnknown` is transient while Core Location acquires a fix;
        // heading updates can continue independently and should not be torn down.
    }
}
