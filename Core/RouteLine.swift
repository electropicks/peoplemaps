import Foundation

/// Measuring and cutting a route line, for drawing the part already driven apart from the part ahead.
public enum RouteLine {
    /// Metres along the line, summing straight legs between its coordinates.
    public static func length(_ line: [Coordinate]) -> Double {
        guard line.count > 1 else { return 0 }
        var total = 0.0
        for i in 1..<line.count { total += line[i - 1].distance(to: line[i]) }
        return total
    }

    /// The way the line sets off, in degrees from north, over its first 15 m: the first vertices can be a metre apart and point anywhere.
    public static func startBearing(_ line: [Coordinate]) -> Double? {
        guard let start = line.first, let end = split(line, atMeters: 15).passed.last ?? line.last, start != end else { return nil }
        return NavigationBuilder.bearing(start, end)
    }

    /// Cuts the line `meters` from its start. Both halves share the cut point, so drawn together they leave no gap.
    /// Before the start `passed` is empty and `ahead` the whole line; at or past the end `ahead` is empty and `passed` the whole line.
    /// A degenerate line (fewer than two coordinates) is all ahead.
    public static func split(_ line: [Coordinate], atMeters meters: Double) -> (passed: [Coordinate], ahead: [Coordinate]) {
        guard line.count > 1, meters.isFinite else { return ([], line) }
        if meters <= 0 { return ([], line) }
        var travelled = 0.0
        for i in 1..<line.count {
            let leg = line[i - 1].distance(to: line[i])
            if travelled + leg >= meters {
                // A cut within a centimetre of a coordinate lands on it, so no repeated point is drawn.
                if leg - (meters - travelled) < 0.01 { return (Array(line[...i]), Array(line[i...]).count > 1 ? Array(line[i...]) : []) }
                let t = leg > 0 ? (meters - travelled) / leg : 0
                let cut = Coordinate(lat: line[i - 1].lat + (line[i].lat - line[i - 1].lat) * t,
                                     lon: line[i - 1].lon + (line[i].lon - line[i - 1].lon) * t)
                return (Array(line[..<i]) + [cut], [cut] + Array(line[i...]))
            }
            travelled += leg
        }
        return (line, [])
    }

    /// Compass bearing from `a` to `b`, in degrees from north.
    public static func bearing(_ a: Coordinate, _ b: Coordinate) -> Double {
        let x = (b.lon - a.lon) * cos((a.lat + b.lat) * .pi / 360), y = b.lat - a.lat
        return (atan2(x, y) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    /// The nearest point of the stretch of line between `fromMeters` and `toMeters` along it: how far away it is, which
    /// way the line runs there, and how far along. At a corner the leg leaving it wins, since that is the way the route goes
    /// next. Nil for a line of fewer than two coordinates or a stretch that holds none of it.
    public static func nearest(_ line: [Coordinate], to point: Coordinate, fromMeters: Double = 0, toMeters: Double = .infinity)
        -> (meters: Double, bearing: Double, along: Double)? {
        guard line.count > 1 else { return nil }
        var best: (meters: Double, bearing: Double, along: Double)?
        var start = 0.0
        for i in 1..<line.count {
            let a = line[i - 1], b = line[i], leg = a.distance(to: b)
            defer { start += leg }
            guard leg > 0, start + leg >= fromMeters else { continue }
            if start > toMeters { break }
            let d = point.distance(toSegment: a, b)
            if best == nil || d <= best!.meters + 0.5 {
                // How far along the leg the nearest point is, from the two end distances.
                let da = point.distance(to: a), t = min(1, max(0, da * da - d * d).squareRoot() / leg)
                best = (min(d, best?.meters ?? d), bearing(a, b), start + t * leg)
            }
        }
        return best
    }
}
