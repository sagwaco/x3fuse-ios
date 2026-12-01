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
        app.waitForSavedRender()
        curves.tap()
        let applyCurve = app.buttons["curve.apply"]
        XCTAssertTrue(applyCurve.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["curve.channel"].exists)
        capture("Curve draft", app: app)
        let output = app.sliders["Output"]
        let curveScroll = app.scrollViews["curve.scroll"]
        reveal(output, in: app, scroll: curveScroll)
        let originalOutput = try XCTUnwrap(output.value as? String)
        let originalPixels = try app.canvasPixels(alongside: output)
        let highOutput = (Int(originalOutput.split(separator: " ").first ?? "") ?? 0) < 50
        output.adjust(toNormalizedSliderPosition: highOutput ? 0.8 : 0.2)
        app.waitForDraftPixels(comparedTo: originalPixels)
        app.buttons["curve.cancel"].tap()
        app.waitForDraftPixels(comparedTo: originalPixels, restored: true)
        XCTAssertFalse(applyCurve.exists)
        reveal(curves, in: app)
        curves.tap()
        XCTAssertTrue(applyCurve.waitForExistence(timeout: 10))
        reveal(output, in: app, scroll: curveScroll)
        XCTAssertEqual(output.value as? String, originalOutput)
        reveal(app.buttons["curve.reset"], in: app, scroll: curveScroll)
        app.buttons["curve.reset"].tap()
        reveal(output, in: app, scroll: curveScroll)
        output.adjust(toNormalizedSliderPosition: highOutput ? 0.7 : 0.3)
        let savedOutput = try XCTUnwrap(output.value as? String)
        XCTAssertNotEqual(savedOutput, originalOutput)
        applyCurve.tap()
        XCTAssertFalse(applyCurve.exists)
        XCTAssertTrue(app.descendants(matching: .any)["editor.preview"].firstMatch.waitForExistence(timeout: 30))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        capture("Editor after Apply", app: app)

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.terminate()
        app.launchStudioAsset("DP2M0643.X3F", tool: "light")
        reveal(curves, in: app)
        waitUntilEnabled(curves)
        curves.tap()
        reveal(output, in: app, scroll: curveScroll)
        XCTAssertEqual(output.value as? String, savedOutput)
        app.buttons["curve.cancel"].tap()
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
        app.revealControl(element, in: scroll ?? app.scrollViews["editor.inspector"])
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
    func openExportMenu() {
        let actions = buttons["Export and recipes"]
        let more = navigationBars.buttons["More"]
        if !actions.exists, more.waitForExistence(timeout: 10), !actions.exists { more.tap() }
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: actions)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 60), .completed, debugDescription)
        actions.tap()
    }

    func revealControl(_ element: XCUIElement, in scroll: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(scroll.waitForExistence(timeout: 10), file: file, line: line)
        let scrollFrame = scroll.frame
        let viewport = scrollFrame.intersection(frame.insetBy(dx: 0, dy: 22)).insetBy(dx: 0, dy: 6)
        let limit = 0.45 * viewport.height
        let gutter = scroll.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: viewport.minX - scrollFrame.minX + 9, dy: viewport.midY - scrollFrame.minY))
        for attempt in 0..<40 {
            var distance = attempt < 20 ? limit : -limit
            if element.exists {
                let target = element.frame
                if !target.isEmpty {
                    let center = CGPoint(x: target.midX, y: target.midY)
                    if viewport.contains(center) && element.isHittable { return }
                    distance = center.y - viewport.midY
                }
            }
            // A short, held drag in the gutter avoids both adjustment gestures and scroll momentum.
            let half = min(limit, max(18, abs(distance))) / 2 * (distance < 0 ? -1 : 1)
            let start = gutter.withOffset(CGVector(dx: 0, dy: half))
            let end = gutter.withOffset(CGVector(dx: 0, dy: -half))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTFail("Cannot reach \(element.identifier) in \(scroll.identifier)", file: file, line: line)
    }

    func waitForSavedRender(file: StaticString = #filePath, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'ms render'"), object: staticTexts["editor.status"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 120), .completed, file: file, line: line)
    }

    private var imageCanvas: XCUIElement { descendants(matching: .any)["editor.preview"].firstMatch }

    func canvasPixels(alongside control: XCUIElement, file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        XCTAssertFalse(staticTexts["editor.status"].label.localizedCaseInsensitiveContains("draft"),
                       "Opening the inspector must not render a draft.", file: file, line: line)
        XCTAssertTrue(imageCanvas.isHittable && control.isHittable, file: file, line: line)
        XCTAssertFalse(imageCanvas.frame.intersects(control.frame), "The inspector must leave the image visible.", file: file, line: line)
        return try XCTUnwrap(sampleCanvas(), file: file, line: line)
    }

    private func sampleCanvas() -> Data? {
        // Compare decoded image samples, not timing labels, screenshot metadata or overlays at the edges.
        guard imageCanvas.exists, let image = imageCanvas.screenshot().image.cgImage,
              let context = CGContext(data: nil, width: 96, height: 96, bitsPerComponent: 8, bytesPerRow: 384,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let samples = context.data else { return nil }
        context.draw(image, in: CGRect(x: -8, y: -8, width: 112, height: 112))
        return Data(bytes: samples, count: 96 * 384)
    }

    func waitForDraftPixels(comparedTo original: Data, restored: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        let status = staticTexts["editor.status"]
        let rendered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard status.exists, status.label.localizedCaseInsensitiveContains("unsaved") != restored,
                  let current = self.sampleCanvas() else { return false }
            return (current == original) == restored
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rendered], timeout: 120), .completed,
                       restored ? "Cancel did not restore the saved canvas." : "The unsaved draft did not change the canvas.", file: file, line: line)
    }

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
