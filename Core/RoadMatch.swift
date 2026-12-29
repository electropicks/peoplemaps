import Foundation

/// Lays a free recording (`rec-*`, GPS with no route) on the road network, so it can be measured like a guided trip. The recording is
/// cut into drives at long stops, then each drive's fixes are matched to the most likely run of edges (a hidden Markov model after
/// Newson & Krumm 2009: near the fix, along its course, and joined by a road about as long as the fixes are apart). Each drive comes
/// back as a `TripLog` whose one route is what was driven, with the seconds the time model gives it. Cars only.
public struct RoadMatcher: Sendable {
    private let router: NativeRouter
    private let cells: [Int64: [Int32]]
    private let out: [Int: [Int32]]
    private static let cell = 0.001

    public init(_ learn: LearnGraph) {
        router = learn.router
        var cells: [Int64: [Int32]] = [:], out: [Int: [Int32]] = [:]
        for e in learn.router.graph.edges where e.modes.contains(.drive) {
            out[e.from, default: []].append(Int32(e.id))
            var mine = Set<Int64>()
            for (a, b) in zip(e.coordinates, e.coordinates.dropFirst()) {
                for y in Self.row(min(a.lat, b.lat))...Self.row(max(a.lat, b.lat)) {
                    for x in Self.row(min(a.lon, b.lon))...Self.row(max(a.lon, b.lon)) { mine.insert(Self.key(y, x)) }
                }
            }
            for k in mine { cells[k, default: []].append(Int32(e.id)) }
        }
        self.cells = cells; self.out = out
    }

    private static func row(_ degrees: Double) -> Int { Int((degrees / cell).rounded(.down)) }
    private static func key(_ y: Int, _ x: Int) -> Int64 { Int64(y) << 32 | Int64(x & 0xffff_ffff) }

    // MARK: Drives

    /// The drives in a recording, each with its matched route. A guided trip, a walk and a stretch off the graph give nothing.
    public func drives(in log: TripLog, criteria: Criteria = Criteria()) -> [TripLog] {
        guard log.header == nil else { return [] }
        let fixes = log.fixes.filter { $0.accuracy >= 0 && $0.accuracy <= criteria.maxAccuracyMeters }
        return Self.split(fixes, criteria: criteria).flatMap { part -> [TripLog] in
            let speeds = part.compactMap(\.speed).filter { $0 > 1 }.sorted()
            guard !speeds.isEmpty, speeds[speeds.count * 9 / 10] >= criteria.minDriveSpeed else { return [] }
            return match(part).compactMap { run in
                let inside = part.filter { $0.t >= run.from && $0.t <= run.to }
                guard run.to - run.from >= criteria.minTripSeconds, let first = inside.first, let last = inside.last else { return nil }
                let route = router.route(ids: run.edges, mode: .drive)
                let record = DriveLog.RouteRecord(label: "driven", route: route, plan: route.navigationPlan(mode: .drive), calm: nil)
                var drive = TripLog(name: log.name)
                drive.header = .init(start: Date(timeIntervalSince1970: first.t), mode: .drive, appVersion: log.recording?.appVersion ?? "", appBuild: log.recording?.appBuild ?? "",
                                     dataVersion: log.dataVersion,
                                     request: .init(originName: "", originLat: first.lat, originLon: first.lon, destinationName: "", destinationID: "",
                                                    destinationLat: last.lat, destinationLon: last.lon, extraMinutes: 0, preferences: [:]),
                                     startedWith: "driven", calmerOffered: false, routes: [record], contributor: log.contributor)
                drive.fixes = inside
                return drive
            }
        }
    }

    /// Cuts where the car stood for `errandStopSeconds` or the fixes stop for that long.
    private static func split(_ fixes: [DriveLog.Fix], criteria: Criteria) -> [[DriveLog.Fix]] {
        var parts: [[DriveLog.Fix]] = [], part: [DriveLog.Fix] = [], anchor: DriveLog.Fix?
        for f in fixes {
            // Standing is staying within 40 m, so a phone drifting indoors does not count as moving.
            if let a = anchor, Track.meters(a.lat, a.lon, f.lat, f.lon) < 40 {
                if f.t - a.t < criteria.errandStopSeconds { part.append(f) }
                else if !part.isEmpty { part.removeAll { $0.t > a.t }; if part.count > 1 { parts.append(part) }; part = [] }
                continue
            }
            if let a = anchor, f.t - (part.last?.t ?? a.t) >= criteria.errandStopSeconds, !part.isEmpty { parts.append(part); part = [] }
            anchor = f
            part.append(f)
        }
        if part.count > 1 { parts.append(part) }
        return parts
    }

    // MARK: Matching

    private struct Candidate { var edge: Int, along: Double, cost: Double }
    private struct Run { var edges: [Int]; var from: Double, to: Double }

    private func match(_ fixes: [DriveLog.Fix]) -> [Run] {
        // One fix per 20 m of movement: standing adds nothing and its course is noise.
        var used: [DriveLog.Fix] = []
        for f in fixes where used.last.map({ Track.meters($0.lat, $0.lon, f.lat, f.lon) >= 20 }) ?? true { used.append(f) }

        var runs: [Run] = []
        var steps: [(t: Double, at: [Candidate], back: [(from: Int, via: [Int])?])] = [], score: [Double] = [], previous: DriveLog.Fix?
        func finish() {
            defer { steps = []; score = []; previous = nil }
            guard steps.count > 1, var k = score.indices.min(by: { score[$0] < score[$1] }) else { return }
            var edges: [Int] = []
            for step in steps.dropFirst().reversed() {
                guard let b = step.back[k] else { break }
                edges.append(contentsOf: b.via.reversed()); k = b.from
            }
            edges.append(steps[0].at[k].edge)
            runs.append(.init(edges: edges.reversed(), from: steps[0].t, to: steps[steps.count - 1].t))
        }
        for f in used {
            let here = candidates(f)
            guard !here.isEmpty else {
                // Off every road for a moment (a wild fix) is skipped; for longer, the run ends.
                if let p = previous, f.t - p.t > 60 || Track.meters(p.lat, p.lon, f.lat, f.lon) > 300 { finish() }
                continue
            }
            guard let p = previous else { steps = [(f.t, here, here.map { _ in nil })]; score = here.map(\.cost); previous = f; continue }
            let apart = Track.meters(p.lat, p.lon, f.lat, f.lon)
            var best = Array(repeating: Double.infinity, count: here.count), back: [(from: Int, via: [Int])?] = here.map { _ in nil }
            for (i, a) in steps[steps.count - 1].at.enumerated() where score[i] < .infinity {
                let reached = reach(from: a, limit: apart * 1.8 + 80, to: Set(here.map(\.edge)))
                for (j, b) in here.enumerated() {
                    var meters = 0.0, via: [Int] = []
                    if b.edge == a.edge, b.along >= a.along - 15 { meters = max(0, b.along - a.along) }
                    else if let r = reached[b.edge] { meters = r.meters + b.along; via = r.via }
                    else { continue }
                    let total = score[i] + abs(meters - apart) / 8 + b.cost
                    if total < best[j] { best[j] = total; back[j] = (i, via) }
                }
            }
            if best.allSatisfy({ $0 == .infinity }) {
                finish()
                steps = [(f.t, here, here.map { _ in nil })]; score = here.map(\.cost)
            } else { steps.append((f.t, here, back)); score = best }
            previous = f
        }
        finish()
        return runs
    }

    /// Roads a fix may be on: within 45 m, dearer the further away and the more its course differs from the road's.
    private func candidates(_ f: DriveLog.Fix) -> [Candidate] {
        let y = Self.row(f.lat), x = Self.row(f.lon), sigma = max(6, min(f.accuracy, 25))
        var ids = Set<Int32>()
        for dy in -1...1 { for dx in -1...1 { ids.formUnion(cells[Self.key(y + dy, x + dx)] ?? []) } }
        var found: [Candidate] = []
        for id in ids {
            let e = router.graph.edges[Int(id)], c = e.coordinates, scale = cos(f.lat * .pi / 180)
            var near = (meters: Double.infinity, along: 0.0, bearing: 0.0), sum = 0.0
            for (a, b) in zip(c, c.dropFirst()) {
                let bx = (b.lon - a.lon) * 111_195 * scale, by = (b.lat - a.lat) * 111_195
                let px = (f.lon - a.lon) * 111_195 * scale, py = (f.lat - a.lat) * 111_195
                let length = (bx * bx + by * by).squareRoot(), u = length == 0 ? 0 : max(0, min(1, (px * bx + py * by) / (length * length)))
                let d = ((px - u * bx) * (px - u * bx) + (py - u * by) * (py - u * by)).squareRoot()
                if d < near.meters { near = (d, sum + u * length, atan2(bx, by) * 180 / .pi) }
                sum += length
            }
            guard near.meters <= 45 else { continue }
            var cost = near.meters * near.meters / (2 * sigma * sigma)
            if let course = f.course, course >= 0, (f.speed ?? 0) > 3 {
                let off = abs((course - near.bearing + 540).truncatingRemainder(dividingBy: 360) - 180)
                cost += off * off / (2 * 25 * 25)
            }
            found.append(.init(edge: e.id, along: near.along, cost: min(cost, 30)))
        }
        return Array(found.sorted { ($0.cost, $0.edge) < ($1.cost, $1.edge) }.prefix(8))
    }

    /// Metres from a point on an edge to the start of each wanted edge, and the edges to get onto it, that edge last.
    private func reach(from a: Candidate, limit: Double, to wanted: Set<Int>) -> [Int: (meters: Double, via: [Int])] {
        let edges = router.graph.edges, start = edges[a.edge]
        var found: [Int: (meters: Double, via: [Int])] = [:], left = wanted
        var open: [(meters: Double, edge: Int, parent: Int)] = [(max(0, start.meters - a.along), a.edge, -1)], done: [(edge: Int, parent: Int)] = [], seen = Set<Int>()
        while let k = open.indices.min(by: { open[$0].meters < open[$1].meters }), !left.isEmpty {
            let item = open.remove(at: k)
            guard item.meters <= limit, seen.insert(item.edge).inserted || item.parent < 0 else { continue }
            done.append((item.edge, item.parent))
            let e = edges[item.edge], me = done.count - 1
            for id in out[e.to] ?? [] {
                let n = edges[Int(id)]
                if n.to == e.from { continue }   // no turning round on the spot
                if left.remove(n.id) != nil {
                    var via = [n.id], at = me
                    while done[at].parent >= 0 { via.append(done[at].edge); at = done[at].parent }
                    found[n.id] = (item.meters, via.reversed())
                }
                if !seen.contains(n.id) { open.append((item.meters + n.meters, n.id, me)) }
            }
        }
        return found
    }
}
