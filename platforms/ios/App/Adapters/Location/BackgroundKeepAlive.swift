import CoreLocation
import UIKit

/// Keeps the App resident while the phone is locked during a ride.
///
/// iOS suspends a backgrounded App as soon as it has no background-capable work
/// in flight. The navigation frame stream is produced by in-process tasks, so a
/// suspension silently stops the round display's updates and the display times
/// out even though Core Bluetooth still holds the link. Core Location is the
/// only keep-alive this App is entitled to (`UIBackgroundModes` declares
/// `location`), and it keeps delivering while the bike is parked because
/// `pausesLocationUpdatesAutomatically` is off.
///
/// A background task assertion is taken as well: it covers the first seconds
/// after the lock, before Core Location has delivered anything, and it carries
/// the closing frames when the App is backgrounded mid-write.
@MainActor
final class BackgroundKeepAlive: NSObject {
    private let manager = CLLocationManager()
    private var assertion: UIBackgroundTaskIdentifier = .invalid
    private(set) var isRunning = false

    override init() {
        super.init()
        manager.delegate = self
        manager.activityType = .automotiveNavigation
        // Only residency matters here; navigation itself runs its own manager
        // with `kCLLocationAccuracyBestForNavigation`.
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
    }

    var authorizationStatus: CLAuthorizationStatus { manager.authorizationStatus }

    /// True when iOS will keep delivering fixes after the screen locks. With
    /// only "While Using the App" authorization the stream stops the moment the
    /// App goes to the background, which takes the process with it.
    var isEffective: Bool { manager.authorizationStatus == .authorizedAlways }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        takeAssertion()
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            manager.startUpdatingLocation()
        case .notDetermined:
            manager.requestAlwaysAuthorization()
        default:
            break
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        manager.stopUpdatingLocation()
        releaseAssertion()
    }

    private func takeAssertion() {
        guard assertion == .invalid else { return }
        assertion = UIApplication.shared.beginBackgroundTask(withName: "moto.ride.keepalive") {
            [weak self] in
            self?.releaseAssertion()
        }
    }

    private func releaseAssertion() {
        guard assertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(assertion)
        assertion = .invalid
    }
}

extension BackgroundKeepAlive: @preconcurrency CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard isRunning else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            manager.startUpdatingLocation()
        default:
            break
        }
    }
}
