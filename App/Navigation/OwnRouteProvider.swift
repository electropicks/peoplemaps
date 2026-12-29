import Foundation
import PeoplemapsCore
@preconcurrency import FerrostarCore
@preconcurrency import FerrostarCoreFFI

/// Ferrostar's route source for the first route AND every reroute: our own `NativeRouter`, offline.
/// A reroute keeps the destination, mode, extra-time budget, Calmer means settings and the user's calmer/fastest choice.
final class OwnRouteProvider: CustomRouteProvider, @unchecked Sendable {
    let router: any RouteComputing
    let destination: Place
    let mode: TravelMode
    let extraMinutes: Int
    let preferences: RoutePreferences
    let preferCalmer: Bool
    /// Called with every route handed to Ferrostar, so the UI can read the plan behind it.
    private let onRoute: @Sendable (AdaptedRoute) -> Void
    /// Whether the detailed log is on: only then is the route kept in full for it.
    private let recordRoutes: Bool

    init(router: any RouteComputing, destination: Place, mode: TravelMode, extraMinutes: Int, preferences: RoutePreferences, preferCalmer: Bool, recordRoutes: Bool = false, onRoute: @escaping @Sendable (AdaptedRoute) -> Void) {
        self.recordRoutes = recordRoutes
        self.router = router; self.destination = destination; self.mode = mode
        self.extraMinutes = extraMinutes; self.preferences = preferences; self.preferCalmer = preferCalmer; self.onRoute = onRoute
    }

    func getRoutes(userLocation: UserLocation, waypoints: [Waypoint]) async throws -> [FerrostarCoreFFI.Route] {
        let adapted = try await adapted(from: userLocation)
        onRoute(adapted)
        return [adapted.route]
    }

    /// Slowest speed at which a fix's course says which way the street is being travelled.
    static let headingSpeed = 3.0

    /// A route from a fix to the destination. A fix on the move carries its course, so the route continues the way the person is going.
    /// `carryOnMeters` keeps its first turn at least that far ahead.
    func adapted(from userLocation: UserLocation, carryOnMeters: Double = 0) async throws -> AdaptedRoute {
        let here = Place(id: "current-location", name: "Current location", lat: userLocation.coordinates.lat, lon: userLocation.coordinates.lng, category: "gps")
        let heading = (userLocation.speed?.value ?? 0) >= Self.headingSpeed ? userLocation.courseOverGround.map { Double($0.degrees) } : nil
        // Throws `RoutingError.noConnection` when no street is within 400 m, so the old route stays.
        let comparison = try await router.compare(RouteRequest(origin: here, destination: destination, mode: mode, extraMinutes: extraMinutes, preferences: preferences, heading: heading, carryOnMeters: carryOnMeters))
        let chosen = (preferCalmer ? comparison.calmer : nil) ?? comparison.fastest
        let whole = chosen.navigationPlan(mode: mode)
        // On the move the route begins with the edge being travelled: cut it at the fix, so spoken distances count from here.
        let plan = heading.map { whole.starting(at: here.coordinate, heading: $0, edgeMeters: chosen.edgeMeters.first ?? 0) } ?? whole
        var adapted = try FerrostarAdapter.convert(plan, destination: destination)
        adapted.startsHere = plan.meters < whole.meters
        adapted.startGap = comparison.originSnapMeters
        if recordRoutes {
            let calm = CalmScore(stress: chosen.metrics.stress, tripSeconds: comparison.fastest.metrics.seconds, mode: mode)
            adapted.record = DriveLog.RouteRecord(label: chosen.id == comparison.calmer?.id ? "calmer" : "fastest", route: chosen, plan: adapted.plan, calm: calm)
        }
        return adapted
    }
}
