import Foundation

/// Guidance keeps going in the background, but not for a parked car whose trip was never ended: after half an hour within 100 m of
/// one place it rests until the app is opened again.
public struct BackgroundRest: Sendable {
    public static let seconds = 1800.0, meters = 100.0
    private var anchor: (at: Coordinate, since: Date)?

    public init() {}

    /// Shown every fix while the app is in the background. True when it is time to stop following.
    public mutating func shouldRest(_ fix: Coordinate, at time: Date) -> Bool {
        guard let anchor, fix.distance(to: anchor.at) <= Self.meters else { anchor = (fix, time); return false }
        return time.timeIntervalSince(anchor.since) >= Self.seconds
    }
}
