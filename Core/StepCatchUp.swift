import Foundation

/// Notices that the user is already past the end of the step the engine is on. The engine moves on only at a sharp fix near a
/// step's end, so a corner cut through a lot, or passed on poor fixes, would leave the card on a turn already made while every
/// later fix sits on the route.
public struct StepCatchUp: Equatable, Sendable {
    /// Metres past a step's end before it counts as passed.
    static let pastMeters = 30.0
    private var behind = 0
    public init() {}

    /// Whether to move the engine on by one step. `ends` is where each travelled step ends, in metres along the route; `step` is the engine's
    /// current one; `along` and `off` place the fix on the route; `turn` is the angle between its course and the route there; without one it says
    /// nothing, since a route that doubles back passes the same place twice.
    /// It takes two fixes in a row, then one step per fix until it has caught up (the engine takes one at a time), and never moves on
    /// to the arrival, which only reaching the destination does.
    public mutating func shouldAdvance(ends: [Double], step: Int, along: Double, off: Double, accuracy: Double, turn: Double?) -> Bool {
        guard step >= 0, step < ends.count - 1, off <= RerouteGate.reachedMeters, accuracy >= 0, accuracy <= RerouteGate.worstAccuracy, let turn, turn <= 45,
              along > ends[step] + Self.pastMeters else { behind = 0; return false }
        behind += 1
        return behind >= 2
    }
}
