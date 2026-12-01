import XCTest

@MainActor
final class EditingSmokeTests: XCTestCase {
    func testCropAndCurveDrafts() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchStudioAsset("DP2M0643.X3F", tool: "frame")
        let crop = app.buttons["editor.crop"]

        reveal(crop, in: app)
        waitUntilEnabled(crop)
        crop.tap()
        let applyCrop = app.buttons["crop.apply"]
        XCTAssertTrue(applyCrop.waitForExistence(timeout: 30))
        waitUntilEnabled(applyCrop)
        capture("Crop draft", app: app)
        let handle = app.descendants(matching: .any).matching(identifier: "crop.handle.2").firstMatch
        XCTAssertTrue(handle.exists)
        // XCUI converts the hit frame into screen coordinates, which can round 44 points a few ulps down.
        XCTAssertGreaterThanOrEqual(handle.frame.width, 44 - 1e-6)
        XCTAssertGreaterThanOrEqual(handle.frame.height, 44 - 1e-6)
        let originalX = handle.frame.midX
        let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -40, dy: -40)))
        XCTAssertLessThan(handle.frame.midX, originalX - 5)
        app.buttons["crop.reset"].tap()
        app.buttons["crop.rotateRight"].tap()
        let modes = app.segmentedControls["crop.tool"]
        modes.buttons["Straighten"].tap()
        let angle = app.sliders["crop.straighten"]
        let initialAngle = try XCTUnwrap(angle.value as? String)
        angle.adjust(toNormalizedSliderPosition: initialAngle.hasPrefix("-") ? 0.65 : 0.35)
        XCTAssertNotEqual(angle.value as? String, initialAngle)
        app.buttons["crop.cancel"].tap()
        XCTAssertFalse(applyCrop.exists)
        XCTAssertTrue(app.descendants(matching: .any)["editor.preview"].firstMatch.waitForExistence(timeout: 30))

        reveal(crop, in: app)
        crop.tap()
        waitUntilEnabled(applyCrop)
        app.buttons["crop.aspect"].tap()
        app.buttons["1:1"].tap()
        modes.buttons["Straighten"].tap()
        XCTAssertEqual(angle.value as? String, initialAngle, "Cancel must discard the whole draft.")
        angle.adjust(toNormalizedSliderPosition: initialAngle.hasPrefix("-") ? 0.6 : 0.4)
        modes.buttons["Perspective"].tap()
        let yaw = app.sliders["crop.yaw"]
        let initialYaw = try XCTUnwrap(yaw.value as? String)
        yaw.adjust(toNormalizedSliderPosition: initialYaw.hasPrefix("-") ? 0.6 : 0.4)
        waitUntilEnabled(applyCrop)
        capture("Rendered perspective draft", app: app)
        applyCrop.tap()
        XCTAssertFalse(applyCrop.exists)

        let undo = app.buttons["editor.undo"]
        waitUntilEnabled(undo)
        undo.tap()
        let shortcut = app.buttons["editor.cropShortcut"]
        waitUntilEnabled(shortcut)
        shortcut.tap()
        modes.buttons["Straighten"].tap()
        XCTAssertEqual(angle.value as? String, initialAngle, "One undo must restore every geometry field.")
        modes.buttons["Perspective"].tap()
        XCTAssertEqual(yaw.value as? String, initialYaw)
        app.buttons["crop.cancel"].tap()

        app.selectStudioTool("light")
        let curves = app.buttons["editor.curves"]
        reveal(curves, in: app)
        curves.tap()
        let applyCurve = app.buttons["curve.apply"]
        XCTAssertTrue(applyCurve.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["curve.channel"].exists)
        capture("Curve draft", app: app)
        let output = app.sliders["Output"]
        let curveScroll = app.scrollViews.containing(.button, identifier: "curve.reset").firstMatch
        reveal(output, in: app, scroll: curveScroll)
        output.adjust(toNormalizedSliderPosition: 0.25)
        reveal(app.buttons["curve.reset"], in: app, scroll: curveScroll)
        app.buttons["curve.reset"].tap()
        app.buttons["curve.cancel"].tap()
        XCTAssertFalse(applyCurve.exists)
        reveal(curves, in: app)
        curves.tap()
        XCTAssertTrue(applyCurve.waitForExistence(timeout: 10))
        reveal(output, in: app, scroll: curveScroll)
        output.adjust(toNormalizedSliderPosition: 0.1)
        applyCurve.tap()
        XCTAssertFalse(applyCurve.exists)
        XCTAssertTrue(app.descendants(matching: .any)["editor.preview"].firstMatch.waitForExistence(timeout: 30))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        capture("Editor after Apply", app: app)
    }

    func testAngleHistoryAndRenderedHistogram() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchStudioAsset("DP2M0643.X3F", tool: "frame")
        let histogram = app.buttons["editor.histogramToggle"]
        waitUntilEnabled(histogram)
        histogram.tap()
        XCTAssertTrue(app.descendants(matching: .any)["editor.histogram"].waitForExistence(timeout: 10))
        let filmstrip = app.scrollViews["editor.filmstrip"]
        if filmstrip.exists {
            let preview = app.descendants(matching: .any)["editor.preview"].firstMatch
            XCTAssertTrue(preview.exists)
            // XCUI includes the home-indicator safe area in the scroll view's frame.
            if app.frame.height > app.frame.width { XCTAssertLessThanOrEqual(filmstrip.frame.height, 90) }
            XCTAssertGreaterThan(preview.frame.height, 3 * filmstrip.frame.height, "The image canvas must dominate the filmstrip.")
        }
        capture("Darkroom with rendered histogram", app: app)
        let angle = app.sliders["editor.straighten"]
        reveal(angle, in: app)
        let initial = angle.value as? String
        angle.adjust(toNormalizedSliderPosition: initial?.hasPrefix("-") == true ? 0.6 : 0.4)
        let changed = angle.value as? String
        XCTAssertNotEqual(initial, changed)
        let undo = app.buttons["editor.undo"], redo = app.buttons["editor.redo"]
        waitUntilEnabled(undo)
        undo.tap()
        XCTAssertEqual(angle.value as? String, initial)
        waitUntilEnabled(redo)
        redo.tap()
        XCTAssertEqual(angle.value as? String, changed)
        undo.tap()
        XCTAssertEqual(angle.value as? String, initial)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication, scroll: XCUIElement? = nil) {
        for _ in 0..<6 {
            if element.isHittable { return }
            (scroll ?? app.scrollViews["editor.inspector"]).swipeUp()
        }
        capture("Unreachable control", app: app)
        print(app.debugDescription)
        XCTAssertTrue(element.isHittable)
    }

    private func waitUntilEnabled(_ element: XCUIElement) {
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 60), .completed)
    }

    private func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
extension XCUIApplication {
    func launchStudioAsset(_ name: String, tool: String, file: StaticString = #filePath, line: UInt = #line) {
        if !launchArguments.contains("--skip-welcome") { launchArguments.append("--skip-welcome") }
        launch()
        let tile = buttons["library.asset.\(name)"].firstMatch
        if !tile.waitForExistence(timeout: 6) {
            let grid = scrollViews.firstMatch
            for _ in 0..<8 where grid.exists && !tile.isHittable { grid.swipeUp() }
        }
        XCTAssertTrue(tile.exists, "Seed a copied \(name) in the simulator library.", file: file, line: line)
        tile.tap()
        selectStudioTool(tool, file: file, line: line)
    }

    func selectStudioTool(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let tool = buttons["editor.tool.\(name)"]
        XCTAssertTrue(tool.waitForExistence(timeout: 10), file: file, line: line)
        tool.tap()
    }
}
