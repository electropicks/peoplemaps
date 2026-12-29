import CoreLocation
@preconcurrency import FerrostarCore
@preconcurrency import FerrostarCoreFFI

/// Guidance's own location source. Ferrostar's `CoreLocationProvider` leaves iOS free to pause updates when the car stands still,
/// and in the background they would not come back, so this one never pauses. When-In-Use is enough: updates that start in the
/// foreground go on in the background, with iOS's location indicator showing.
final class GuidanceLocation: NSObject, LocationProviding, CLLocationManagerDelegate {
    weak var delegate: LocationManagingDelegate?
    private(set) var lastLocation: UserLocation?
    /// Not read here: the compass comes from `LocationPermission`.
    let lastHeading: Heading? = nil
    var authorizationStatus: CLAuthorizationStatus { manager.authorizationStatus }
    private let manager = CLLocationManager()

    init(activity: CLActivityType) {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.activityType = activity
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        lastLocation = manager.location?.userLocation
    }

    func startUpdating() { manager.startUpdatingLocation() }
    func stopUpdating() { manager.stopUpdatingLocation() }

    func locationManager(_: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        lastLocation = locations.last?.userLocation
        delegate?.locationManager(self, didUpdateLocations: locations.map(\.userLocation))
    }
    func locationManager(_: CLLocationManager, didFailWithError error: Error) { delegate?.locationManager(self, didFailWithError: error) }
}
