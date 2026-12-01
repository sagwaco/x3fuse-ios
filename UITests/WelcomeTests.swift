import XCTest

@MainActor
final class WelcomeTests: XCTestCase {
    private let pageCount = 4

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
    }

    func testSkipGoesToAccessStepAndFilesOnlyFinishes() {
        let app = launch()
        expectPage(1, app)
        app.buttons["welcome.skip"].tap()
        expectPage(pageCount, app)
        XCTAssertFalse(app.buttons["welcome.skip"].exists, "The access step must not offer Skip.")
        XCTAssertTrue(app.buttons["welcome.allowPhotos"].isHittable)
        app.buttons["welcome.filesOnly"].tap()
        expectFinished(app)
    }

    func testContinueVisitsEveryPage() {
        let app = launch()
        for number in 1...pageCount {
            expectPage(number, app)
            XCTAssertTrue(app.staticTexts["welcome.title.\(number - 1)"].isHittable, "Page \(number) title must be visible.")
            capture("welcome-portrait-\(number)")
            if number < pageCount { app.buttons["welcome.continue"].tap() }
        }
        XCTAssertFalse(app.buttons["welcome.continue"].exists)
        app.buttons["welcome.filesOnly"].tap()
        expectFinished(app)
    }

    func testSwipeChangesPages() {
        let app = launch()
        expectPage(1, app)
        app.swipeLeft()
        expectPage(2, app)
        app.swipeLeft()
        expectPage(3, app)
        app.swipeRight()
        expectPage(2, app)
    }

    func testDeniedPhotoAccessStillFinishes() {
        let app = XCUIApplication()
        app.resetAuthorizationStatus(for: .photos)
        app.launchArguments = ["--show-welcome"]
        app.launch()
        app.buttons["welcome.skip"].tap()
        expectPage(pageCount, app)
        app.buttons["welcome.allowPhotos"].tap()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "Allow Photo Access must show the system prompt.")
        alert.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'Don'")).firstMatch.tap()
        expectFinished(app)
    }

    func testLargeTypeInLandscapeKeepsControlsReachable() {
        let app = launch(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        XCUIDevice.shared.orientation = .landscapeLeft
        for number in 1...pageCount {
            expectPage(number, app)
            // The dots can be right while the pager shows another page, so check the page content too.
            expectVisibleTitle(number - 1, app)
            if number < pageCount {
                XCTAssertTrue(app.buttons["welcome.skip"].isHittable)
                capture("welcome-landscape-xxxl-\(number)")
                app.buttons["welcome.continue"].tap()
            }
        }
        XCTAssertTrue(app.buttons["welcome.allowPhotos"].isHittable)
        XCTAssertTrue(app.buttons["welcome.filesOnly"].isHittable)
        capture("welcome-landscape-xxxl-\(pageCount)")
        app.buttons["welcome.filesOnly"].tap()
        expectFinished(app)
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--show-welcome"] + arguments
        app.launch()
        return app
    }

    private func indicator(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["welcome.pageIndicator"].firstMatch
    }

    private func expectPage(_ number: Int, _ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let expected = "\(number) of \(pageCount)"
        let predicate = NSPredicate(format: "value == %@", expected)
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: indicator(app))], timeout: 10)
        XCTAssertEqual(result, .completed, "Expected page \(expected), got \(String(describing: indicator(app).value)).",
                       file: file, line: line)
    }

    private func expectVisibleTitle(_ index: Int, _ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let title = app.staticTexts["welcome.title.\(index)"]
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: title)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 5), .completed,
                       "Page \(index + 1) content must be on screen.", file: file, line: line)
        if index > 0 {
            XCTAssertFalse(app.staticTexts["welcome.title.\(index - 1)"].isHittable,
                           "Page \(index) content must be off screen.", file: file, line: line)
        }
    }

    private func expectFinished(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(indicator(app).waitForNonExistence(timeout: 10), "The intro must close.", file: file, line: line)
    }
}
