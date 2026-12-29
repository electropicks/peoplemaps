import XCTest
@testable import PeoplemapsCore

final class ExtractorTests: XCTestCase {
    private static let graph = try! StreetGraph.bundled()
    private static let learn = LearnGraph(graph)
    private static let speed = 8.0, wait = 40.0, stopEdge = 4

    /// A made-up drive along a real fastest route: 8 m/s, one fix a second, standing 40 s just short of the end of the fifth edge.
    private static let made: (text: String, record: DriveLog.RouteRecord) = {
        let router = NativeRouter(graph: graph), places = graph.places
        let a = places[0]
        for b in places.dropFirst() where (1500...4000).contains(Coordinate(lat: a.lat, lon: a.lon).distance(to: .init(lat: b.lat, lon: b.lon))) {
            guard let route = try? router.compute(.init(origin: a, destination: b, mode: .drive, extraMinutes: 5)).fastest, route.edgeIDs.count >= 12 else { continue }
            let record = DriveLog.RouteRecord(label: "fastest", route: route, plan: route.navigationPlan(mode: .drive), calm: nil)
            let track = Track(record), start = Date(timeIntervalSince1970: 1_800_000_000)
            var lines: [Data] = []
            func add<T: Encodable>(_ value: T) { lines.append(try! DriveLog.encoder.encode(value)) }
            add(DriveLog.Header(start: start, mode: .drive, appVersion: "1", appBuild: "1", dataVersion: "test", request: .init(.init(origin: a, destination: b, mode: .drive, extraMinutes: 5)),
                                startedWith: "fastest", calmerOffered: false, routes: [record], contributor: "c-1"))
            let total = track.along.last!, hold = track.ends[stopEdge] - 6   // at the stop line, short of the corner
            var t = 0.0, s = 0.0, held = 0.0
            while true {
                // The point `s` metres along the line.
                let i = min(max(track.along.lastIndex { $0 <= s } ?? 0, 0), track.coordinates.count - 2)
                let span = track.along[i + 1] - track.along[i], part = span > 0 ? min(1, (s - track.along[i]) / span) : 0
                let p = track.coordinates[i], q = track.coordinates[i + 1]
                let standing = s == hold && held < wait
                add(DriveLog.Fix(t: start.addingTimeInterval(t), lat: p[0] + (q[0] - p[0]) * part, lon: p[1] + (q[1] - p[1]) * part, accuracy: 5, speed: standing ? 0 : speed))
                if s >= total { break }
                t += 1
                if standing { held += 1 } else { s = min(total, s < hold && s + speed > hold ? hold : s + speed) }
            }
            add(DriveLog.Event(at: start.addingTimeInterval(t), name: "arrived"))
            add(DriveLog.Event(at: start.addingTimeInterval(t), name: "end", data: ["reason": .string("arrived")]))
            return (lines.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") + "\n{\"kind\":\"fix\",\"t\":", record)
        }
        fatalError("no bundled trip fits")
    }()

    private func matched(graphs: [LearnGraph] = [learn]) throws -> MatchedTrip {
        MatchedTrip(try XCTUnwrap(TripLog.parse(Self.made.text, name: "trip-20270115T080000Z-drive.jsonl")), graphs: graphs)
    }
    private func number(_ row: [String: DriveLog.Value], _ key: String) -> Double { if case let .number(x)? = row[key] { x } else { .nan } }

    func testATripReadsBackWithItsRouteAndATornLastLineIsSkipped() throws {
        let log = try XCTUnwrap(TripLog.parse(Self.made.text, name: "t"))
        XCTAssertEqual(log.header?.contributor, "c-1")
        XCTAssertEqual(log.routes.map(\.route), [Self.made.record])
        XCTAssertGreaterThan(log.fixes.count, 100)
        XCTAssertEqual(log.event("end")?.data?["reason"], .string("arrived"))
        XCTAssertNil(TripLog.parse("{\"kind\":\"fix\"}\n", name: "t"), "no header, no trip")
    }

    func testEdgesAreTimedFromBoundaryToBoundary() throws {
        let trip = try matched(), record = Self.made.record
        XCTAssertEqual(trip.matchedShare, 1)
        XCTAssertEqual(trip.traversals.map(\.edge), Array(1..<record.edgeIDs.count), "every edge but the first, which the trip starts on, is entered and left")
        let track = Track(record)
        for t in trip.traversals {
            let meters = track.ends[t.edge] - track.ends[t.edge - 1]
            let expected = meters / Self.speed + (t.edge == Self.stopEdge ? Self.wait : 0)
            XCTAssertEqual(t.seconds, expected, accuracy: 1.1, "edge \(t.edge)")
            XCTAssertEqual(t.stopped, t.edge == Self.stopEdge ? Self.wait : 0, accuracy: 1.1, "edge \(t.edge)")
        }
    }

    func testTheExtractorsReadTheTrip() throws {
        let trip = try matched(), record = Self.made.record, criteria = Criteria()
        let eta = try XCTUnwrap(TripETA().rows(from: trip, criteria: criteria).first)
        XCTAssertEqual(number(eta, "estimate"), record.seconds)
        XCTAssertEqual(number(eta, "actual"), Track(record).along.last! / Self.speed + Self.wait, accuracy: 2)
        XCTAssertEqual(eta["usable"], .bool(true))

        let edges = EdgeTime().rows(from: trip, criteria: criteria)
        XCTAssertFalse(edges.isEmpty)
        for row in edges {
            XCTAssertGreaterThanOrEqual(number(row, "meters"), 5)
            XCTAssertNotNil(row["highway"]); XCTAssertNotNil(row["toNode"]); XCTAssertEqual(row["mode"], .string("drive"))
        }
        let first = try XCTUnwrap(edges.first), k = try XCTUnwrap(trip.traversals.first { record.edgeMeters[$0.edge] >= 5 }).edge
        XCTAssertEqual(number(first, "way"), Double(record.wayIDs[k]))
        XCTAssertEqual(number(first, "estimate"), record.edgeSeconds[k], accuracy: 0.01)
        XCTAssertEqual(number(first, "toNode"), Double(Self.graph.nodes[Self.graph.edges[record.edgeIDs[k]].to].osm))

        let junctions = JunctionDelay().rows(from: trip, criteria: criteria)
        XCTAssertFalse(junctions.isEmpty)
        for row in junctions {
            XCTAssertTrue(["left", "right", "through"].contains { row["movement"] == .string($0) })
            XCTAssertTrue(["signal", "stop", "allstop", "yield", "none"].contains { row["control"] == .string($0) })
            XCTAssertGreaterThanOrEqual(number(row, "estimate"), 0)
        }
        XCTAssertLessThanOrEqual(junctions.filter { number($0, "stopped") > 30 }.count, 1, "the wait shows at one junction at most")
        XCTAssertEqual(edges.filter { number($0, "stopped") > 30 }.count, 1, "and on one edge")

        let stops = Stops().rows(from: trip, criteria: criteria)
        XCTAssertEqual(stops.count, 1)
        XCTAssertEqual(number(stops[0], "seconds"), Self.wait, accuracy: 1.1)
        XCTAssertEqual(stops[0]["atEnd"], .bool(false)); XCTAssertEqual(stops[0]["errand"], .bool(false))
        XCTAssertEqual(Extractors.all.map(\.name), ["trip_eta", "drive_time", "edge_time", "junction_delay", "stop"])
        XCTAssertEqual(TripETA().observations(from: trip, criteria: criteria).first?.t, trip.log.start)
    }

    /// The made-up drive as a recording: no route, the same fixes. `jitter` moves the standing fixes back and forth along the road.
    private func recording(jitter: Double = 0) throws -> TripLog {
        var log = try XCTUnwrap(TripLog.parse(Self.made.text, name: "rec-20270115T080000Z.jsonl"))
        let track = Track(Self.made.record), end = track.ends[Self.stopEdge]
        let i = try XCTUnwrap(track.along.lastIndex { $0 < end - 6 }), p = track.coordinates[i], q = track.coordinates[i + 1]
        let span = track.along[i + 1] - track.along[i]
        for (n, k) in log.fixes.indices.filter({ log.fixes[$0].speed == 0 }).enumerated() {
            let back = n % 2 == 0 ? 0 : min(jitter, track.along[i + 1] - track.along[i])
            log.fixes[k].lat -= (q[0] - p[0]) / span * back; log.fixes[k].lon -= (q[1] - p[1]) / span * back
        }
        log.recording = .init(start: Date(timeIntervalSince1970: log.start), appVersion: "1", appBuild: "1", dataVersion: "test")
        log.header = nil; log.events = []
        return log
    }

    func testARecordingIsMatchedToTheRoadsDriven() throws {
        let drives = RoadMatcher(Self.learn).drives(in: try recording())
        XCTAssertEqual(drives.count, 1)
        let driven = try XCTUnwrap(drives.first?.header?.routes.first?.edgeIDs), real = Self.made.record.edgeIDs
        XCTAssertTrue(zip(driven, driven.dropFirst()).allSatisfy { Self.graph.edges[$0].to == Self.graph.edges[$1].from }, "each road starts where the last one ended")
        // The ends may differ by an edge: the first and last fixes stand on a corner.
        XCTAssertTrue(real.dropFirst().dropLast().allSatisfy(driven.contains), "every road driven is found")
        XCTAssertLessThanOrEqual(driven.count, real.count + 2, "and no others")
        let trip = MatchedTrip(try XCTUnwrap(drives.first), graphs: [Self.learn]), row = try XCTUnwrap(DriveTime().rows(from: trip, criteria: Criteria()).first)
        XCTAssertEqual(row["guided"], .bool(false))
        XCTAssertTrue(TripETA().rows(from: trip, criteria: Criteria()).isEmpty, "a recording had no estimate to check")
        XCTAssertEqual(number(row, "seconds"), number(row, "meters") / Self.speed + Self.wait, accuracy: 3)
        XCTAssertGreaterThan(number(row, "estimate"), 0)
    }

    func testAWaitIsKeptWhenTheStandingFixesWander() throws {
        let trip = MatchedTrip(try XCTUnwrap(RoadMatcher(Self.learn).drives(in: try recording(jitter: 8)).first), graphs: [Self.learn])
        XCTAssertEqual(trip.traversals.reduce(0) { $0 + $1.stopped }, Self.wait, accuracy: 2, "the edge waited on is not dropped")
    }

    func testARecordingIsCutAtErrandsAndAWalkIsNotADrive() throws {
        var log = try recording()
        let half = log.fixes.count / 2
        for k in log.fixes.indices where k >= half { log.fixes[k].t += 900 }
        var short = Criteria(); short.minTripSeconds = 20
        XCTAssertEqual(RoadMatcher(Self.learn).drives(in: log, criteria: short).count, 2, "15 minutes without a fix ends a drive")
        for k in log.fixes.indices { log.fixes[k].speed = 1.4 }
        XCTAssertTrue(RoadMatcher(Self.learn).drives(in: log, criteria: short).isEmpty)
        let guided = try XCTUnwrap(TripLog.parse(Self.made.text, name: "t"))
        XCTAssertTrue(RoadMatcher(Self.learn).drives(in: guided).isEmpty, "a guided trip has its own route")
    }

    func testACarThatDrivesBackAlongItsRouteGivesNoDriveTime() throws {
        // The route's second half is driven first, then its first half.
        var log = try XCTUnwrap(TripLog.parse(Self.made.text, name: "t"))
        let half = log.fixes.count / 2, length = log.fixes[log.fixes.count - 1].t - log.fixes[0].t
        for k in 0..<half { log.fixes[k].t += length + 60 }
        log.fixes.sort { $0.t < $1.t }
        let trip = MatchedTrip(log, graphs: [Self.learn])
        let first = try XCTUnwrap(trip.traversals.first), last = try XCTUnwrap(trip.traversals.last)
        XCTAssertGreaterThan(first.edge, last.edge, "the drive ends behind where it began")
        XCTAssertTrue(DriveTime().rows(from: trip, criteria: Criteria()).isEmpty)
    }

    func testWithoutAGraphThatFitsOnlyTheLogIsUsed() throws {
        let trip = try matched(graphs: []), criteria = Criteria()
        XCTAssertTrue(JunctionDelay().rows(from: trip, criteria: criteria).isEmpty)
        let edges = EdgeTime().rows(from: trip, criteria: criteria)
        XCTAssertFalse(edges.isEmpty)
        XCTAssertNil(edges[0]["highway"])
        var other = Self.made.record
        other.wayIDs[3] += 1
        XCTAssertNil(Self.learn.edges(other), "an edge ID that is another way there means another data version")
        XCTAssertNotNil(Self.learn.edges(Self.made.record))
    }

    func testCriteriaChangeWhatCountsAndReadPartialFiles() throws {
        let criteria = try JSONDecoder().decode(Criteria.self, from: Data(#"{"version": 2, "minStopSeconds": 60}"#.utf8))
        XCTAssertEqual(criteria.version, 2); XCTAssertEqual(criteria.maxGapSeconds, 30)
        let log = try XCTUnwrap(TripLog.parse(Self.made.text, name: "t"))
        XCTAssertTrue(MatchedTrip(log, graphs: [Self.learn], criteria: criteria).stops.isEmpty, "a 40 s stop is under a 60 s rule")
        var strict = Criteria(); strict.errandStopSeconds = 30
        let trip = MatchedTrip(log, graphs: [Self.learn], criteria: strict)
        XCTAssertEqual(TripETA().rows(from: trip, criteria: strict).first?["usable"], .bool(false), "a trip with an errand is not used for the whole-trip time")
        XCTAssertEqual(try JSONDecoder().decode(Criteria.self, from: Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Learn/criteria.json"))), Criteria(), "the file in the repository is the built-in rules")
    }
}
