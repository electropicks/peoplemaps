import Foundation

/// How far a reroute carries straight on before it may ask for a turn. Plain Swift, kept for one trip.
///
/// The best route from a moving car often turns at the very next corner. That is too late to hear and act on, and when the
/// driver has just gone past a turn because they mean to stay on this street, the next corner is the same unwanted turn again:
/// a recorded drive along one street got six reroutes in a row, each asking for the next block. So the first turn stays a few
/// seconds away, and every turn passed up in a row doubles the distance.
public struct CarryOn: Equatable, Sendable {
    /// Time to hear an instruction, find the corner and slow for it.
    static let reactionSeconds = 8.0
    static let minimumMeters = 80.0
    static let maximumMeters = 1_500.0
    /// Metres either side of a route's first turn within which leaving the route counts as passing up that turn.
    static let passedMeters = 80.0

    /// First turns passed up in a row.
    public private(set) var passedUp = 0
    public init() {}

    /// Metres to carry on for the reroute starting now. `travelled` is how far along the route being replaced the user got and
    /// `firstTurn` where its first turn was; leaving it well before that turn, or without having `reached` it, passes nothing up.
    /// Never more than a quarter of the way left, so a close destination is not driven past.
    public mutating func meters(speed: Double, travelled: Double, firstTurn: Double, reached: Bool = true, toDestination: Double) -> Double {
        passedUp = reached && abs(travelled - firstTurn) <= Self.passedMeters ? passedUp + 1 : 0
        let base = max(Self.minimumMeters, speed * Self.reactionSeconds)
        return min(base * pow(2, Double(min(passedUp, 6))), Self.maximumMeters, toDestination / 4)
    }
}
