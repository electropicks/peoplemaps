import Foundation

/// Decides, fix by fix, when guidance should work out a new route. Plain Swift, engine-independent.
///
/// A new route takes a fraction of a second on the device, so the gate leans towards rerouting: being told to turn
/// back towards a route already left costs far more than replacing a route that was still fine. It reads every raw
/// fix (never one snapped to the route) and knows three things a single distance cannot say: the fix's own error
/// radius, which way the user is travelling against which way the route runs, and whether the user has been on the
/// route at all yet (its first coordinate is a snapped node some way from where they stand).
public struct RerouteGate: Sendable {
    public struct Fix: Sendable {
        public let coordinate: Coordinate
        /// Straight distance from the fix to the stretch of route being followed, in metres.
        public let metersOffRoute: Double
        /// Which way the route runs at its nearest point, in degrees from north; nil when unknown.
        public let routeBearing: Double?
        /// Reported horizontal accuracy, in metres: the radius the true position is inside about two times in three.
        public let accuracy: Double
        /// Metres per second, when the fix carries one.
        public let speed: Double?
        /// Direction of travel in degrees from north, when the fix carries one.
        public let course: Double?
        public let time: Date
        public init(coordinate: Coordinate, metersOffRoute: Double, routeBearing: Double? = nil, accuracy: Double, speed: Double?,
                    course: Double? = nil, time: Date) {
            self.coordinate = coordinate; self.metersOffRoute = metersOffRoute; self.routeBearing = routeBearing
            self.accuracy = accuracy; self.speed = speed; self.course = course; self.time = time
        }
    }

    public let mode: TravelMode
    /// Metres off the route before the fix's own error is added: 30 driving (lanes, wide corners, a centre line that is
    /// not where the car is), 25 cycling and walking.
    public var baseMeters: Double
    /// Consecutive fixes over the threshold before rerouting: one wide fix is ordinary, two in a row are not.
    public var fixesBeforeReroute = 2
    /// Least time between a route being installed and the next reroute starting, once the user has been on it:
    /// long enough for the new route's first instruction to be shown.
    public var minimumInterval: TimeInterval = 5
    /// The same before the user has reached the route (a car park, a building): longer, since every route from there
    /// starts with the same instruction.
    public var approachInterval: TimeInterval = 12
    /// A fix with a worse error radius than this says nothing either way.
    public static let worstAccuracy = 50.0
    /// Metres from the route's line under which the user counts as on it. The map's leader line uses the same rule.
    public static let reachedMeters = 25.0
    /// Travelling this far off the route's direction, while off its line, is a turn the route did not take.
    static let wrongWayDegrees = 60.0
    /// Metres travelled without getting any closer to a route not yet reached before it is replaced.
    static let approachPatience = 40.0

    private var installed: Date?
    private var reached = false
    private var offRun = 0, courseRun = 0, awayRun = 0
    private var closest = Double.infinity
    private var startGap: Double?
    private var notCloser = 0.0
    private var last: (coordinate: Coordinate, off: Double)?

    public init(mode: TravelMode) {
        self.mode = mode
        baseMeters = mode == .drive ? 30 : 25
    }

    /// Metres a fix must be off the route to count: the base plus the fix's own error radius.
    public func threshold(accuracy: Double) -> Double { baseMeters + max(0, accuracy) }

    /// A route was handed to the engine: at the start, or the result of a reroute. `startGap` is how far the route's
    /// first coordinate was from where it was asked for, when known. `onRoute`: it begins on the street being travelled, where the user is.
    public mutating func routeInstalled(at time: Date, startGap: Double? = nil, onRoute: Bool = false) {
        installed = time; self.startGap = startGap
        reached = onRoute; offRun = 0; courseRun = 0; awayRun = 0; closest = .infinity; notCloser = 0; last = nil
    }

    /// A reroute found no route: wait an interval before asking again.
    public mutating func rerouteFailed(at time: Date) { installed = time; offRun = 0; courseRun = 0; awayRun = 0; notCloser = 0 }

    /// Whether a fix is evidence of being on the route: a fix with a usable error radius, within `reachedMeters`.
    public static func isOnRoute(distanceToRoute: Double, accuracy: Double) -> Bool {
        accuracy >= 0 && accuracy <= reachedMeters && distanceToRoute <= reachedMeters
    }

    /// Whether the user has reached the route since it was installed.
    public var hasReachedRoute: Bool { reached }

    /// Whether this fix is clearly off the route: the map then shows the fix itself, not a point snapped to the line.
    public func isOff(_ fix: Fix) -> Bool {
        fix.accuracy >= 0 && fix.accuracy <= Self.worstAccuracy && fix.metersOffRoute > threshold(accuracy: fix.accuracy)
    }

    /// The user is on the route: ends the approach and breaks any run of off-route fixes.
    public mutating func onRoute() { reached = true; offRun = 0; courseRun = 0; awayRun = 0; notCloser = 0 }

    /// Takes one raw fix; true when a new route should be worked out from it.
    public mutating func shouldReroute(_ fix: Fix) -> Bool {
        guard fix.accuracy >= 0, fix.accuracy <= Self.worstAccuracy else { return false }
        let off = fix.metersOffRoute
        // Jitter while standing still is not travel: a step counts when the user is moving, or without a speed when it exceeds the error.
        let step = last.map { $0.coordinate.distance(to: fix.coordinate) } ?? 0
        let moving = fix.speed.map { $0 >= (mode == .walk ? 0.5 : 2) } ?? (step > fix.accuracy)
        let before = last?.off
        last = (fix.coordinate, off)
        // A turn the route did not take shows in the direction of travel well before the distance grows: on a sharp fix,
        // 15 m past a corner and still going straight is already telling. Not for walking, where the course is too noisy to read.
        var turnedAway = false
        if reached, mode != .walk, let course = fix.course, let bearing = fix.routeBearing, (fix.speed ?? 0) >= 3 {
            turnedAway = off > 10 + fix.accuracy && Self.angle(course, bearing) > Self.wrongWayDegrees
        }
        courseRun = turnedAway ? courseRun + 1 : 0
        if !turnedAway, Self.isOnRoute(distanceToRoute: off, accuracy: fix.accuracy) { onRoute(); return false }
        let threshold = threshold(accuracy: fix.accuracy)
        var wanted = false
        if reached {
            offRun = off > threshold ? offRun + 1 : 0
            // Several thresholds out on a sharp fix is not noise: the first such fix is enough (back from the background, say).
            wanted = offRun >= fixesBeforeReroute || courseRun >= fixesBeforeReroute || (off > 3 * threshold && fix.accuracy <= Self.reachedMeters)
        } else {
            // Heading for a route that starts at a snapped node is not leaving it. Replace it once the user is moving
            // and not getting closer, or is farther out than the route's start ever was.
            if off < closest - 1 { closest = off; awayRun = 0; notCloser = 0 }
            else if moving {
                notCloser += step
                if let before, off > before + 1 { awayRun += 1 }
            }
            let gap = startGap ?? closest
            offRun = off > gap + threshold ? offRun + 1 : 0
            wanted = off > threshold && ((moving && (awayRun >= 3 || notCloser >= Self.approachPatience)) || offRun >= fixesBeforeReroute)
        }
        guard wanted else { return false }
        if let installed, fix.time.timeIntervalSince(installed) < (reached ? minimumInterval : approachInterval) { return false }
        return true
    }

    /// The smaller angle between two directions, in degrees.
    public static func angle(_ a: Double, _ b: Double) -> Double {
        let d = abs(a - b).truncatingRemainder(dividingBy: 360)
        return d > 180 ? 360 - d : d
    }
}
