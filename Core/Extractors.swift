import Foundation

// Turning sent trip logs into observations (the first measuring step of the learning pipeline, Docs/LEARNING.md). A trip is
// matched to its own route once (`MatchedTrip`), then each `Extractor` reads that and returns rows. Nothing here changes an
// estimate or a route: it only measures. It runs on the owner's Mac (`peoplemaps-learn`) and builds wherever Core does.

/// The rules for what counts, in one place (`Learn/criteria.json`). Every row records the version it was made under.
public struct Criteria: Codable, Equatable, Sendable {
    public var version = 2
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
    /// A recording is a drive when its faster moments (the 90th percentile while moving) reach this many m/s.
    public var minDriveSpeed = 6.0
    /// How far back from a junction time lost is counted as waiting for it.
    public var approachMeters = 150.0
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
        minMatchedShare = read(.minMatchedShare, d.minMatchedShare); minDriveSpeed = read(.minDriveSpeed, d.minDriveSpeed)
        approachMeters = read(.approachMeters, d.approachMeters); minSamples = read(.minSamples, d.minSamples)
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
    public static let all: [any Extractor] = [TripETA(), DriveTime(), EdgeTime(), JunctionDelay(), Stops()]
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
        // A standing car's fixes wander back and forth: a small step back holds the place reached, so the wait stays on its edge.
        var held: (route: Int, at: Track.Point)?
        for f in fixes {
            guard let r = timeline.lastIndex(where: { $0.since <= f.t }) ?? (timeline.isEmpty ? nil : 0),
                  let at = tracks[r].match(f.lat, f.lon, limit: criteria.matchLimitMeters) else { placed.append(nil); continue }
            if let h = held, h.route == r, at.along < h.at.along, h.at.along - at.along <= Track.wander { placed.append(h) }
            else { held = (r, at); placed.append((r, at)) }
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
    /// How far back along the route a fix may fall and still be GPS wander, not a car going back.
    static let wander = 40.0
    private var last = 0
    private var from: (lat: Double, lon: Double, along: Double)?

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

    /// Where on the route a fix is: near the last match, close to the fix and about as far along as it moved, so a route that passes
    /// the same street twice does not jump ahead to the second pass; else the nearest point anywhere on the route.
    mutating func match(_ lat: Double, _ lon: Double, limit: Double) -> Point? {
        let n = min(segmentEdge.count, coordinates.count - 1)
        guard n > 0 else { return nil }
        typealias Hit = (i: Int, meters: Double, part: Double)
        let moved = from.map { Self.meters($0.lat, $0.lon, lat, lon) } ?? 0
        func off(_ h: Hit) -> Double {
            guard let from else { return h.meters }
            let step = along[h.i] + h.part * (along[h.i + 1] - along[h.i]) - from.along
            return h.meters + 0.3 * (step >= 0 ? max(0, step - moved * 1.5) : -step)
        }
        func hits(_ range: Range<Int>) -> [Hit] { range.map { i in let p = project(lat, lon, i); return (i, p.meters, p.part) } }
        var hit = hits(max(0, last - 3)..<min(n, last + 80)).filter { $0.meters <= limit }.min { off($0) < off($1) }
        if hit == nil { hit = hits(0..<n).min { $0.meters < $1.meters } }
        guard let hit, hit.meters <= limit else { return nil }
        last = hit.i
        let at = along[hit.i] + hit.part * (along[hit.i + 1] - along[hit.i])
        from = (lat, lon, at)
        return Point(edge: segmentEdge[hit.i], along: at)
    }
}

// MARK: The first four extractors

private func number(_ x: Double, _ places: Int = 1) -> DriveLog.Value { .number(DriveLog.Fix.round(x, places)) }

/// One row per guided trip: how long it took against the estimate it started with.
public struct TripETA: Extractor {
    public let name = "trip_eta", version = 1
    public init() {}
    public func rows(from trip: MatchedTrip, criteria: Criteria) -> [[String: DriveLog.Value]] {
        guard let header = trip.log.header, header.startedWith != "driven", let route = trip.routes.first, let last = trip.fixes.last else { return [] }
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

/// One row per route followed: from the first edge boundary crossed to the last, how long it took against the estimate for the roads
/// in between. Unlike `trip_eta` it needs no arrival, so a rerouted trip and a matched recording count too.
public struct DriveTime: Extractor {
    public let name = "drive_time", version = 1
    public init() {}
    public func rows(from trip: MatchedTrip, criteria: Criteria) -> [[String: DriveLog.Value]] {
        guard let mode = trip.log.header?.mode, let graph = trip.graph else { return [] }
        return trip.routes.indices.compactMap { r in
            let mine = trip.traversals.filter { $0.route == r }
            // A car that drove back along its route can finish behind where it began: there is no stretch to time.
            guard let first = mine.first, let last = mine.last, first.edge <= last.edge, let edges = trip.edges[r]?[first.edge...last.edge] else { return nil }
            let seconds = last.enter + last.seconds - first.enter
            let errand = trip.stops.contains { !$0.atEnd && $0.seconds >= criteria.errandStopSeconds && $0.t >= first.enter && $0.t < first.enter + seconds }
            guard seconds >= criteria.minTripSeconds, !errand else { return nil }
            var road = 0.0, junctions = 0.0, meters = 0.0, previous: GraphEdge?
            for e in edges {
                road += StressModel.seconds(e, mode: mode); meters += e.meters
                if let p = previous {
                    let j = graph.router.junction(at: p.to, previous: p, next: e)
                    junctions += StressModel.transitionSeconds(previous: p, next: e, turned: StressModel.isTurn(previous: p, next: e), junction: j, mode: mode)
                }
                previous = e
            }
            let stopped = mine.reduce(0) { $0 + $1.stopped }
            return ["t": .number(first.enter), "mode": .string(mode.rawValue), "guided": .bool(trip.log.header?.startedWith != "driven"),
                    "meters": number(meters), "seconds": number(seconds), "estimate": number(road + junctions), "junctions": number(junctions),
                    "stopped": number(stopped)]
        }
    }
}

/// One row per edge driven end to end: the seconds it took against the seconds estimated for the edge alone.
public struct EdgeTime: Extractor {
    public let name = "edge_time", version = 2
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

/// One row per junction with a control or a turn, for trips whose graph is at hand: the time lost on the approach against the delay
/// the time model charges there today. A queue stands back from the line, over crosswalks and side streets that split the road into
/// short edges, so the approach is the last `approachMeters` driven, but never past the junction before with a row of its own.
public struct JunctionDelay: Extractor {
    public let name = "junction_delay", version = 3
    public init() {}
    public func rows(from trip: MatchedTrip, criteria: Criteria) -> [[String: DriveLog.Value]] {
        guard let mode = trip.log.header?.mode, let graph = trip.graph else { return [] }
        var rows: [[String: DriveLog.Value]] = [], approach: [MatchedTrip.Traversal] = []
        for t in trip.traversals {
            let route = trip.routes[t.route]
            // Only edges driven one after the other belong to one approach.
            if let b = approach.last, b.route != t.route || b.edge + 1 != t.edge { approach = [] }
            approach.append(t)
            guard let edges = trip.edges[t.route], t.edge + 1 < edges.count, t.edge < route.edgeSeconds.count else { continue }
            let p = edges[t.edge], n = edges[t.edge + 1]
            guard p.coordinates.count >= 2, n.coordinates.count >= 2 else { continue }
            let junction = graph.router.junction(at: p.to, previous: p, next: n), turned = StressModel.isTurn(previous: p, next: n)
            guard p.control != nil || (turned && junction.legs >= 3) else { continue }
            defer { approach = [] }
            var lost = 0.0, stopped = 0.0, meters = 0.0
            for a in approach.reversed() where meters < criteria.approachMeters {
                lost += a.seconds - route.edgeSeconds[a.edge]; stopped += a.stopped; meters += route.edgeMeters[a.edge]
            }
            let movement = !turned ? "through" : StressModel.angle(previous: p, next: n) > 0 ? "left" : "right"
            let estimate = StressModel.transitionSeconds(previous: p, next: n, turned: turned, junction: junction, mode: mode)
            rows.append(["t": .number(t.enter + t.seconds), "mode": .string(mode.rawValue), "node": .number(Double(graph.router.graph.nodes[p.to].osm)),
                         "control": .string(p.control?.rawValue ?? "none"), "movement": .string(movement), "legs": .number(Double(junction.legs)),
                         "approachClass": .string(p.roadClass?.rawValue ?? "other"), "estimate": number(estimate), "approach": number(meters),
                         "excess": number(lost, 2), "stopped": number(stopped, 2)])
        }
        return rows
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
