import XCTest
import CoreLocation

final class LayoutUITests: PeoplemapsUITestCase {
    /// AX3 text with long street names: the "Then:" row stays inside the banner, above the calm chip, and the current
    /// instruction is fully on screen.
    @MainActor func testGuidanceBannerHoldsLongNamesAtAX3() {
        let app = launch(simulateRoute: true, extra: ["--long-street-names", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        app.buttons["start-navigation"].tap()
        let instruction = app.staticTexts["guidance-instruction"]
        XCTAssertTrue(instruction.waitForExistence(timeout: 10))
        let then = app.descendants(matching: .any)["guidance-then"]
        XCTAssertTrue(then.waitForExistence(timeout: 5))
        let card = app.descendants(matching: .any)["guidance-card"].frame
        XCTAssertTrue(instruction.label.contains("Extension"), instruction.label)
        XCTAssertGreaterThanOrEqual(then.frame.minY, instruction.frame.maxY - 1, "Then row overprints the instruction")
        XCTAssertLessThanOrEqual(then.frame.maxY, card.maxY + 1, "Then row spills out of the banner")
        let chip = app.descendants(matching: .any)["guidance-calm-note"]
        if chip.exists { XCTAssertGreaterThanOrEqual(chip.frame.minY, card.maxY - 1, "Calm chip overlaps the banner") }
        capture("guidance-ax3-banner", app: app)
    }
    /// AX5 arrival: Done stays on screen, the summary shows in full and the rest scrolls.
    @MainActor func testArrivalCardFitsAtAX5() {
        let app = launch(simulateRoute: true, fast: true, extra: ["--long-street-names", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        app.buttons["start-navigation"].tap()
        let arrived = app.staticTexts["guidance-arrived"]
        XCTAssertTrue(arrived.waitForExistence(timeout: 150), "Never arrived")
        let window = app.windows.firstMatch.frame
        let done = app.buttons["done-navigation"]
        XCTAssertTrue(done.isHittable)
        XCTAssertLessThanOrEqual(done.frame.maxY, window.maxY)
        XCTAssertGreaterThanOrEqual(arrived.frame.minY, window.minY)
        let summary = app.staticTexts["arrival-summary"]
        XCTAssertTrue(summary.label.contains("route"), summary.label)
        XCTAssertLessThanOrEqual(summary.frame.maxY, window.maxY)
        // The tip arrives a moment after the card. Done sits under it, so it is not pushed away from a finger on its way down.
        let tip = app.descendants(matching: .any)["voice-tip"]
        XCTAssertTrue(tip.waitForExistence(timeout: 5), "No voice tip: is a better voice installed on this simulator?")
        XCTAssertGreaterThanOrEqual(done.frame.minY, tip.frame.maxY - 1, "The voice tip pushes Done up")
        capture("arrival-ax5", app: app)
        done.tap()
        XCTAssertTrue(app.buttons["search-field"].waitForExistence(timeout: 10))
    }
    /// Turned sideways after arriving, Done stays on screen under the scrolling summary.
    @MainActor func testArrivalInLandscapeKeepsDoneOnScreen() {
        let app = launch(simulateRoute: true, fast: true)
        app.buttons["start-navigation"].tap()
        XCTAssertTrue(app.staticTexts["guidance-arrived"].waitForExistence(timeout: 150), "Never arrived")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let done = app.buttons["done-navigation"]
        let settled = NSPredicate { _, _ in
            let window = app.windows.firstMatch.frame
            return window.width > window.height && done.exists && done.isHittable && done.frame.maxY <= window.maxY
        }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: settled, object: nil)], timeout: 10), .completed, "Done is off screen in landscape: \(done.frame)")
        capture("arrival-landscape", app: app)
        done.tap()
        XCTAssertTrue(app.buttons["search-field"].waitForExistence(timeout: 10))
    }
    /// At AX3 the chrome still leaves the map buttons, End and the map's own gestures reachable.
    @MainActor func testGuidanceAtAX3KeepsButtonsReachableAndMapPannable() {
        let app = launchHome(location: Self.atKerryPark, extra: ["--simulate-route", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        showGasWorksRoutes(app)
        startSimulatedGuidance(app)
        for id in ["guidance-mute", "guidance-camera", "end-navigation"] {
            XCTAssertTrue(app.buttons[id].waitForExistence(timeout: 5), id)
            XCTAssertTrue(app.buttons[id].isHittable, "\(id) is not hittable at AX3")
        }
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        from.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.35)))
        XCTAssertTrue(app.buttons["guidance-recenter"].waitForExistence(timeout: 5), "A pan should reach the map at AX3")
    }
    @MainActor func testLandscapeGuidanceKeepsEndAndMuteHittable() {
        let app = launch(simulateRoute: true)
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        // Start has to be in the landscape card before it is tapped: a tap sent while the phone turns is lost.
        let start = app.buttons["start-navigation"]
        let turned = NSPredicate { _, _ in
            let window = app.windows.firstMatch.frame
            return window.width > window.height && start.exists && start.isHittable && start.frame.maxX < window.midX
        }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: turned, object: nil)], timeout: 10), .completed, "The landscape card never showed")
        startSimulatedGuidance(app)
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(window.width, window.height, "The device did not rotate to landscape")
        XCTAssertTrue(app.buttons["end-navigation"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["end-navigation"].isHittable, "End must be reachable in the landscape card")
        XCTAssertTrue(app.buttons["guidance-mute"].isHittable, "Mute must be reachable in the trailing capsule")
        capture("11-guidance-landscape", app: app)
    }
    @MainActor func testLandscapeKeepsComparison() {
        let app = launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["route-fastest"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["choose-origin"].isHittable)
        XCTAssertTrue(app.buttons["start-navigation"].isHittable, "Start stays on screen in landscape")
        app.buttons["Cycle"].tap()
        XCTAssertTrue(app.buttons["route-fastest"].waitForExistence(timeout: 10))
        app.buttons["recenter"].tap()
        XCTAssertTrue(app.buttons["route-fastest"].exists)
    }
    @MainActor func testHomeInLandscapeShowsSearchField() {
        let app = launchHome()
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["search-field"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["search-field"].isHittable)
        capture("06-home-landscape", app: app)
    }
    /// At the largest text everything still scrolls into reach, with Start pinned.
    @MainActor func testPreviewScrollsAndKeepsStartAtTheLargestText() {
        let app = launchHome(location: Self.atBallardLibrary, extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        openPlace(app, "Gas Works", id: "relation/1047789")
        waitForEstimate(app)
        XCTAssertTrue(app.buttons["directions"].isHittable)
        capture("20-place-largest-text", app: app)
        app.buttons["directions"].tap()
        XCTAssertTrue(app.buttons["start-navigation"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["start-navigation"].isHittable)
        capture("21-preview-largest-text", app: app)
        // The sheet is a card over the map at AX5, with the calm word and time on screen, not a full-screen page.
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(app.buttons["close-preview"].frame.minY, window.height * 0.25, "The preview covers the map at AX5")
        XCTAssertTrue(app.buttons["route-calmer"].isHittable || app.buttons["route-fastest"].isHittable, "The route word and time are cut off by the footer")
        XCTAssertTrue(app.buttons["route-details"].isHittable, "Why this route is pinned with Start")
        let fastest = app.buttons["route-fastest"]
        for _ in 0..<8 where !fastest.isHittable { app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(fastest.isHittable, "The routes scroll into reach")
        XCTAssertTrue(app.buttons["start-navigation"].isHittable)
    }
    /// AX5 guidance: the banner and trip bar leave the middle of the map free, and the puck is not under either.
    @MainActor func testGuidanceAtAX5LeavesRoomForTheMap() {
        let app = launchHome(location: Self.atKerryPark, extra: ["--simulate-route", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        showGasWorksRoutes(app)
        startSimulatedGuidance(app)
        let window = app.windows.firstMatch.frame
        let card = app.descendants(matching: .any)["guidance-card"].frame
        let bar = app.descendants(matching: .any)["trip-bar"].frame
        XCTAssertLessThan(card.height + bar.height, window.height * 0.7, "The banner and trip bar take too much of the screen at AX5")
        XCTAssertGreaterThanOrEqual(bar.minY, card.maxY + 150, "No map between the banner and the trip bar")
        let chip = app.descendants(matching: .any)["guidance-calm-note"]
        if chip.exists { XCTAssertGreaterThanOrEqual(chip.frame.minY, card.maxY + 4, "The signal chip touches the banner") }
        capture("guidance-ax5", app: app)
    }
    /// At AX5 the details sheet's close button is on screen and closes it.
    @MainActor func testDetailsSheetClosesAtAX5() {
        let app = launchHome(location: Self.atBallardLibrary, extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        showGasWorksRoutes(app)
        app.buttons["route-details"].tap()
        let close = app.buttons["close-details"]
        XCTAssertTrue(close.waitForExistence(timeout: 5), "No close button on the details sheet at AX5")
        XCTAssertTrue(close.isHittable, "The details sheet's close button is covered or off screen at AX5")
        capture("details-ax5", app: app)
        close.tap()
        XCTAssertTrue(app.buttons["start-navigation"].waitForExistence(timeout: 5), "The details sheet did not close")
    }
    @MainActor func testFavouritesAndDroppedPinInLandscape() {
        let app = launchHome()
        openPlace(app, "Fremont Branch", id: "way/37058377")
        XCTAssertTrue(app.buttons["favourite"].waitForExistence(timeout: 5))
        app.buttons["favourite"].tap()
        app.buttons["close-place"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        let row = app.buttons["favourite-way/37058377"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.isHittable)
        capture("15-home-favourites-landscape", app: app)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)).press(forDuration: 1.2)
        XCTAssertTrue(app.staticTexts["place-subtitle"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["directions"].isHittable)
        capture("16-dropped-pin-landscape", app: app)
    }
}
