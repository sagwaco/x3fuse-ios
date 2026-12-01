import XCTest

@MainActor
final class CompareSmokeTests: XCTestCase {
    func testLandscapeScopeAndCaptureInfo() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchStudioAsset("DP2M0643.X3F", tool: "light")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let preview = app.descendants(matching: .any)["editor.preview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 90))
        let lightTool = app.buttons["editor.tool.light"]
        XCTAssertGreaterThan(lightTool.frame.midX, preview.frame.midX, "The landscape inspector belongs beside the canvas.")

        app.buttons["editor.histogramToggle"].tap()
        app.descendants(matching: .any)["editor.scopePicker"].firstMatch.tap()
        app.buttons["Vectorscope"].tap()
        let scope = app.descendants(matching: .any)["editor.previewScope"].firstMatch
        let rendered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value CONTAINS 'preview samples'"), object: scope)
        XCTAssertEqual(XCTWaiter.wait(for: [rendered], timeout: 60), .completed)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Landscape RAW with vectorscope"; capture.lifetime = .keepAlways; add(capture)

        app.buttons["Export and recipes"].tap()
        app.buttons["editor.info"].tap()
        XCTAssertTrue(app.staticTexts["ISO, 400"].waitForExistence(timeout: 30), "Show the actual camera tags from the embedded Sigma JPEG.")
        let shutter = app.staticTexts["Shutter speed, 1/25 s"]
        // A full-screen flick can skip the entire capture section in landscape.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for _ in 0..<6 where !shutter.exists || !shutter.isHittable {
            start.press(forDuration: 0.15, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTAssertTrue(shutter.isHittable, "The fixture's shutter speed should be visible.")
        let metadata = XCTAttachment(screenshot: app.screenshot())
        metadata.name = "Merrill capture details"; metadata.lifetime = .keepAlways; add(metadata)
        app.buttons["Done"].tap()
    }

    func testCompareEditedRAWAndDragDivider() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchStudioAsset("DP0Q0010.X3F", tool: "light")
        let exposure = app.sliders["editor.exposure"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == YES AND enabled == YES"), object: exposure)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 90), .completed)
        exposure.adjust(toNormalizedSliderPosition: 0.65)
        app.buttons["Export and recipes"].tap()
        app.buttons["editor.compare"].tap()
        let divider = app.descendants(matching: .any)["compare.divider"].firstMatch
        XCTAssertTrue(divider.waitForExistence(timeout: 90), "Both real render passes must finish.")
        let initial = divider.value as? String
        let center = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.1, thenDragTo: center.withOffset(CGVector(dx: 60, dy: 0)))
        XCTAssertNotEqual(divider.value as? String, initial)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Before and after a Sigma RAW edit"
        capture.lifetime = .keepAlways
        add(capture)
        app.buttons["compare.done"].tap()
        app.buttons["editor.undo"].tap()
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }
}
