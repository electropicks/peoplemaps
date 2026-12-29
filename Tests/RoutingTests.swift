import XCTest
@testable import PeoplemapsCore

/// Synthetic streets around one junction at node 1: node 0 is south, 2 is west, 3 is north, 4 is east.
enum Fixture {
    static let points = [Coordinate(lat: 47.640, lon: -122.350), Coordinate(lat: 47.641, lon: -122.350),
                         Coordinate(lat: 47.641, lon: -122.352), Coordinate(lat: 47.642, lon: -122.350),
                         Coordinate(lat: 47.641, lon: -122.348)]
    static func edge(id: Int = 0, from: Int, to: Int, way: Int64, highway: String = "residential",
                     modes: [TravelMode] = TravelMode.allCases, meters: Double = 100) -> GraphEdge {
        GraphEdge(id: id, from: from, to: to, wayID: way, coordinates: [points[from], points[to]], meters: meters,
                  modes: modes, highway: highway, name: "Street \(way)", surface: "asphalt")
    }
    static let northbound = edge(from: 0, to: 1, way: 10)
    static let westArterial = edge(id: 1, from: 1, to: 2, way: 20, highway: "primary")
    static let eastArterial = edge(id: 2, from: 1, to: 4, way: 21, highway: "primary")
    static let continueNorth = edge(id: 3, from: 1, to: 3, way: 11)
    static func graph(restrictions: [TurnRestriction] = []) -> StreetGraph {
        StreetGraph(bounds: [47.6, -122.4, 47.7, -122.3], nodes: points.enumerated().map { GraphNode(osm: Int64($0.offset), lat: $0.element.lat, lon: $0.element.lon) },
                    edges: [northbound, westArterial, eastArterial, continueNorth], restrictions: restrictions, places: [])
    }
    static func route(id: Int, seconds: Double, stress: Double, meters: Double = 1000) -> Route {
        var m = RouteMetrics(); m.seconds = seconds; m.meters = meters
        m.breakdown.add(.turn, amount: 1, cost: stress)
        return Route(edgeIDs: [id], edgeMeters: [meters], coordinates: [], metrics: m, streetNames: [])
    }
}

final class SelectionTests: XCTestCase {
    func testHardBudgetUsesUnroundedSeconds() {
        let fast = Fixture.route(id: 0, seconds: 600, stress: 500)
        XCTAssertNil(NativeRouter.selectCalmer(candidates: [Fixture.route(id: 1, seconds: 720.01, stress: 10)], fastest: fast, extraMinutes: 2))
        XCTAssertNotNil(NativeRouter.selectCalmer(candidates: [Fixture.route(id: 1, seconds: 720, stress: 10)], fastest: fast, extraMinutes: 2))
    }
    func testZeroBudgetCannotReturnSlowerRoute() {
        let fast = Fixture.route(id: 0, seconds: 100, stress: 500)
        XCTAssertNil(NativeRouter.selectCalmer(candidates: [Fixture.route(id: 1, seconds: 100.1, stress: 20)], fastest: fast, extraMinutes: 0))
    }
    func testLeastStressfulWithinBudgetWins() {
        let fast = Fixture.route(id: 0, seconds: 100, stress: 500)
        let picked = NativeRouter.selectCalmer(candidates: [Fixture.route(id: 1, seconds: 150, stress: 300), Fixture.route(id: 2, seconds: 160, stress: 100),
                                                             Fixture.route(id: 3, seconds: 400, stress: 1)], fastest: fast, extraMinutes: 2)
        XCTAssertEqual(picked?.edgeIDs, [2])
    }
    func testFurtherMinutesMustEarnTheirPlace() {
        // Twilight to Microsoft Café by car with a 10 minute limit: 6 more minutes for 17 less stress.
        let fast = Fixture.route(id: 0, seconds: 750, stress: 1087)
        let nearly = Fixture.route(id: 1, seconds: 762, stress: 606), slow = Fixture.route(id: 2, seconds: 1140, stress: 589)
        XCTAssertEqual(NativeRouter.selectCalmer(candidates: [nearly, slow], fastest: fast, extraMinutes: 10)?.edgeIDs, [1])
        XCTAssertEqual(NativeRouter.selectCalmer(candidates: [slow, nearly], fastest: fast, extraMinutes: 10)?.edgeIDs, [1])
    }
    func testTenMinutesForATinyGainIsNotOffered() {
        let fast = Fixture.route(id: 0, seconds: 600, stress: 1000)
        XCTAssertNil(NativeRouter.selectCalmer(candidates: [Fixture.route(id: 1, seconds: 1200, stress: 850)], fastest: fast, extraMinutes: 10),
                     "10 minutes must remove more than 150 equivalent seconds")
        XCTAssertNotNil(NativeRouter.selectCalmer(candidates: [Fixture.route(id: 1, seconds: 1200, stress: 849)], fastest: fast, extraMinutes: 10))
    }
    func testCalmerRouteThatCostsOnlySecondsIsOffered() {
        let fast = Fixture.route(id: 0, seconds: 900, stress: 1104)
        XCTAssertEqual(NativeRouter.selectCalmer(candidates: [Fixture.route(id: 1, seconds: 925, stress: 696)], fastest: fast, extraMinutes: 10)?.edgeIDs, [1])
    }
    func testSmallOrNegligibleImprovementsAreNotAlternatives() {
        let fast = Fixture.route(id: 0, seconds: 100, stress: 500)
        XCTAssertNil(NativeRouter.selectCalmer(candidates: [fast, Fixture.route(id: 1, seconds: 101, stress: 490)], fastest: fast, extraMinutes: 5))
    }
    func testThirtySecondFloorHoldsOnItsOwn() {
        let fast = Fixture.route(id: 0, seconds: 100, stress: 200)
        func offered(_ stress: Double) -> Bool {
            NativeRouter.selectCalmer(candidates: [Fixture.route(id: 1, seconds: 101, stress: stress)], fastest: fast, extraMinutes: 5) != nil
        }
        XCTAssertFalse(offered(175), "25 less clears the 5% floor and the price, but not the 30 floor")
        XCTAssertTrue(offered(170))
    }
    func testFivePercentFloorHoldsOnItsOwn() {
        let fast = Fixture.route(id: 0, seconds: 100, stress: 1000)
        func offered(_ stress: Double) -> Bool {
            NativeRouter.selectCalmer(candidates: [Fixture.route(id: 1, seconds: 101, stress: stress)], fastest: fast, extraMinutes: 5) != nil
        }
        XCTAssertFalse(offered(960), "40 less clears the 30 floor and the price, but not the 5% floor")
        XCTAssertFalse(offered(950), "Exactly 5% is not under the floor")
        XCTAssertTrue(offered(949))
    }
    func testNearlyIdenticalPathCountsOnlyWhenItIsMeaningfullyCalmer() {
        func route(_ ids: [Int], stress: Double) -> Route {
            var m = RouteMetrics(); m.meters = 1000; m.seconds = ids == [1, 2, 3] ? 100 : 110; m.breakdown.add(.turn, amount: 1, cost: stress)
            return Route(edgeIDs: ids, edgeMeters: [450, 450, 100], coordinates: [], metrics: m, streetNames: [])
        }
        let fast = route([1, 2, 3], stress: 500)
        XCTAssertEqual(NativeRouter.selectCalmer(candidates: [route([1, 2, 4], stress: 100)], fastest: fast, extraMinutes: 5)?.edgeIDs, [1, 2, 4],
                       "One block different is a real choice when that block is the stressful one")
        XCTAssertNil(NativeRouter.selectCalmer(candidates: [route([1, 2, 4], stress: 480)], fastest: fast, extraMinutes: 5),
                     "One block different with no meaningful stress difference is not")
        XCTAssertNil(NativeRouter.selectCalmer(candidates: [route([1, 2, 3], stress: 100)], fastest: fast, extraMinutes: 5),
                     "A literally identical route is not an alternative")
    }
    func testNoCalmerFindingClaimsOnlyWhatWasCompared() {
        let fast = Fixture.route(id: 0, seconds: 600, stress: 500)
        func finding(_ candidates: [Route], extra: Int = 10) -> NoCalmerFinding {
            let all = [fast] + candidates
            XCTAssertNil(NativeRouter.selectCalmer(candidates: all, fastest: fast, extraMinutes: extra))
            return NativeRouter.noCalmerFinding(candidates: all, fastest: fast, extraMinutes: extra)
        }
        XCTAssertEqual(finding([], extra: 0), .notChecked, "None runs only the fastest search")
        XCTAssertEqual(finding([]), .onlyRoute)
        XCTAssertEqual(finding([Fixture.route(id: 1, seconds: 650, stress: 500), Fixture.route(id: 2, seconds: 700, stress: 600)]), .calmestCompared(routes: 3))
        XCTAssertEqual(finding([Fixture.route(id: 1, seconds: 1300, stress: 100)]), .calmerTakesLonger(limitMinutes: 10))
        XCTAssertEqual(finding([Fixture.route(id: 1, seconds: 610, stress: 490)]), .tooLittleGain, "Calmer, but under the 30 and 5% floors")
        XCTAssertEqual(finding([Fixture.route(id: 1, seconds: 1200, stress: 400)]), .tooLittleGain, "Calmer, but not worth 10 minutes")
        let small = Fixture.route(id: 1, seconds: 610, stress: 490)
        XCTAssertEqual(finding([small, Fixture.route(id: 2, seconds: 1300, stress: 100)]), .clearlyCalmerTakesLonger(limitMinutes: 10),
                       "A small gain inside the limit must not hide a clear one past it")
        XCTAssertEqual(finding([small, Fixture.route(id: 2, seconds: 1300, stress: 400)]), .tooLittleGain, "Past the limit, but not worth its time")
        XCTAssertEqual(finding([small, Fixture.route(id: 2, seconds: 1300, stress: 490)]), .tooLittleGain, "Past the limit, but under the floors")
    }
    func testBoundedSearchNeverClaimsTheSearchesItSkipped() {
        let fast = Fixture.route(id: 0, seconds: 600, stress: 500)
        func finding(_ candidates: [Route], bounded: Bool) -> NoCalmerFinding {
            NativeRouter.noCalmerFinding(candidates: [fast] + candidates, fastest: fast, extraMinutes: 10, bounded: bounded)
        }
        let same = [Fixture.route(id: 1, seconds: 650, stress: 500)], longer = [Fixture.route(id: 1, seconds: 1300, stress: 100)]
        let small = [Fixture.route(id: 1, seconds: 610, stress: 490)]
        XCTAssertEqual(finding([], bounded: true), .fewerChecked(routes: 1), "Not \"every search found this\"")
        XCTAssertEqual(finding(same, bounded: true), .fewerChecked(routes: 2))
        XCTAssertEqual(finding(small, bounded: true), .fewerChecked(routes: 2))
        XCTAssertEqual(finding(longer, bounded: true), .calmerTakesLonger(limitMinutes: 10), "A calmer route found past the limit is reported, not \"none is calmer\"")
        XCTAssertEqual(finding(small + [Fixture.route(id: 2, seconds: 1300, stress: 100)], bounded: true), .clearlyCalmerTakesLonger(limitMinutes: 10),
                       "A route that was found and is clearly calmer is still reported")
        XCTAssertEqual(NativeRouter.noCalmerFinding(candidates: [fast], fastest: fast, extraMinutes: 0, bounded: true), .notChecked)
        XCTAssertEqual(finding(same, bounded: false), .calmestCompared(routes: 2))
        XCTAssertTrue(NoCalmerFinding.fewerChecked(routes: 2).detail.contains("fewer alternatives (2 routes compared)"))
        XCTAssertTrue(NoCalmerFinding.fewerChecked(routes: 1).detail.contains("(1 route compared)"))
    }
    func testSearchLimitsKeepTheFastestPlusAtLeastOneCalmerSearch() {
        let limits = SearchLimits(concurrentSearches: 3, longMeters: [.walk: 1000])
        let all = NativeRouter.weights
        XCTAssertEqual(limits.weights(all, mode: .walk, meters: 1000), all, "At the threshold nothing is dropped")
        XCTAssertEqual(limits.weights(all, mode: .walk, meters: 1001), [1, 4])
        XCTAssertEqual(limits.weights(all, mode: .walk, meters: 2501), [2])
        XCTAssertEqual(limits.weights(all, mode: .walk, meters: 1e9).count, 1)
        XCTAssertEqual(limits.weights(all, mode: .bike, meters: 1e9), all, "A mode without a threshold is never bounded")
        XCTAssertEqual(limits.weights(all, mode: .drive, meters: 1e9), all)
        XCTAssertEqual(SearchLimits.standard.weights(all, mode: .drive, meters: 1e9), all)
        XCTAssertEqual(SearchLimits(concurrentSearches: 0, longMeters: [:]).concurrentSearches, 1)
    }
    func testParallelForRunsEveryIndexOnceWithinTheLimit() {
        for limit in [1, 3] {
            nonisolated(unsafe) var seen = [Int](repeating: 0, count: 20), running = 0, peak = 0
            let lock = NSLock()
            parallelFor(seen.count, limit: limit) { i in
                lock.lock(); running += 1; peak = max(peak, running); seen[i] += 1; lock.unlock()
                Thread.sleep(forTimeInterval: 0.002)
                lock.lock(); running -= 1; lock.unlock()
            }
            XCTAssertEqual(seen, [Int](repeating: 1, count: 20))
            XCTAssertLessThanOrEqual(peak, limit)
        }
    }
    func testNoCalmerWordingSaysEstimateAndNeverSafe() {
        for finding in [NoCalmerFinding.notChecked, .onlyRoute, .fewerChecked(routes: 3), .calmestCompared(routes: 3), .calmerTakesLonger(limitMinutes: 2), .tooLittleGain, .clearlyCalmerTakesLonger(limitMinutes: 2)] {
            let text = (finding.title + " " + finding.detail).lowercased()
            XCTAssertFalse(text.contains("safe"), text)
            if finding != .notChecked { XCTAssertTrue(text.contains("estimates"), text) }
        }
    }
}

final class StressModelTests: XCTestCase {
    private func cost(_ p: GraphEdge, _ n: GraphEdge, _ j: Junction = Junction(), mode: TravelMode = .drive) -> Breakdown {
        var b = Breakdown(); _ = StressModel.transition(previous: p, next: n, junction: j, mode: mode, into: &b); return b
    }
    func testUnsignalledLeftOntoArterialIsTheBiggestDrivingCost() {
        let b = cost(Fixture.northbound, Fixture.westArterial)
        XCTAssertEqual(b[.unsignalledLeft].amount, 1)
        XCTAssertEqual(b[.unsignalledLeft].cost, 120)
        var lanes = Fixture.westArterial; lanes.lanes = 4
        XCTAssertEqual(cost(Fixture.northbound, lanes)[.unsignalledLeft].cost, 180, "Busy arterial")
    }
    func testSignalTurnsTheSameLeftIntoAMinorCost() {
        let b = cost(Fixture.northbound, Fixture.westArterial, Junction(signalized: true))
        XCTAssertEqual(b[.unsignalledLeft].amount, 0)
        XCTAssertEqual(b[.leftAtSignal].cost, 20, "Unknown left-turn lane")
    }
    func testRightIntoArterialAndStraightAcross() {
        XCTAssertEqual(cost(Fixture.northbound, Fixture.eastArterial)[.unsignalledRight].amount, 1)
        let across = cost(Fixture.northbound, Fixture.continueNorth, Junction(crossedArterial: .arterial))
        XCTAssertEqual(across[.unsignalledCrossing].cost, 90)
        XCTAssertEqual(cost(Fixture.northbound, Fixture.continueNorth, Junction(signalized: true, crossedArterial: .arterial))[.unsignalledCrossing].amount, 0)
    }
    func testATurnBetweenSideStreetsCountsAsANearStop() {
        // Residential onto residential: the turn itself, plus threading the grid. Onto or off an arterial it is only a turn.
        let west = Fixture.edge(id: 1, from: 1, to: 2, way: 20), b = cost(Fixture.northbound, west)
        XCTAssertEqual(b[.turn].cost, 8)
        XCTAssertEqual(b[.sideStreetTurn].amount, 1)
        XCTAssertEqual(b[.sideStreetTurn].cost, 12)
        XCTAssertEqual(cost(Fixture.northbound, Fixture.eastArterial)[.sideStreetTurn].amount, 0)
        XCTAssertEqual(cost(Fixture.northbound, Fixture.continueNorth)[.sideStreetTurn].amount, 0)
        XCTAssertEqual(cost(Fixture.northbound, west, mode: .bike)[.sideStreetTurn].amount, 0)
        // Avoiding stops avoids these too; not minding turns does not make them free.
        let scale = FactorScale(.init([.stops: .avoid, .turns: .dontMind]), mode: .drive)!
        XCTAssertEqual(scale.stress(b), 12 * 3 + 8 * 0.3, accuracy: 0.001)
    }
    func testStopsAndHillStarts() {
        var approach = Fixture.northbound; approach.control = .stop; approach.approachGrade = 10
        let b = cost(approach, Fixture.continueNorth)
        XCTAssertEqual(b[.stopSign].cost, 15)
        XCTAssertEqual(b[.hillStop].cost, 30)
        approach.control = .allstop; approach.approachGrade = 2
        XCTAssertEqual(cost(approach, Fixture.continueNorth)[.allWayStop].cost, 20)
        XCTAssertEqual(cost(approach, Fixture.continueNorth)[.hillStop].amount, 0)
    }
    func testComplexJunctionAndFreewayEntry() {
        XCTAssertEqual(cost(Fixture.northbound, Fixture.continueNorth, Junction(legs: 5))[.complexJunction].cost, 40)
        var ramp = Fixture.continueNorth; ramp.highway = "motorway_link"
        XCTAssertEqual(cost(Fixture.northbound, ramp)[.freewayEntry].amount, 1)
    }
    func testWholeRouteFactors() {
        var b = Breakdown()
        StressModel.pathFactors(edges: [], stops: [0, 150, 300, 350, 2000], mode: .drive, into: &b)
        XCTAssertEqual(b[.stopAndGo].amount, 2, "Third and fourth stops within 400 m")
        func road(_ name: String, _ highway: String, _ meters: Double = 300) -> GraphEdge {
            var e = Fixture.edge(from: 0, to: 1, way: 1, highway: highway, meters: meters); e.name = name; return e
        }
        var hop = Breakdown()
        StressModel.pathFactors(edges: [road("A", "primary"), road("I-5", "motorway", 1500), road("B", "primary")], stops: [], mode: .drive, into: &hop)
        XCTAssertEqual(hop[.shortFreewayHop].amount, 1)
        // Real tag shapes: the county's freeways carry a ref and mostly no name (I 5, I 90, SR 520), ramps carry neither.
        func freeway(_ ref: String?, _ name: String = "", _ highway: String = "motorway") -> GraphEdge {
            var e = road(name, highway, 5000); e.ref = ref; return e
        }
        func switches(_ edges: [GraphEdge]) -> Double {
            var b = Breakdown(); StressModel.pathFactors(edges: edges, stops: [], mode: .drive, into: &b); return b[.freewayEntry].amount
        }
        var switched = Breakdown()
        StressModel.pathFactors(edges: [freeway("I 405"), freeway(nil, "", "motorway_link"), freeway("I 90")], stops: [], mode: .drive, into: &switched)
        XCTAssertEqual(switched[.freewayEntry].amount, 1, "freeway to freeway through a ramp is an entry, on refs alone")
        XCTAssertEqual(switched[.freewayEntry].cost, 30, "a starting guess, as for the surface entry")
        XCTAssertEqual(switches([freeway("I 90", "Lacey V. Murrow Memorial Bridge"), freeway("I 90"), freeway("I 90", "Mount Baker Ridge Tunnel")]), 0, "names change on one freeway, with no ramp")
        XCTAssertEqual(switches([freeway("I 90", "Lacey V. Murrow Memorial Bridge"), freeway(nil, "", "motorway_link"), freeway("I 90"), freeway("I 90", "Mount Baker Ridge Tunnel")]), 0,
                       "an auxiliary link on one freeway, with names changing around it, is not a switch")
        XCTAssertEqual(switches([freeway("I 5"), freeway(nil, "", "motorway_link"), freeway("I 5")]), 0, "off and back onto the same freeway")
        XCTAssertEqual(switches([freeway("I 5"), freeway(nil, "", "motorway_link"), freeway(nil), freeway("I 90")]), 1, "an untagged stretch between does not hide the switch")
        XCTAssertEqual(switches([freeway("I 5"), freeway(nil, "", "motorway_link"), freeway("I 405"), freeway(nil, "", "motorway_link"), freeway("SR 520")]), 2, "two switches in a row are two")
        XCTAssertEqual(switches([freeway("I 5"), freeway(nil, "", "motorway_link"), freeway("I 405"), freeway("I 405", "Name appears")]), 1, "a name on the second freeway is not a third")
        XCTAssertEqual(switches([road("Main", "primary"), freeway(nil, "", "motorway_link"), freeway("I 5")]), 0, "from a street the entry is charged elsewhere, not as a switch")
        var shortcut = Breakdown()
        StressModel.pathFactors(edges: [road("Main", "primary"), road("Elm", "residential"), road("Oak", "residential"), road("Main", "primary")],
                                stops: [], mode: .drive, into: &shortcut)
        XCTAssertEqual(shortcut[.cutThrough].amount, 1)
    }
    func testEstimatedSpeedsApplyOnlyWithoutAPostedLimit() {
        var untagged = Fixture.edge(from: 0, to: 1, way: 7, highway: "primary", meters: 1000)
        XCTAssertEqual(StressModel.seconds(untagged, mode: .drive), 1000 / (25 * 0.447_04), accuracy: 0.01, "no estimate: the class default, as in Seattle")
        XCTAssertEqual(untagged.roadClass, .arterial)
        untagged.estimatedMph = 35
        XCTAssertEqual(StressModel.seconds(untagged, mode: .drive), 1000 / (35 * 0.447_04), accuracy: 0.01)
        XCTAssertEqual(untagged.roadClass, .busy, "an untagged 35 mph estimate is busy, as a posted 35 is")
        XCTAssertNil(untagged.speedLimitMph, "an estimate is never a posted limit")
        untagged.maxspeed = "25 mph"
        XCTAssertEqual(StressModel.seconds(untagged, mode: .drive), 1000 / (25 * 0.447_04), accuracy: 0.01, "posted wins")
        XCTAssertEqual(untagged.roadClass, .arterial)
        var residential = Fixture.northbound; residential.estimatedMph = 25
        XCTAssertEqual(StressModel.levelOfTrafficStress(residential), 2)
        residential.estimatedMph = 30
        XCTAssertEqual(StressModel.levelOfTrafficStress(residential), 3)
    }
    func testBikeLevelOfTrafficStress() {
        var e = Fixture.westArterial
        XCTAssertEqual(StressModel.levelOfTrafficStress(e), 3)
        e.facility = "lane"; XCTAssertEqual(StressModel.levelOfTrafficStress(e), 2)
        e.lanes = 4; XCTAssertEqual(StressModel.levelOfTrafficStress(e), 3)
        e.facility = "none"; XCTAssertEqual(StressModel.levelOfTrafficStress(e), 4)
        e.facility = "track"; XCTAssertEqual(StressModel.levelOfTrafficStress(e), 1)
    }
    func testBikeSignalsCostMoreThanStopSigns() {
        var stop = Fixture.northbound, allWay = Fixture.northbound, signal = Fixture.northbound
        stop.control = .stop; allWay.control = .allstop; signal.control = .signal
        let s = cost(stop, Fixture.continueNorth, mode: .bike), a = cost(allWay, Fixture.continueNorth, mode: .bike)
        let l = cost(signal, Fixture.continueNorth, mode: .bike)
        XCTAssertEqual(s[.stopSign].cost, 10)
        XCTAssertEqual(a[.allWayStop].cost, 10)
        XCTAssertEqual(l[.signal].cost, 14)
        XCTAssertGreaterThan(l[.signal].cost, s[.stopSign].cost)
        XCTAssertEqual(StressModel.transitionSeconds(previous: signal, next: Fixture.continueNorth, turned: false, junction: Junction(), mode: .bike), 8,
                       "the time estimate is unchanged")
    }
    func testBikeClimbingAndUnknownSurface() {
        var flat = Fixture.northbound, hill = Fixture.northbound, none = NoRecord()
        hill.climb = 10
        XCTAssertGreaterThan(StressModel.exposure(hill, mode: .bike, arrivesAtRoad: false, into: &none), StressModel.exposure(flat, mode: .bike, arrivesAtRoad: false, into: &none))
        XCTAssertGreaterThan(StressModel.seconds(hill, mode: .bike), StressModel.seconds(flat, mode: .bike))
        flat.surface = nil
        var b = Breakdown(); _ = StressModel.exposure(flat, mode: .bike, arrivesAtRoad: false, into: &b)
        XCTAssertEqual(b[.unknownSurface].amount, 100, "Unknown is recorded as unknown, not as pavement")
    }
    func testWalkingCrossingsAndSidewalks() {
        var crossing = Fixture.edge(from: 0, to: 1, way: 30, highway: "footway"); crossing.footway = "crossing"
        func crossingCost(_ control: String?, _ road: RoadClass) -> Breakdown {
            crossing.crossing = Crossing(control: control, road: road)
            var b = Breakdown(); _ = StressModel.exposure(crossing, mode: .walk, arrivesAtRoad: true, into: &b); return b
        }
        XCTAssertEqual(crossingCost("unmarked", .busy)[.unmarkedCrossing].cost, 180)
        XCTAssertEqual(crossingCost("marked", .arterial)[.markedCrossing].cost, 45)
        XCTAssertEqual(crossingCost("signal", .busy)[.signalCrossing].cost, 10)
        XCTAssertEqual(crossingCost("unmarked", .local)[.sideStreetCrossing].cost, 3)
        var b = Breakdown(); _ = StressModel.exposure(crossing, mode: .walk, arrivesAtRoad: false, into: &b)
        XCTAssertTrue(b.tallies.isEmpty, "A crossing split in two is counted once, on the half that reaches the road")
        var road = Fixture.westArterial; road.sidewalk = "no"
        var r = Breakdown(); _ = StressModel.exposure(road, mode: .walk, arrivesAtRoad: false, into: &r)
        XCTAssertEqual(r[.noSidewalk].cost, 40, accuracy: 0.001)
    }
    func testDriveTimesRunAtPostedSpeedAndChargeJunctionsOnce() {
        var arterial = Fixture.westArterial; arterial.meters = 1000; arterial.maxspeed = "25 mph"
        XCTAssertEqual(StressModel.seconds(arterial, mode: .drive), 1000 / (25 * 0.447_04), accuracy: 0.01, "posted limit, no urban factor")
        var unposted = Fixture.northbound; unposted.meters = 1000
        XCTAssertEqual(StressModel.seconds(unposted, mode: .drive), 1000 / (20 * 0.447_04), accuracy: 0.01, "residential default is 20 mph")
        var freeway = Fixture.edge(from: 0, to: 1, way: 5, highway: "motorway", meters: 1000); freeway.maxspeed = "60 mph"
        XCTAssertEqual(StressModel.seconds(freeway, mode: .drive), 1000 / (60 * 0.447_04), accuracy: 0.01, "a posted 60 is driven at 60")
        freeway.maxspeed = "70 mph"
        XCTAssertEqual(StressModel.seconds(freeway, mode: .drive), 1000 / (StressModel.driveTopMph * 0.447_04), accuracy: 0.01, "never faster than the router's A* bound")
        var ramp = Fixture.edge(from: 0, to: 1, way: 6, highway: "motorway_link", meters: 1000); ramp.maxspeed = "60 mph"
        XCTAssertEqual(StressModel.seconds(ramp, mode: .drive), 1000 / (40 * 0.447_04), accuracy: 0.01, "a ramp that inherits the freeway's limit is capped at 40")
        ramp.maxspeed = "25 mph"
        XCTAssertEqual(StressModel.seconds(ramp, mode: .drive), 1000 / (25 * 0.447_04), accuracy: 0.01, "a slower tagged ramp keeps its limit")
        var signal = Fixture.northbound; signal.control = .signal
        let plain = Junction(legs: 4), straight = StressModel.transitionSeconds(previous: signal, next: Fixture.continueNorth, turned: false, junction: plain, mode: .drive)
        XCTAssertEqual(straight, 15)
        XCTAssertEqual(StressModel.transitionSeconds(previous: signal, next: Fixture.westArterial, turned: true, junction: plain, mode: .drive), 45, "a left at a light")
        XCTAssertEqual(StressModel.transitionSeconds(previous: signal, next: Fixture.eastArterial, turned: true, junction: plain, mode: .drive), 20, "a right at a light")
        XCTAssertEqual(StressModel.transitionSeconds(previous: Fixture.northbound, next: Fixture.westArterial, turned: true, junction: Junction(legs: 3), mode: .drive), 5,
                       "only a light holds a left")
        for (control, seconds) in [(TrafficControl.stop, 8.0), (.allstop, 10), (.yield, 3)] {
            var controlled = Fixture.northbound; controlled.control = control
            XCTAssertEqual(StressModel.transitionSeconds(previous: controlled, next: Fixture.continueNorth, turned: false, junction: plain, mode: .drive), seconds,
                           "\(control)")
        }
        XCTAssertEqual(StressModel.transitionSeconds(previous: Fixture.northbound, next: Fixture.continueNorth, turned: false, junction: plain, mode: .drive), 3,
                       "an unsigned cross street on a local street costs a look")
        XCTAssertEqual(StressModel.transitionSeconds(previous: Fixture.northbound, next: Fixture.continueNorth, turned: false, junction: Junction(legs: 3), mode: .drive), 0)
        XCTAssertEqual(StressModel.transitionSeconds(previous: Fixture.westArterial, next: Fixture.eastArterial, turned: false, junction: plain, mode: .drive), 0,
                       "arterials have the right of way")
    }
    func testTimesArePositiveAndHillsSlowWalking() {
        var hill = Fixture.northbound; hill.climb = 10
        for mode in TravelMode.allCases { XCTAssertGreaterThan(StressModel.seconds(Fixture.northbound, mode: mode), 0) }
        XCTAssertEqual(StressModel.seconds(hill, mode: .walk) - StressModel.seconds(Fixture.northbound, mode: .walk), 25, accuracy: 0.001)
    }
    func testReasonsSayBenefitsAndTradeoffsWithDisplayedMinutes() {
        var f = RouteMetrics(), c = RouteMetrics()
        f.seconds = 10.9 * 60; c.seconds = 12.1 * 60; f.meters = 3000; c.meters = 3200
        f.breakdown.add(.unsignalledLeft, amount: 2, cost: 240); f.breakdown.add(.turn, amount: 3, cost: 24)
        c.breakdown.add(.turn, amount: 4, cost: 32); c.breakdown.add(.residential, amount: 600, cost: 18)
        let place = Place(id: "a", name: "A", lat: 47.64, lon: -122.35, category: "test")
        let comparison = RouteComparison(request: .init(origin: place, destination: place, mode: .drive, extraMinutes: 5),
            fastest: Route(edgeIDs: [1], coordinates: [], metrics: f, streetNames: []), calmer: Route(edgeIDs: [2], coordinates: [], metrics: c, streetNames: []),
            candidateCount: 2, originSnapMeters: 0, destinationSnapMeters: 0, snappedOrigin: place.coordinate, snappedDestination: place.coordinate)
        XCTAssertEqual(comparison.reasons, ["2 fewer left turns across traffic without a signal", "Tradeoff: 0.4 mi more on residential streets", "Tradeoff: 1 more turn"])
        XCTAssertEqual(comparison.extraTimeLabel, "+2 min", "11 min and 13 min cards must read +2, not +1")
    }
}

final class RouterTests: XCTestCase {
    func testJunctionSeesTheArterialBeingCrossed() {
        let router = NativeRouter(graph: Fixture.graph())
        let j = router.junction(at: 1, previous: Fixture.northbound, next: Fixture.continueNorth)
        XCTAssertEqual(j.crossedArterial, .arterial)
        XCTAssertEqual(j.legs, 4)
    }
    func testNoTurnRestrictionAppliesOnlyToItsMode() {
        let r = TurnRestriction(via: 1, fromWay: 10, toWay: 20, kind: "no_left_turn", mode: .drive, osmID: 99)
        let router = NativeRouter(graph: Fixture.graph(restrictions: [r]))
        XCTAssertFalse(router.allowed(previous: Fixture.northbound, next: Fixture.westArterial, mode: .drive))
        XCTAssertTrue(router.allowed(previous: Fixture.northbound, next: Fixture.westArterial, mode: .bike))
    }
    func testOnlyTurnRestrictionBlocksOtherWays() {
        let r = TurnRestriction(via: 1, fromWay: 10, toWay: 21, kind: "only_right_turn", mode: .drive, osmID: 99)
        XCTAssertFalse(NativeRouter(graph: Fixture.graph(restrictions: [r])).allowed(previous: Fixture.northbound, next: Fixture.westArterial, mode: .drive))
    }
    func testNoImmediateUTurn() {
        let back = Fixture.edge(id: 4, from: 1, to: 0, way: 10)
        XCTAssertFalse(NativeRouter(graph: Fixture.graph()).allowed(previous: Fixture.northbound, next: back, mode: .drive))
    }
    func testMissingGraphIsRejected() {
        XCTAssertThrowsError(try StreetGraph(bounds: [], nodes: [], edges: [], restrictions: [], places: []).validate())
    }
    func testOutsideCoverageSamePlaceAndBudgetAreExplicitErrors() {
        let router = NativeRouter(graph: Fixture.graph())
        let a = Place(id: "a", name: "A", lat: 47.64, lon: -122.36, category: "test")
        let outside = Place(id: "b", name: "B", lat: 48, lon: -122.35, category: "test")
        XCTAssertThrowsError(try router.compute(.init(origin: a, destination: outside, mode: .drive, extraMinutes: 5))) { XCTAssertEqual($0 as? RoutingError, .outsideCoverage) }
        XCTAssertThrowsError(try router.compute(.init(origin: outside, destination: a, mode: .drive, extraMinutes: 5))) { XCTAssertEqual($0 as? RoutingError, .startOutsideCoverage) }
        XCTAssertEqual(RoutingError.startOutsideCoverage.errorDescription, "Your start is outside the area PeopleMaps covers. Choose a start inside Seattle's offline map.")
        XCTAssertThrowsError(try router.compute(.init(origin: a, destination: a, mode: .drive, extraMinutes: 5))) { XCTAssertEqual($0 as? RoutingError, .samePlace) }
        XCTAssertThrowsError(try router.compute(.init(origin: a, destination: a, mode: .drive, extraMinutes: -1))) { XCTAssertEqual($0 as? RoutingError, .invalidBudget) }
    }
}

/// A stop that snaps to a stretch only a banned turn leads into or out of. Nodes: 0 south, 1 the junction, 4 east.
/// Way 10 joins 0 and 1, way 21 joins 1 and 4, both two-way. Nothing else connects them.
final class SnapRetryTests: XCTestCase {
    private func graph(_ restrictions: [TurnRestriction]) -> StreetGraph {
        func e(_ id: Int, _ from: Int, _ to: Int, _ way: Int64, _ meters: Double) -> GraphEdge { Fixture.edge(id: id, from: from, to: to, way: way, meters: meters) }
        return StreetGraph(bounds: [47.6, -122.4, 47.7, -122.3],
                           nodes: Fixture.points.enumerated().map { GraphNode(osm: Int64($0.offset), lat: $0.element.lat, lon: $0.element.lon) },
                           edges: [e(0, 0, 1, 10, 111), e(1, 1, 0, 10, 111), e(2, 1, 4, 21, 150), e(3, 4, 1, 21, 150)],
                           restrictions: restrictions, places: [])
    }
    private let south = Place(id: "south", name: "South", lat: Fixture.points[0].lat, lon: Fixture.points[0].lon, category: "test")
    private let east = Place(id: "east", name: "East", lat: Fixture.points[4].lat, lon: Fixture.points[4].lon, category: "test")

    func testDestinationReachableOnlyThroughABannedTurnFallsBackToTheNextNode() throws {
        let ban = TurnRestriction(via: 1, fromWay: 10, toWay: 21, kind: "no_right_turn", mode: .drive, osmID: 1)
        let router = NativeRouter(graph: graph([ban]))
        XCTAssertThrowsError(try router.compute(.init(origin: south, destination: east, mode: .drive, extraMinutes: 0), cancel: CancelFlag(), snapLimit: 1)) {
            XCTAssertEqual($0 as? RoutingError, .noConnection)
        }
        let result = try router.compute(.init(origin: south, destination: east, mode: .drive, extraMinutes: 0))
        XCTAssertEqual(result.snappedDestination, Fixture.points[1], "the junction is the nearest node from which the destination can be reached")
        XCTAssertGreaterThan(result.destinationSnapMeters, 100)
        XCTAssertEqual(result.fastest.edgeIDs, [0])
        XCTAssertEqual(try router.compute(.init(origin: south, destination: east, mode: .bike, extraMinutes: 0)).snappedDestination, Fixture.points[4], "the ban is drive only")
    }
    func testStartThatCannotLeaveThroughABannedTurnFallsBackToTheNextNode() throws {
        let ban = TurnRestriction(via: 1, fromWay: 21, toWay: 10, kind: "no_left_turn", mode: .drive, osmID: 2)
        let router = NativeRouter(graph: graph([ban]))
        XCTAssertThrowsError(try router.compute(.init(origin: east, destination: south, mode: .drive, extraMinutes: 0), cancel: CancelFlag(), snapLimit: 1)) {
            XCTAssertEqual($0 as? RoutingError, .noConnection)
        }
        // East can't get to South, but it can get to the junction, 111 m from South: the nearest pair that connects.
        let result = try router.compute(.init(origin: east, destination: south, mode: .drive, extraMinutes: 0))
        XCTAssertEqual([result.snappedOrigin, result.snappedDestination], [Fixture.points[4], Fixture.points[1]])
        XCTAssertEqual(result.fastest.edgeIDs, [3])
    }
}

/// Against the real bundled Seattle data.
final class SeattleTests: XCTestCase {
    private static let graph = try! StreetGraph.bundled()
    private static let router = NativeRouter(graph: graph)
    private func place(_ id: String) throws -> Place { try XCTUnwrap(Self.graph.places.first { $0.id == id }) }

    /// A reroute on the move carries on along the street being driven: the route begins with the edge under the car, in its
    /// direction, and the turn out of it is never back the way it came.
    func testARouteAskedForOnTheMoveContinuesAlongTheStreetBeingDriven() throws {
        let kerry = try place("way/1330250100"), gasWorks = try place("way/50786465")
        let base = try Self.router.compute(.init(origin: kerry, destination: gasWorks, mode: .drive, extraMinutes: 0)).fastest
        // A two-way block of at least 60 m, some way into the trip.
        let edge = try XCTUnwrap(base.edges.dropFirst(5).first { e in
            e.meters >= 60 && e.coordinates.count == 2 && Self.graph.edges.contains { $0.from == e.to && $0.to == e.from && $0.modes.contains(.drive) }
        })
        let a = edge.coordinates[0], b = edge.coordinates[1]
        let here = Place(id: "current-location", name: "Current location", lat: (a.lat + b.lat) / 2, lon: (a.lon + b.lon) / 2, category: "gps")
        let along = RouteLine.bearing(a, b)
        let onward = try Self.router.compute(.init(origin: here, destination: gasWorks, mode: .drive, extraMinutes: 5, heading: along))
        XCTAssertEqual(onward.fastest.edgeIDs.first, edge.id)
        XCTAssertEqual(onward.calmer?.edgeIDs.first ?? edge.id, edge.id)
        XCTAssertLessThan(onward.originSnapMeters, 5)
        XCTAssertEqual(onward.snappedOrigin, a)
        // Facing the other way, the route starts with the same block driven the other way, and does not turn straight back.
        let back = try Self.router.compute(.init(origin: here, destination: gasWorks, mode: .drive, extraMinutes: 0, heading: (along + 180).truncatingRemainder(dividingBy: 360))).fastest
        XCTAssertEqual(back.edges.first?.from, edge.to); XCTAssertEqual(back.edges.first?.to, edge.from)
        XCTAssertNotEqual(back.edges.dropFirst().first?.to, edge.to)
        // Walking ignores the heading, and so does a fix on no street.
        let walk = try Self.router.compute(.init(origin: here, destination: gasWorks, mode: .walk, extraMinutes: 0, heading: along))
        XCTAssertEqual(walk.fastest.edgeIDs, try Self.router.compute(.init(origin: here, destination: gasWorks, mode: .walk, extraMinutes: 0)).fastest.edgeIDs)
        XCTAssertNil(Self.router.leadEdge(at: here.coordinate, heading: along + 90, mode: .drive))
    }

    func testARerouteOnTheDestinationsOwnBlockEndsThere() throws {
        var checked = 0
        for edge in Self.graph.edges where edge.meters > 80 && edge.meters < 200 && edge.modes.contains(.drive) && !edge.isHighway {
            // Named by its own node, so the block being driven ends exactly at the nearest place to stop.
            let end = Self.graph.nodes[edge.to].coordinate
            let door = Place(id: "door", name: "Door", lat: end.lat, lon: end.lon, category: "gps")
            guard let at = RouteLine.split(edge.coordinates, atMeters: edge.meters / 3).ahead.first,
                  let heading = RouteLine.nearest(edge.coordinates, to: at)?.bearing,
                  Self.router.leadEdge(at: at, heading: heading, mode: .drive)?.edge == edge.id,
                  try Self.router.snapCandidates(door, mode: .drive, departing: false).first?.node == edge.to else { continue }
            let here = Place(id: "current-location", name: "Current location", lat: at.lat, lon: at.lon, category: "gps")
            for carryOn in [0, 80.0] {
                let c = try Self.router.compute(.init(origin: here, destination: door, mode: .drive, extraMinutes: 5, heading: heading, carryOnMeters: carryOn))
                XCTAssertEqual(c.fastest.edgeIDs, [edge.id])
                XCTAssertNil(c.calmer)
            }
            checked += 1
            if checked == 5 { break }
        }
        XCTAssertEqual(checked, 5)
    }

    func testARerouteFarIntoALongRoadStaysOnIt() throws {
        // More than 400 m past the road's first node, where a look around the car does not reach it.
        let edge = try XCTUnwrap(Self.graph.edges.first { e in
            e.meters > 700 && e.modes.contains(.drive) && Self.router.leadEdge(at: e.coordinates[0], heading: RouteLine.bearing(e.coordinates[0], e.coordinates[1]), mode: .drive) != nil
        })
        let at = try XCTUnwrap(RouteLine.split(edge.coordinates, atMeters: edge.meters * 0.8).ahead.first)
        XCTAssertGreaterThan(at.distance(to: edge.coordinates[0]), 400)
        let heading = try XCTUnwrap(RouteLine.nearest(edge.coordinates, to: at)).bearing
        XCTAssertEqual(Self.router.leadEdge(at: at, heading: heading, mode: .drive)?.edge, edge.id)
    }

    func testThePlanOfARerouteOnTheMoveStartsAtTheCar() throws {
        let base = try Self.router.compute(.init(origin: try place("way/1330250100"), destination: try place("way/50786465"), mode: .drive, extraMinutes: 0)).fastest
        let whole = base.navigationPlan(mode: .drive), length = base.edgeMeters[0]
        let at = try XCTUnwrap(RouteLine.split(base.coordinates, atMeters: length / 2).ahead.first)
        let heading = try XCTUnwrap(RouteLine.nearest(base.coordinates, to: at, toMeters: length)).bearing
        let plan = whole.starting(at: at, heading: heading, edgeMeters: length)
        XCTAssertLessThan(plan.steps[0].coordinates[0].distance(to: at), 2)
        XCTAssertEqual(whole.meters - plan.meters, length / 2, accuracy: 3)
        XCTAssertEqual(whole.steps[0].meters - plan.steps[0].meters, length / 2, accuracy: 3)
        XCTAssertLessThan(plan.seconds, whole.seconds)
        XCTAssertEqual(plan.steps.count, whole.steps.count)
        XCTAssertEqual(whole.starting(at: Coordinate(lat: at.lat + 0.01, lon: at.lon), heading: heading, edgeMeters: length).meters, whole.meters, "Not beside the first edge: unchanged")
        XCTAssertEqual(whole.starting(at: at, heading: heading + 180, edgeMeters: length).meters, whole.meters, "Travelling the other way: unchanged")
    }

    func testARerouteCarriesStraightOnBeforeItsFirstTurn() throws {
        let gasWorks = try place("way/50786465")
        // A block some route turns off at the end of, though the street goes on.
        var found: GraphEdge?
        for id in ["way/1330250100", "way/37058377", "way/37056567", "way/180889485", "node/1783136676"] where found == nil {
            let base = try Self.router.compute(.init(origin: try place(id), destination: gasWorks, mode: .drive, extraMinutes: 0)).fastest
            found = zip(base.edges, base.edges.dropFirst()).first { e, n in
                e.coordinates.count == 2 && e.meters >= 30 && StressModel.isTurn(previous: e, next: n) && e.coordinates[0].distance(to: gasWorks.coordinate) > 1_000
                    && Self.router.carryOn(from: e.id, at: e.coordinates[0], meters: 200, mode: .drive, stoppingAt: []).count > 1
            }?.0
        }
        let edge = try XCTUnwrap(found), a = edge.coordinates[0], b = edge.coordinates[1]
        let here = Place(id: "current-location", name: "Current location", lat: (a.lat + b.lat) / 2, lon: (a.lon + b.lon) / 2, category: "gps")
        let heading = RouteLine.bearing(a, b)
        let path = Self.router.carryOn(from: edge.id, at: here.coordinate, meters: 200, mode: .drive, stoppingAt: [])
        XCTAssertGreaterThan(path.count, 1)
        for (p, n) in zip(path, path.dropFirst()) {
            XCTAssertEqual(Self.graph.edges[p].to, Self.graph.edges[n].from)
            XCTAssertFalse(StressModel.isTurn(previous: Self.graph.edges[p], next: Self.graph.edges[n]))
        }
        let c = try Self.router.compute(.init(origin: here, destination: gasWorks, mode: .drive, extraMinutes: 5, heading: heading, carryOnMeters: 200))
        for route in [c.fastest, c.calmer].compactMap({ $0 }) {
            XCTAssertEqual(Array(route.edgeIDs.prefix(path.count)), path)
            for (p, n) in zip(route.edges, route.edges.dropFirst()) { XCTAssertTrue(Self.router.allowed(previous: p, next: n, mode: .drive)) }
        }
        XCTAssertEqual(Self.router.carryOn(from: edge.id, at: here.coordinate, meters: 200, mode: .drive, stoppingAt: [edge.to]), [edge.id], "A destination is not driven past")
    }

    func testRoutesAreContinuousLegalAndWithinBudgetInEveryMode() throws {
        let (g, router) = (Self.graph, Self.router)
        for mode in TravelMode.allCases {
            let result = try router.compute(.init(origin: try place("way/37056567"), destination: try place("relation/1047789"), mode: mode, extraMinutes: 5))
            for route in [result.fastest, result.calmer].compactMap({ $0 }) {
                XCTAssertGreaterThan(route.metrics.meters, 1000)
                XCTAssertLessThanOrEqual(route.metrics.seconds, result.fastest.metrics.seconds + 300.000001)
                for (first, second) in zip(route.edgeIDs, route.edgeIDs.dropFirst()) {
                    XCTAssertEqual(g.edges[first].to, g.edges[second].from)
                    XCTAssertTrue(router.allowed(previous: g.edges[first], next: g.edges[second], mode: mode))
                }
                XCTAssertTrue(route.edgeIDs.allSatisfy { g.edges[$0].modes.contains(mode) })
            }
            if let calmer = result.calmer { XCTAssertLessThan(calmer.metrics.stress, result.fastest.metrics.stress) }
        }
    }
    func testWalkersUseMappedSidewalksNotTheRoadBesideThem() {
        // Only roads explicitly tagged open to pedestrians remain walkable beside their mapped sidewalks.
        let walkableRoads = Self.graph.edges.filter { $0.modes.contains(.walk) && $0.isRoad }
        XCTAssertLessThan(Double(walkableRoads.filter { $0.sidewalk == "separate" }.count), Double(walkableRoads.count) * 0.02)
        XCTAssertTrue(Self.graph.edges.contains { $0.footway == "sidewalk" && $0.besideRoad == .busy })
    }
    func testBridgesAreNotAtWaterLevel() {
        let aurora = Self.graph.edges.filter { $0.name == "Aurora Avenue North" && $0.meters > 500 }
        XCTAssertFalse(aurora.isEmpty)
        XCTAssertTrue(aurora.allSatisfy { Self.graph.nodes[$0.from].z > 30 && Self.graph.nodes[$0.to].z > 30 })
    }
    func testPlaceSearchIsBoundedAndCaseInsensitive() {
        XCTAssertEqual(Self.graph.search("gAs WoRkS").first?.name, "Gas Works Park")
        XCTAssertTrue(Self.graph.search("unfindableXYZ").isEmpty)
        XCTAssertTrue(Self.graph.places.allSatisfy { Self.graph.coverage.contains($0.coordinate) })
    }
    func testSearchRanksPrefixThenWordThenContainsThenCategory() {
        let park = Self.graph.search("park")
        XCTAssertTrue(park.first?.shortName.lowercased().hasPrefix("park") == true)
        let gas = park.firstIndex { $0.name == "Gas Works Park" }
        XCTAssertNotNil(gas)
        XCTAssertGreaterThan(gas ?? 0, 0)
        XCTAssertEqual(Self.graph.search("gas").first?.name, "Gas Works Park")
        XCTAssertEqual(Self.graph.search("cafe").first?.category, "cafe", "category matches come after name matches")
        let words = park.prefix(while: { $0.shortName.lowercased().hasPrefix("park") }).map(\.shortName)
        XCTAssertEqual(words, words.sorted { $0.lowercased() < $1.lowercased() }, "ties are alphabetical")
        XCTAssertEqual(Self.graph.search("CAFÉ").count, Self.graph.search("cafe").count)
    }
    func testMuseumSnapsToConnectedNetworkInEveryMode() throws {
        for mode in TravelMode.allCases {
            let c = try Self.router.compute(.init(origin: try place("way/37058377"), destination: try place("way/160545994"), mode: mode, extraMinutes: 2))
            XCTAssertLessThan(c.destinationSnapMeters, 100)
            XCTAssertGreaterThan(c.fastest.metrics.meters, 3000)
        }
    }
    func testTenMinuteLimitDoesNotPayForScrapsOnALongDrive() throws {
        let a = try place("node/1783136676"), b = try place("relation/7406606")
        let five = try Self.router.compute(.init(origin: a, destination: b, mode: .drive, extraMinutes: 5))
        let ten = try Self.router.compute(.init(origin: a, destination: b, mode: .drive, extraMinutes: 10))
        XCTAssertNotNil(ten.calmer)
        XCTAssertEqual(ten.calmer?.edgeIDs, five.calmer?.edgeIDs, "A candidate 3.5 minutes slower for 20 less stress must not win")
    }
    func testFremontToCapitolHillDriveOffersACalmerRouteAtTheDefaultLimit() throws {
        let c = try Self.router.compute(.init(origin: try place("way/37058377"), destination: try place("way/37057155"), mode: .drive, extraMinutes: 10))
        let calmer = try XCTUnwrap(c.calmer)
        XCTAssertLessThan(calmer.metrics.stress, c.fastest.metrics.stress * 0.7)
        XCTAssertLessThanOrEqual(c.extraSeconds, 600)
    }
    /// Once DIY Tea Lab to Lassi and Spice; on the all-Seattle fixture that trip shares only 71% and a scanned pair stands in
    /// (scanned again when turns between side streets began to count).
    func testNearlyIdenticalCalmerDriveRouteIsStillOffered() throws {
        let c = try Self.router.compute(.init(origin: try place("way/180889485"), destination: try place("node/2327596805"), mode: .drive, extraMinutes: 10))
        let calmer = try XCTUnwrap(c.calmer, "Most of its length is shared with the fastest route, and it is still the calmer choice")
        XCTAssertLessThan(calmer.metrics.stress, c.fastest.metrics.stress * 0.7)
        XCTAssertLessThan(c.extraSeconds, 60)
        let shared = Set(c.fastest.edgeIDs)
        let sharedMeters = zip(calmer.edgeIDs, calmer.edgeMeters).filter { shared.contains($0.0) }.reduce(0) { $0 + $1.1 }
        XCTAssertGreaterThan(sharedMeters / calmer.metrics.meters, 0.9)
    }
    func testNoExtraTimeSaysNothingElseWasChecked() throws {
        let c = try Self.router.compute(.init(origin: try place("way/37056567"), destination: try place("relation/1047789"), mode: .drive, extraMinutes: 0))
        XCTAssertNil(c.calmer)
        XCTAssertEqual(c.noCalmer, .notChecked)
        XCTAssertEqual(c.reasons, [NoCalmerFinding.notChecked.detail])
    }
    func testComputeReportsWhatItFound() throws {
        let kerry = try place("way/1330250100"), gasWorks = try place("way/50786465")
        let bike = try Self.router.compute(.init(origin: kerry, destination: gasWorks, mode: .bike, extraMinutes: 5))
        XCTAssertNil(bike.calmer)
        XCTAssertEqual(bike.noCalmer, .clearlyCalmerTakesLonger(limitMinutes: 5))
        let longer = try Self.router.compute(.init(origin: kerry, destination: gasWorks, mode: .bike, extraMinutes: 10))
        XCTAssertNotNil(longer.calmer, "The route the 5 minute message points at")
        let drive = try Self.router.compute(.init(origin: try place("node/12955400411"), destination: try place("way/445746568"), mode: .drive, extraMinutes: 10))
        XCTAssertNil(drive.calmer)
        XCTAssertEqual(drive.noCalmer, .tooLittleGain)
    }
    func testCancelledSearchStopsBeforeReturning() async throws {
        let request = RouteRequest(origin: try place("node/693337509"), destination: try place("relation/1047789"), mode: .walk, extraMinutes: 10)
        let router = Self.router
        let task = Task { try await router.compare(request) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled routing returned a route") }
        catch { XCTAssertTrue(error is CancellationError) }
    }
}

final class GzipTests: XCTestCase {
    /// Python's gzip with a file name in the header (FNAME flag), so the header walk is exercised.
    private static let sample = Data(hexString: "1f8b08080000000000ff63616c6d2e747874004b4eccc94d2d52282e294a4d2d29e64ac6cb05009f3bb6342d000000")
    func testInflatesGzipWithFileName() {
        XCTAssertEqual(Self.sample.gunzipped(), Data(String(repeating: "calmer streets\n", count: 3).utf8))
    }
    func testRejectsTruncatedOrPlainData() {
        XCTAssertNil(Self.sample.dropLast(12).gunzipped())
        XCTAssertNil(Data("{\"schemaVersion\":2}".utf8).gunzipped())
    }
}

private extension Data {
    init(hexString: String) {
        var bytes = [UInt8](), chars = Array(hexString)
        for i in stride(from: 0, to: chars.count, by: 2) { bytes.append(UInt8(String(chars[i...i + 1]), radix: 16)!) }
        self.init(bytes)
    }
}
