import Foundation

// Turning sent trip logs into observations (the first measuring step of the learning pipeline, Docs/LEARNING.md). A trip is
// matched to its own route once (`MatchedTrip`), then each `Extractor` reads that and returns rows. Nothing here changes an
// estimate or a route: it only measures. It runs on the owner's Mac (`peoplemaps-learn`) and builds wherever Core does.

/// The rules for what counts, in one place (`Learn/criteria.json`). Every row records the version it was made under.
public struct Criteria: Codable, Equatable, Sendable {
    public var version = 1
    /// A fix less certain than this many metres is ignored.
    public var maxAccuracyMeters = 50.0
    /// A longer gap between fixes (background, a tunnel) breaks a traversal and is not counted as standing.
    public var maxGapSeconds = 30.0
    /// Under this many m/s a fix counts as stopped.
    public var stopSpeed = 0.5
    /// A fix further than this from the route is not on it.
    public var matchLimitMeters = 60.0
    public var minStopSeconds = 20.0
    /// A stop this long is an errand, not traffic, and its trip's whole-trip time is not used.
    public var errandStopSeconds = 300.0
    public var minTripSeconds = 180.0
    /// The share of a trip's fixes that must lie on its route for its whole-trip time to be used.
    public var minMatchedShare = 0.8
    /// How many rows a group needs before the report prints a figure for it.
    public var minSamples = 20

    public init() {}
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        let d = Criteria()
        version = read(.version, d.version); maxAccuracyMeters = read(.maxAccuracyMeters, d.maxAccuracyMeters)
        maxGapSeconds = read(.maxGapSeconds, d.maxGapSeconds); stopSpeed = read(.stopSpeed, d.stopSpeed)
        matchLimitMeters = read(.matchLimitMeters, d.matchLimitMeters); minStopSeconds = read(.minStopSeconds, d.minStopSeconds)
        errandStopSeconds = read(.errandStopSeconds, d.errandStopSeconds); minTripSeconds = read(.minTripSeconds, d.minTripSeconds)
        minMatchedShare = read(.minMatchedShare, d.minMatchedShare); minSamples = read(.minSamples, d.minSamples)
    }
}

/// One row an extractor found in one trip.
public struct LearnRow: Equatable, Sendable {
    public var extractor: String
    public var version: Int
    public var t: Double
    public var values: [String: DriveLog.Value]
}

/// One kind of signal read out of a trip. To add a signal, add a type and list it in `Extractors.all`; to change one, bump
/// its `version` and the store recomputes its rows from the raw trips.
public protocol Extractor: Sendable {
    var name: String { get }
    var version: Int { get }
    func rows(from trip: MatchedTrip, criteria: Criteria) -> [[String: DriveLog.Value]]
}

extension Extractor {
    public func observations(from trip: MatchedTrip, criteria: Criteria) -> [LearnRow] {
        rows(from: trip, criteria: criteria).map { row in
            var row = row
            let t: Double = if case let .number(t)? = row.removeValue(forKey: "t") { t } else { trip.log.start }
            return LearnRow(extractor: name, version: version, t: t, values: row)
        }
    }
}

public enum Extractors {
    public static let all: [any Extractor] = [TripETA(), EdgeTime(), JunctionDelay(), Stops()]
}

/// A graph the trips may have been routed on. A logged route fits it when every edge ID is that OSM way there.
public struct LearnGraph: Sendable {
    let router: NativeRouter
    public init(_ graph: StreetGraph) { router = NativeRouter(graph: graph) }

    func edges(_ route: DriveLog.RouteRecord) -> [GraphEdge]? {
        let all = router.graph.edges
        guard !route.edgeIDs.isEmpty, route.edgeIDs.count == route.wayIDs.count else { return nil }
        var found: [GraphEdge] = []
        for (id, way) in zip(route.edgeIDs, route.wayIDs) {
            guard all.indices.contains(id), all[id].wayID == way else { return nil }
            found.append(all[id])
        }
        return found
    }
}

/// A trip laid on its own route: when each edge was entered and left, where it stood still, how much of it was on the route.
public struct MatchedTrip: Sendable {
    /// One edge driven from its first point to its last, with no gap in the fixes.
    public struct Traversal: Equatable, Sendable {
        public var route: Int, edge: Int
        public var enter: Double, seconds: Double
        /// The part of `seconds` spent standing.
        public var stopped: Double
    }
    public struct Stop: Equatable, Sendable {
        public var t: Double, seconds: Double
        public var lat: Double, lon: Double
        public var route: Int?, edge: Int?
        /// The trip ended here: parking, not traffic.
        public var atEnd: Bool
    }

    public let log: TripLog
    public let routes: [DriveLog.RouteRecord]
    /// The graph's edges for each route, when a graph that fits was given.
    public let edges: [[GraphEdge]?]
    let graph: LearnGraph?
    /// The fixes that passed the accuracy rule.
    public let fixes: [DriveLog.Fix]
    public let traversals: [Traversal]
    public let stops: [Stop]
    public let matchedShare: Double

    public init(_ log: TripLog, graphs: [LearnGraph] = [], criteria: Criteria = Criteria()) {
        self.log = log
        let timeline = log.routes
        routes = timeline.map(\.route)
        let routes = routes
        graph = routes.isEmpty ? nil : graphs.first { g in routes.allSatisfy { g.edges($0) != nil } }
        edges = routes.map { [graph] in graph?.edges($0) }
        let fixes = log.fixes.filter { $0.accuracy >= 0 && $0.accuracy <= criteria.maxAccuracyMeters }
        self.fixes = fixes
        let n = fixes.count

        var stopped: [Bool] = []
        for (i, f) in fixes.enumerated() {
            if let s = f.speed, s >= 0 { stopped.append(s < criteria.stopSpeed) }
            else if i > 0, f.t > fixes[i - 1].t {
                stopped.append(Track.meters(fixes[i - 1].lat, fixes[i - 1].lon, f.lat, f.lon) / (f.t - fixes[i - 1].t) < criteria.stopSpeed)
            } else { stopped.append(false) }
        }

        var tracks = routes.map(Track.init)
        var placed: [(route: Int, at: Track.Point)?] = []
        for f in fixes {
            guard let r = timeline.lastIndex(where: { $0.since <= f.t }) ?? (timeline.isEmpty ? nil : 0),
                  let at = tracks[r].match(f.lat, f.lon, limit: criteria.matchLimitMeters) else { placed.append(nil); continue }
            placed.append((r, at))
        }
        matchedShare = n == 0 ? 0 : Double(placed.compactMap { $0 }.count) / Double(n)

        // Edge boundaries are crossed between fixes: the crossing time is interpolated along the route.
        var found: [Traversal] = []
        var entered: [Int: (t: Double, stopped: Double)] = [:], enteredRoute = -1, standing = 0.0
        for i in 0..<max(0, n - 1) {
            let dt = fixes[i + 1].t - fixes[i].t
            guard let a = placed[i], let b = placed[i + 1], a.route == b.route, dt > 0, dt <= criteria.maxGapSeconds, b.at.along >= a.at.along else {
                entered = [:]; continue
            }
            if a.route != enteredRoute { entered = [:]; enteredRoute = a.route }
            let track = tracks[a.route]
            var k = a.at.edge
            while k < track.ends.count, track.ends[k] <= b.at.along {
                let part = b.at.along > a.at.along ? max(0, track.ends[k] - a.at.along) / (b.at.along - a.at.along) : 1
                let t = fixes[i].t + dt * part, s = standing + (stopped[i] ? dt * part : 0)
                if let e = entered.removeValue(forKey: k) { found.append(.init(route: a.route, edge: k, enter: e.t, seconds: t - e.t, stopped: s - e.stopped)) }
                if k + 1 < track.ends.count { entered[k + 1] = (t, s) }
                k += 1
            }
            if stopped[i] { standing += dt }
        }
        traversals = found

        var stops: [Stop] = [], i = 0
        while i < n {
            guard stopped[i] else { i += 1; continue }
            var j = i
            while j + 1 < n, stopped[j + 1] { j += 1 }
            // It lasts until the next moving fix; a long gap in the fixes is not counted as standing.
            let seconds = min(j + 1 < n ? fixes[j + 1].t : fixes[j].t, fixes[j].t + criteria.maxGapSeconds) - fixes[i].t
            if seconds >= criteria.minStopSeconds {
                let group = fixes[i...j]
                let lat = group.reduce(0) { $0 + $1.lat } / Double(group.count), lon = group.reduce(0) { $0 + $1.lon } / Double(group.count)
                let last = placed[i].flatMap { p in routes[p.route].coordinates.last }
                let atEnd = j + 1 >= n || (last.map { $0.count == 2 && Track.meters(lat, lon, $0[0], $0[1]) < 40 } ?? false)
                stops.append(.init(t: fixes[i].t, seconds: seconds, lat: lat, lon: lon, route: placed[i]?.route, edge: placed[i]?.at.edge, atEnd: atEnd))
            }
            i = j + 1
        }
        self.stops = stops
    }
}

/// A logged route as a line to match fixes against.
struct Track {
    struct Point { var edge: Int; var along: Double }
    let coordinates: [[Double]]
    /// Metres from the start to each coordinate.
    let along: [Double]
    /// The edge each segment belongs to.
    let segmentEdge: [Int]
    /// Metres from the start to each edge's end.
    let ends: [Double]
    private var last = 0

    init(_ route: DriveLog.RouteRecord) {
        let c = route.coordinates.filter { $0.count == 2 }
        coordinates = c
        var sum = 0.0, along = [0.0]
        for i in c.indices.dropFirst() { sum += Self.meters(c[i - 1][0], c[i - 1][1], c[i][0], c[i][1]); along.append(sum) }
        self.along = c.isEmpty ? [] : along
        var segmentEdge: [Int] = [], ends: [Double] = []
        for (k, start) in route.edgeStart.enumerated() {
            let end = min(k + 1 < route.edgeStart.count ? route.edgeStart[k + 1] : c.count - 1, c.count - 1)
            segmentEdge += Array(repeating: k, count: max(0, end - start))
            ends.append(end >= 0 && end < along.count ? along[end] : sum)
        }
        self.segmentEdge = segmentEdge; self.ends = ends
    }

    static func meters(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let dy = (lat2 - lat1) * 111_195, dx = (lon2 - lon1) * 111_195 * cos((lat1 + lat2) * .pi / 360)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// Distance from a point to segment `i`, and how far along the segment its nearest point is (0 to 1).
    private func project(_ lat: Double, _ lon: Double, _ i: Int) -> (meters: Double, part: Double) {
        let a = coordinates[i], b = coordinates[i + 1], scale = cos(lat * .pi / 180)
        let px = (lon - a[1]) * 111_195 * scale, py = (lat - a[0]) * 111_195
        let bx = (b[1] - a[1]) * 111_195 * scale, by = (b[0] - a[0]) * 111_195
        let n = bx * bx + by * by
        let u = n == 0 ? 0 : max(0, min(1, (px * bx + py * by) / n))
        return (((px - u * bx) * (px - u * bx) + (py - u * by) * (py - u * by)).squareRoot(), u)
    }

    /// Where on the route a fix is: the nearest segment a little behind or ahead of the last match, else anywhere on the route.
    mutating func match(_ lat: Double, _ lon: Double, limit: Double) -> Point? {
        let n = min(segmentEdge.count, coordinates.count - 1)
        guard n > 0 else { return nil }
        func best(_ range: Range<Int>) -> (i: Int, meters: Double, part: Double)? {
            range.map { i -> (i: Int, meters: Double, part: Double) in let p = project(lat, lon, i); return (i, p.meters, p.part) }.min { $0.meters < $1.meters }
        }
        var hit = best(max(0, last - 3)..<min(n, last + 80))
        if (hit?.meters ?? .infinity) > limit { hit = best(0..<n) }
        guard let hit, hit.meters <= limit else { return nil }
        last = hit.i
        return Point(edge: segmentEdge[hit.i], along: along[hit.i] + hit.part * (along[hit.i + 1] - along[hit.i]))
    }
}

// MARK: The first four extractors

private func number(_ x: Double, _ places: Int = 1) -> DriveLog.Value { .number(DriveLog.Fix.round(x, places)) }

/// One row per guided trip: how long it took against the estimate it started with.
public struct TripETA: Extractor {
    public let name = "trip_eta", version = 1
    public init() {}
    public func rows(from trip: MatchedTrip, criteria: Criteria) -> [[String: DriveLog.Value]] {
        guard let header = trip.log.header, let route = trip.routes.first, let last = trip.fixes.last else { return [] }
        let arrived = trip.log.event("arrived")
        let actual = (arrived?.t ?? trip.log.event("end")?.t ?? last.t) - header.start
        let reroutes = trip.routes.count - 1
        let longestStop = trip.stops.filter { !$0.atEnd }.map(\.seconds).max() ?? 0
        let usable = arrived != nil && reroutes == 0 && trip.matchedShare >= criteria.minMatchedShare
            && actual >= criteria.minTripSeconds && longestStop < criteria.errandStopSeconds && route.seconds > 0
        return [["mode": .string(header.mode.rawValue), "startedWith": .string(header.startedWith), "estimate": number(route.seconds),
                 "actual": number(actual), "meters": number(route.meters), "reroutes": .number(Double(reroutes)), "arrived": .bool(arrived != nil),
                 "matchedShare": number(trip.matchedShare, 3), "longestStop": number(longestStop), "usable": .bool(usable)]]
    }
}

/// One row per edge driven end to end: the seconds it took against the seconds estimated for the edge alone.
public struct EdgeTime: Extractor {
    public let name = "edge_time", version = 1
    public init() {}
    public func rows(from trip: MatchedTrip, criteria: Criteria) -> [[String: DriveLog.Value]] {
        guard let mode = trip.log.header?.mode else { return [] }
        return trip.traversals.compactMap { t in
            let route = trip.routes[t.route]
            guard t.edge < route.edgeMeters.count, t.edge < route.edgeSeconds.count, t.edge < route.wayIDs.count, route.edgeMeters[t.edge] >= 5 else { return nil }
            var row: [String: DriveLog.Value] = ["t": .number(t.enter), "mode": .string(mode.rawValue), "way": .number(Double(route.wayIDs[t.edge])),
                                                 "meters": number(route.edgeMeters[t.edge]), "seconds": number(t.seconds, 2),
                                                 "estimate": number(route.edgeSeconds[t.edge], 2), "stopped": number(t.stopped, 2)]
            if let e = trip.edges[t.route]?[t.edge], let graph = trip.graph?.router.graph {
                row["highway"] = .string(e.highway)
                row["class"] = .string(e.roadClass?.rawValue ?? "other")
                if let mph = e.speedLimitMph { row["limitMph"] = number(mph) }
                row["fromNode"] = .number(Double(graph.nodes[e.from].osm)); row["toNode"] = .number(Double(graph.nodes[e.to].osm))
            }
            return row
        }
    }
}

/// One row per junction passed, for trips whose graph is at hand: the time lost on the approach against the delay the time
/// model charges there today. The wait for a signal or a gap happens on the approach edge, so its excess over the edge's own
/// estimate is what the junction cost.
public struct JunctionDelay: Extractor {
    public let name = "junction_delay", version = 1
    public init() {}
    public func rows(from trip: MatchedTrip, criteria: Criteria) -> [[String: DriveLog.Value]] {
        guard let mode = trip.log.header?.mode, let graph = trip.graph else { return [] }
        return trip.traversals.compactMap { t in
            guard let edges = trip.edges[t.route], t.edge + 1 < edges.count, t.edge < trip.routes[t.route].edgeSeconds.count else { return nil }
            let p = edges[t.edge], n = edges[t.edge + 1]
            guard p.coordinates.count >= 2, n.coordinates.count >= 2 else { return nil }
            let junction = graph.router.junction(at: p.to, previous: p, next: n)
            guard junction.legs >= 3 || p.control != nil else { return nil }
            let turned = StressModel.isTurn(previous: p, next: n)
            let movement = !turned ? "through" : StressModel.angle(previous: p, next: n) > 0 ? "left" : "right"
            let estimate = StressModel.transitionSeconds(previous: p, next: n, turned: turned, junction: junction, mode: mode)
            return ["t": .number(t.enter + t.seconds), "mode": .string(mode.rawValue), "node": .number(Double(graph.router.graph.nodes[p.to].osm)),
                    "control": .string(p.control?.rawValue ?? "none"), "movement": .string(movement), "legs": .number(Double(junction.legs)),
                    "approachClass": .string(p.roadClass?.rawValue ?? "other"), "estimate": number(estimate),
                    "excess": number(t.seconds - trip.routes[t.route].edgeSeconds[t.edge], 2), "stopped": number(t.stopped, 2)]
        }
    }
}

/// One row per stop of `minStopSeconds` or more.
public struct Stops: Extractor {
    public let name = "stop", version = 1
    public init() {}
    public func rows(from trip: MatchedTrip, criteria: Criteria) -> [[String: DriveLog.Value]] {
        trip.stops.map { s in
            var row: [String: DriveLog.Value] = ["t": .number(s.t), "seconds": number(s.seconds), "lat": number(s.lat, 6), "lon": number(s.lon, 6),
                                                 "atEnd": .bool(s.atEnd), "errand": .bool(s.seconds >= criteria.errandStopSeconds)]
            if let mode = trip.log.header?.mode { row["mode"] = .string(mode.rawValue) }
            if let r = s.route, let k = s.edge, k < trip.routes[r].edgeNames.count { row["road"] = .string(trip.routes[r].edgeNames[k]) }
            return row
        }
    }
}
