import XCTest
@testable import PeoplemapsCore

final class BackgroundRestTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000), parked = Coordinate(lat: 47.62, lon: -122.35)

    func testAParkedCarRestsAfterHalfAnHour() {
        var rest = BackgroundRest()
        for minute in 0..<30 {
            let drift = Coordinate(lat: parked.lat + (minute % 2 == 0 ? 0 : 0.0003), lon: parked.lon)
            XCTAssertFalse(rest.shouldRest(drift, at: start + Double(minute) * 60))
        }
        XCTAssertTrue(rest.shouldRest(parked, at: start + 1800))
    }

    func testMovingOnStartsTheWaitAgain() {
        var rest = BackgroundRest()
        XCTAssertFalse(rest.shouldRest(parked, at: start))
        let away = Coordinate(lat: parked.lat + 0.002, lon: parked.lon)
        XCTAssertFalse(rest.shouldRest(away, at: start + 1790), "a long jam that moves")
        XCTAssertFalse(rest.shouldRest(away, at: start + 1810))
        XCTAssertTrue(rest.shouldRest(away, at: start + 1790 + 1800))
    }
}
