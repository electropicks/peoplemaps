import XCTest
@testable import PeoplemapsCore

final class RerouteGateTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ x: Double, _ y: Double) -> Coordinate {
        Coordinate(lat: 47.6 + y / 111_195, lon: -122.3 + x / (111_195 * cos(47.6 * .pi / 180)))
    }
    private func fix(_ off: Double, accuracy: Double = 10, speed: Double? = 13, x: Double = 0, seconds: Double = 0,
                     course: Double? = nil, bearing: Double? = nil) -> RerouteGate.Fix {
        RerouteGate.Fix(coordinate: at(x, 0), metersOffRoute: off, routeBearing: bearing, accuracy: accuracy, speed: speed, course: course,
                        time: t0.addingTimeInterval(seconds))
    }
    /// A gate whose route was installed long ago and that has seen the user on it.
    private func settled(_ mode: TravelMode = .drive) -> RerouteGate {
        var gate = RerouteGate(mode: mode)
        gate.routeInstalled(at: t0.addingTimeInterval(-60))
        gate.onRoute()
        return gate
    }

    func testThresholdAddsTheErrorRadius() {
        let drive = RerouteGate(mode: .drive), walk = RerouteGate(mode: .walk)
        XCTAssertEqual(drive.threshold(accuracy: 0), 30)
        XCTAssertEqual(drive.threshold(accuracy: 10), 40)
        XCTAssertEqual(walk.threshold(accuracy: 5), 30)
        XCTAssertEqual(RerouteGate(mode: .bike).baseMeters, 25)
    }

    func testOneWideFixIsNotARerouteButTwoAre() {
        var gate = settled()
        XCTAssertFalse(gate.shouldReroute(fix(60)))
        XCTAssertTrue(gate.shouldReroute(fix(60, seconds: 1)))
    }

    func testAnOnRouteFixBreaksTheRun() {
        var gate = settled()
        XCTAssertFalse(gate.shouldReroute(fix(60)))
        XCTAssertFalse(gate.shouldReroute(fix(5, seconds: 1)))
        XCTAssertFalse(gate.shouldReroute(fix(60, seconds: 2)))
        XCTAssertTrue(gate.shouldReroute(fix(60, seconds: 3)))
    }

    func testFixesInsideTheThresholdNeverCount() {
        var gate = settled()
        // 38 m off with 10 m accuracy is inside 40 m, however long it lasts.
        for s in 0..<20 { XCTAssertFalse(gate.shouldReroute(fix(38, seconds: Double(s)))) }
        XCTAssertFalse(gate.isOff(fix(38)))
        XCTAssertTrue(gate.isOff(fix(41)))
    }

    func testAPoorFixSaysNothing() {
        var gate = settled()
        for s in 0..<10 { XCTAssertFalse(gate.shouldReroute(fix(300, accuracy: 65, seconds: Double(s)))) }
        XCTAssertFalse(gate.isOff(fix(300, accuracy: 65)))
        XCTAssertFalse(gate.shouldReroute(fix(300, accuracy: -1, seconds: 11)))
    }

    func testFarOffOnASharpFixReroutesAtOnce() {
        // Back from the background 400 m from the route: no run is needed.
        var gate = settled()
        XCTAssertTrue(gate.shouldReroute(fix(412, accuracy: 5, speed: 0)))
        // A fix that far out with a wide error radius still needs a second one.
        var vague = settled()
        XCTAssertFalse(vague.shouldReroute(fix(250, accuracy: 40)))
        XCTAssertTrue(vague.shouldReroute(fix(250, accuracy: 40, seconds: 1)))
    }

    func testATurnTheRouteDidNotTakeShowsInTheCourse() {
        // The route turns left (bearing 270); the car carries straight on north, 18 m past the corner on a 5 m fix.
        var gate = settled()
        XCTAssertFalse(gate.shouldReroute(fix(18, accuracy: 5, speed: 10, course: 0, bearing: 270)))
        XCTAssertTrue(gate.shouldReroute(fix(28, accuracy: 5, speed: 10, seconds: 1, course: 0, bearing: 270)))
        // Running alongside the route (a wide road, a slip lane) is not a wrong turn.
        var along = settled()
        for s in 0..<10 { XCTAssertFalse(along.shouldReroute(fix(20, accuracy: 5, speed: 10, seconds: Double(s), course: 20, bearing: 0))) }
        // Nor is anything read from the course at a crawl, or on foot.
        var slow = settled()
        for s in 0..<10 { XCTAssertFalse(slow.shouldReroute(fix(20, accuracy: 5, speed: 1, seconds: Double(s), course: 180, bearing: 0))) }
        var walk = settled(.walk)
        for s in 0..<10 { XCTAssertFalse(walk.shouldReroute(fix(20, accuracy: 5, speed: 4, seconds: Double(s), course: 180, bearing: 0))) }
    }

    func testMinimumIntervalSinceTheLastRouteWasInstalled() {
        var gate = RerouteGate(mode: .drive)
        gate.routeInstalled(at: t0)
        gate.onRoute()
        for s in 0..<5 { XCTAssertFalse(gate.shouldReroute(fix(200, seconds: Double(s))), "second \(s)") }
        XCTAssertTrue(gate.shouldReroute(fix(200, seconds: 5)))
    }

    func testAFailedRerouteWaitsAnIntervalBeforeAskingAgain() {
        var gate = settled()
        XCTAssertFalse(gate.shouldReroute(fix(60)))
        XCTAssertTrue(gate.shouldReroute(fix(60, seconds: 1)))
        gate.rerouteFailed(at: t0.addingTimeInterval(1))
        for s in 2..<6 { XCTAssertFalse(gate.shouldReroute(fix(60, seconds: Double(s)))) }
        XCTAssertTrue(gate.shouldReroute(fix(60, seconds: 6)))
    }

    func testApproachingASnappedStartIsNotADeviation() {
        var gate = RerouteGate(mode: .drive)
        gate.routeInstalled(at: t0.addingTimeInterval(-60), startGap: 150)
        // 150 m from the route's first step, closing at 13 m/s for ten seconds, never on it yet.
        for s in 0..<10 {
            let off = 150 - 13 * Double(s)
            XCTAssertFalse(gate.shouldReroute(fix(off, x: 13 * Double(s), seconds: Double(s))), "second \(s)")
        }
        XCTAssertFalse(gate.hasReachedRoute)
    }

    func testStandingAwayFromTheStartIsNotADeviation() {
        var gate = RerouteGate(mode: .walk)
        gate.routeInstalled(at: t0.addingTimeInterval(-60), startGap: 100)
        // Ten-metre wobbles at 15 m accuracy, speed 0.2: nobody is going anywhere.
        for s in 0..<200 {
            XCTAssertFalse(gate.shouldReroute(fix(100 + (s % 2 == 0 ? 0 : 6), accuracy: 15, speed: 0.2, x: s % 2 == 0 ? 0 : 10, seconds: Double(s))), "second \(s)")
        }
    }

    func testDrivingAwayFromTheStartReroutesWithinSeconds() {
        // The 2 December trip: a route asked for from a 160 m fix began 67 m from the car, which drove away from it at 4 to 5 m/s.
        // The old gate waited 60 s; three fixes of growing distance are enough.
        var gate = RerouteGate(mode: .drive)
        gate.routeInstalled(at: t0.addingTimeInterval(-180), startGap: 50)
        let offs = [67.0, 70.8, 73.6, 76.8], accuracy = [19.8, 17.4, 17.8, 18.1]
        var first: Int?
        for (i, off) in offs.enumerated() where first == nil {
            if gate.shouldReroute(fix(off, accuracy: accuracy[i], speed: 4.5, x: 4.5 * Double(i), seconds: Double(i))) { first = i }
        }
        XCTAssertEqual(first, 3)
    }

    func testTravellingPastTheStartWithoutReachingItReroutes() {
        var gate = RerouteGate(mode: .drive)
        gate.routeInstalled(at: t0.addingTimeInterval(-60), startGap: 100)
        // A parallel street: the gap stays 100 m while the user covers 40 m.
        var first: Int?
        for s in 0..<30 where first == nil { if gate.shouldReroute(fix(100, x: 13 * Double(s), seconds: Double(s))) { first = s } }
        XCTAssertEqual(first, 4)
    }

    func testFartherOutThanTheStartEverWasReroutesStandingStill() {
        var gate = RerouteGate(mode: .drive)
        gate.routeInstalled(at: t0.addingTimeInterval(-60), startGap: 20)
        XCTAssertFalse(gate.shouldReroute(fix(120, accuracy: 5, speed: 0)))
        XCTAssertTrue(gate.shouldReroute(fix(120, accuracy: 5, speed: 0, seconds: 1)))
    }

    func testTheApproachWaitsLongerBetweenRoutes() {
        var gate = RerouteGate(mode: .drive)
        gate.routeInstalled(at: t0, startGap: 20)
        for s in 0..<12 { XCTAssertFalse(gate.shouldReroute(fix(120, accuracy: 5, speed: 0, seconds: Double(s))), "second \(s)") }
        XCTAssertTrue(gate.shouldReroute(fix(120, accuracy: 5, speed: 0, seconds: 12)))
    }

    func testPoorAccuracyFixDoesNotEndTheApproach() {
        var gate = RerouteGate(mode: .drive)
        gate.routeInstalled(at: t0.addingTimeInterval(-60), startGap: 150)
        XCTAssertFalse(gate.shouldReroute(fix(3, accuracy: 40, speed: 0)))
        XCTAssertFalse(gate.hasReachedRoute)
    }

    func testGoodFixWithin25MetresEndsTheApproach() {
        var gate = RerouteGate(mode: .drive)
        gate.routeInstalled(at: t0)
        XCTAssertFalse(gate.shouldReroute(fix(25, accuracy: 25)))
        XCTAssertTrue(gate.hasReachedRoute)
        var far = RerouteGate(mode: .drive)
        far.routeInstalled(at: t0)
        XCTAssertFalse(far.shouldReroute(fix(26, accuracy: 5)))
        XCTAssertFalse(far.hasReachedRoute)
        XCTAssertFalse(RerouteGate.isOnRoute(distanceToRoute: 100, accuracy: 5))
    }

    func testNearestPointOfAStretchOfLine() {
        let line = [at(0, 0), at(100, 0), at(100, 100), at(0, 100)]
        let side = RouteLine.nearest(line, to: at(50, -20))!
        XCTAssertEqual(side.meters, 20, accuracy: 0.1); XCTAssertEqual(side.bearing, 90, accuracy: 0.5); XCTAssertEqual(side.along, 50, accuracy: 0.5)
        // Past a corner, straight on: the leg leaving the corner gives the direction.
        let past = RouteLine.nearest(line, to: at(120, 0))!
        XCTAssertEqual(past.meters, 20, accuracy: 0.1); XCTAssertEqual(past.bearing, 0, accuracy: 0.5)
        // A later stretch passing nearby is ignored when the stretch asked for ends before it.
        let early = RouteLine.nearest(line, to: at(40, 90), fromMeters: 0, toMeters: 90)!
        XCTAssertEqual(early.meters, 90, accuracy: 0.1)
        XCTAssertEqual(RouteLine.nearest(line, to: at(40, 90))!.meters, 10, accuracy: 0.1)
        XCTAssertNil(RouteLine.nearest([at(0, 0)], to: at(1, 1)))
        XCTAssertEqual(RerouteGate.angle(350, 10), 20); XCTAssertEqual(RerouteGate.angle(90, 270), 180)
    }

    func testDistanceToSegmentAndPolyline() {
        let a = at(0, 0), b = at(100, 0)
        XCTAssertEqual(at(50, 30).distance(toSegment: a, b), 30, accuracy: 0.1)
        XCTAssertEqual(at(-40, 0).distance(toSegment: a, b), 40, accuracy: 0.1)
        XCTAssertEqual(at(130, 40).distance(toSegment: a, b), 50, accuracy: 0.1)
        XCTAssertEqual(at(50, 0).distance(toSegment: a, a), 50, accuracy: 0.1)
        let line = [at(0, 0), at(100, 0), at(100, 100)]
        XCTAssertEqual(at(120, 50).distance(toPolyline: line), 20, accuracy: 0.1)
        XCTAssertEqual(at(60, -10).distance(toPolyline: line), 10, accuracy: 0.1)
        XCTAssertEqual(at(60, -10).distance(toPolyline: [at(0, 0)]), 60.8, accuracy: 0.1)
        XCTAssertEqual(at(0, 0).distance(toPolyline: []), .infinity)
    }
}
