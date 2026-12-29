import XCTest
@testable import PeoplemapsCore

final class CarryOnTests: XCTestCase {
    func testEachTurnPassedUpInARowDoublesTheDistance() {
        var c = CarryOn()
        XCTAssertEqual(c.meters(speed: 12, travelled: 900, firstTurn: 200, toDestination: 9_000), 96, "Leaving well after the first turn passes nothing up")
        XCTAssertEqual(c.meters(speed: 12, travelled: 120, firstTurn: 100, toDestination: 9_000), 192)
        XCTAssertEqual(c.meters(speed: 12, travelled: 120, firstTurn: 100, toDestination: 9_000), 384)
        XCTAssertEqual(c.passedUp, 2)
        XCTAssertEqual(c.meters(speed: 12, travelled: 900, firstTurn: 100, toDestination: 9_000), 96, "A route followed past its first turn starts over")
    }

    func testOnlyATurnThatWasReachedIsPassedUp() {
        var c = CarryOn()
        XCTAssertEqual(c.meters(speed: 12, travelled: 300, firstTurn: 2_000, toDestination: 9_000), 96, "Turning off long before the first turn passes nothing up")
        XCTAssertEqual(c.meters(speed: 12, travelled: 0, firstTurn: 50, reached: false, toDestination: 9_000), 96, "Nor does a route never reached")
        XCTAssertEqual(c.passedUp, 0)
    }

    func testDistanceHasAFloorACapAndNeverPassesADestination() {
        var c = CarryOn()
        XCTAssertEqual(c.meters(speed: 4, travelled: 900, firstTurn: 0, toDestination: 9_000), CarryOn.minimumMeters)
        XCTAssertEqual(c.meters(speed: 12, travelled: 900, firstTurn: 0, toDestination: 200), 50, "A quarter of the way left")
        var last = 0.0
        for _ in 0..<12 { last = c.meters(speed: 25, travelled: 100, firstTurn: 100, toDestination: 90_000) }
        XCTAssertEqual(last, CarryOn.maximumMeters)
    }
}
