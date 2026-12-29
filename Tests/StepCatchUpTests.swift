import XCTest
@testable import PeoplemapsCore

final class StepCatchUpTests: XCTestCase {
    private let ends = [200.0, 500, 900]

    func testTwoFixesPastAStepsEndMoveOnThenOneStepPerFixUntilCaughtUp() {
        var c = StepCatchUp()
        XCTAssertFalse(c.shouldAdvance(ends: ends, step: 0, along: 600, off: 4, accuracy: 35, turn: 3))
        XCTAssertTrue(c.shouldAdvance(ends: ends, step: 0, along: 612, off: 4, accuracy: 35, turn: 3))
        XCTAssertTrue(c.shouldAdvance(ends: ends, step: 1, along: 624, off: 4, accuracy: 35, turn: 3))
        XCTAssertFalse(c.shouldAdvance(ends: ends, step: 2, along: 636, off: 4, accuracy: 35, turn: 3), "On the step being travelled")
    }

    func testAFixOffTheRouteGoingAnotherWayOrTooVagueSaysNothing() {
        var c = StepCatchUp()
        for _ in 0..<3 {
            XCTAssertFalse(c.shouldAdvance(ends: ends, step: 0, along: 260, off: 40, accuracy: 5, turn: 0))
            XCTAssertFalse(c.shouldAdvance(ends: ends, step: 0, along: 260, off: 4, accuracy: 5, turn: 90))
            XCTAssertFalse(c.shouldAdvance(ends: ends, step: 0, along: 260, off: 4, accuracy: 5, turn: nil), "No direction: it may be a later leg passing by")
            XCTAssertFalse(c.shouldAdvance(ends: ends, step: 0, along: 260, off: 4, accuracy: 80, turn: 0))
            XCTAssertFalse(c.shouldAdvance(ends: ends, step: 0, along: 215, off: 4, accuracy: 5, turn: 0), "Just past the end, the engine is about to")
        }
    }

    func testItNeverMovesOnToTheArrival() {
        var c = StepCatchUp()
        for _ in 0..<3 { XCTAssertFalse(c.shouldAdvance(ends: ends, step: 2, along: 960, off: 4, accuracy: 5, turn: 0)) }
    }
}
