import XCTest

@MainActor
final class CameraMatchingSmokeTests: XCTestCase {
    func testQuattroCameraMatchingAndPersistence() { checkCameraMatching("DP0Q0010.X3F") }
    func testMerrillCameraMatchingAndPersistence() { checkCameraMatching("DP2M0643.X3F") }

    func testSigmaWhiteBalancePresetAndUndo() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchStudioAsset("DP0Q0010.X3F", tool: "color")
        let preset = app.buttons["editor.whiteBalance"], inspector = app.scrollViews["editor.inspector"]
        waitUntilEnabled(preset)
        app.revealControl(preset, in: inspector)
        let original = try XCTUnwrap(preset.value as? String)
        let useShade = original != "Shade"
        preset.tap()
        app.buttons[useShade ? "Shade" : "Daylight"].tap()
        app.waitForSavedRender()
        let temperature = app.sliders["editor.temperature"]
        app.revealControl(temperature, in: inspector)
        XCTAssertEqual(temperature.value as? String, useShade ? "7500 K" : "5500 K")
        let undo = app.buttons["editor.undo"]
        waitUntilEnabled(undo)
        undo.tap()
        app.revealControl(preset, in: inspector)
        XCTAssertEqual(preset.value as? String, original)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testNeutralSampleUsesCanvasAndCancelLeavesEditsAlone() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchStudioAsset("DP0Q0010.X3F", tool: "raw")
        let open = app.buttons["editor.neutralPicker"], undo = app.buttons["editor.undo"]
        let inspector = app.scrollViews["editor.inspector"]
        waitUntilEnabled(open)
        app.revealControl(open, in: inspector)
        let balance = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'White balance'")).firstMatch
        let originalBalance = try XCTUnwrap(balance.value as? String)
        let couldUndo = undo.isEnabled
        open.tap()

        let canvas = app.descendants(matching: .any)["editor.neutralPicker.canvas"].firstMatch
        let apply = app.buttons["editor.neutralPicker.apply"], cancel = app.buttons["editor.neutralPicker.cancel"]
        waitUntilEnabled(apply)
        XCTAssertTrue(canvas.exists)
        XCTAssertFalse(canvas.frame.intersects(cancel.frame), "The crosshair belongs on the photo, outside the inspector.")
        XCTAssertFalse(app.sheets.firstMatch.exists)
        let before = canvas.value as? String
        XCTAssertNotNil(before)
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.56, dy: 0.5)).tap()
        XCTAssertNotEqual(canvas.value as? String, before)
        capture("Neutral sample on the main canvas", app)
        cancel.tap()
        waitUntilEnabled(open)
        XCTAssertFalse(canvas.exists)
        XCTAssertEqual(undo.isEnabled, couldUndo)
        XCTAssertEqual(balance.value as? String, originalBalance)

        app.revealControl(open, in: inspector)
        open.tap()
        waitUntilEnabled(apply)
        // Use image coordinates, not canvas offsets: the reference midtone must be independent of letterboxing.
        let sampler = app.scrollViews["editor.neutralPicker.scroll"]
        let horizontal = app.sliders["Horizontal position"], vertical = app.sliders["Vertical position"]
        app.revealControl(horizontal, in: sampler)
        horizontal.adjust(toNormalizedSliderPosition: 0.415)
        app.revealControl(vertical, in: sampler)
        vertical.adjust(toNormalizedSliderPosition: 0.585)
        apply.tap()
        waitUntilEnabled(open)
        XCTAssertFalse(canvas.exists)
        waitUntilEnabled(undo)
        let sampledBalance = try XCTUnwrap(balance.value as? String)
        undo.tap()
        waitUntilEnabled(app.buttons["editor.redo"])
        XCTAssertTrue(sampledBalance.hasSuffix(" K"), "Expected calibrated white balance, got \(sampledBalance)")
        XCTAssertNotEqual(sampledBalance, originalBalance)
        XCTAssertEqual(balance.value as? String, originalBalance)
        XCTAssertEqual(undo.isEnabled, couldUndo, "Sampling should make one undo step.")
    }

    private func checkCameraMatching(_ filename: String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchStudioAsset(filename, tool: "raw")
        let mode = app.descendants(matching: .any)["editor.cameraMatching"].firstMatch
        waitUntilEnabled(app.buttons["editor.cameraMatching.Standard"])
        reveal(app.scrollViews["editor.cameraMatchingStrip"], app)
        capture("\(filename) color mode strip", app)
        XCTAssertTrue(app.descendants(matching: .any)["editor.neutralPicker"].exists, "The neutral sampler must be in the RAW panel.")
        XCTAssertTrue(app.descendants(matching: .any)["editor.fullSpectrum"].exists, "Full spectrum must be in the RAW panel.")
        let initialProfile = mode.value as? String
        let savedProfile = initialProfile == "Vivid" ? "FCBlue" : "Vivid"
        choose("Standard", app)
        XCTAssertEqual(mode.value as? String, "Standard")
        XCTAssertTrue(app.buttons["editor.cameraMatching.Standard"].isSelected)
        choose("Vivid", app)
        XCTAssertEqual(mode.value as? String, "Vivid")
        choose("Monochrome", app)
        XCTAssertEqual(mode.value as? String, "Monochrome")
        capture("\(filename) camera matching", app)

        app.selectStudioTool("film")
        let film = app.switches["editor.filmEnabled"]
        reveal(film, app)
        waitUntilEnabled(film)
        XCTAssertEqual(film.value as? String, "0")
        film.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        waitUntilEnabled(film)
        XCTAssertEqual(film.value as? String, "1")
        app.selectStudioTool("raw")
        waitUntilEnabled(app.buttons["editor.cameraMatching.\(savedProfile)"])
        XCTAssertEqual(mode.value as? String, "Film stock")
        choose(savedProfile, app)
        let savedLabel = mode.value as? String
        XCTAssertNotNil(savedLabel)
        XCTAssertNotEqual(savedLabel, initialProfile)
        XCTAssertNotEqual(savedLabel, "Standard")
        XCTAssertNotEqual(savedLabel, "Monochrome")
        XCTAssertNotEqual(savedLabel, "Film stock")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.terminate()
        app.launchStudioAsset(filename, tool: "raw")
        waitUntilEnabled(app.buttons["editor.cameraMatching.\(savedProfile)"])
        XCTAssertEqual(mode.value as? String, savedLabel)
        XCTAssertTrue(app.buttons["editor.cameraMatching.\(savedProfile)"].isSelected)
        app.selectStudioTool("film")
        reveal(film, app)
        XCTAssertEqual(film.value as? String, "0")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        capture("\(filename) saved matching", app)
    }

    private func choose(_ id: String, _ app: XCUIApplication) {
        let choice = app.buttons["editor.cameraMatching.\(id)"]
        let strip = app.scrollViews["editor.cameraMatchingStrip"]
        reveal(strip, app)
        waitUntilEnabled(choice)
        choice.revealHorizontally(in: strip, app: app)
        choice.tap()
        waitUntilEnabled(choice)
    }

    private func reveal(_ element: XCUIElement, _ app: XCUIApplication) {
        if element.isHittable { return }
        let scroll = app.scrollViews["editor.inspector"]
        for _ in 0..<8 {
            scroll.swipeUp()
            if element.isHittable { return }
        }
        for _ in 0..<8 {
            scroll.swipeDown()
            if element.isHittable { return }
        }
        XCTFail("Camera matching control is not reachable: \(element.identifier)")
    }

    private func waitUntilEnabled(_ element: XCUIElement) {
        let predicate = NSPredicate(format: "exists == true AND enabled == true")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: 60), .completed)
    }

    private func capture(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

extension XCUIElement {
    /// The part of a horizontal strip that is on screen. Fails when the strip itself is laid out off screen or wider than the window.
    static func viewport(of strip: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> CGRect {
        let visible = strip.frame.intersection(app.frame)
        XCTAssertLessThanOrEqual(strip.frame.width, app.frame.width + 1, "UI: \(strip.identifier) is wider than the window \(strip.frame)", file: file, line: line)
        XCTAssertFalse(visible.isNull || visible.width < 88, "UI: \(strip.identifier) is not on screen \(strip.frame)", file: file, line: line)
        return visible
    }

    /// True when the element center is inside the visible strip. Reads only frames, never hittability.
    func isCentered(in viewport: CGRect) -> Bool {
        viewport.insetBy(dx: 4, dy: 0).contains(CGPoint(x: frame.midX, y: viewport.midY))
    }

    /// Drags a horizontal strip in on-screen coordinates, as a person would, until this element's center is visible.
    /// XCTest throws when it reads hittability of an off-screen child, so geometry decides first.
    func revealHorizontally(in strip: XCUIElement, app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let viewport = Self.viewport(of: strip, in: app, file: file, line: line)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        for _ in 0..<24 {
            if isCentered(in: viewport) { break }
            let forward = frame.midX > viewport.midX
            let distance = min(viewport.width * 0.5, max(44, abs(frame.midX - viewport.midX)))
            let start = forward ? viewport.maxX - 16 : viewport.minX + 16
            let end = forward ? start - distance : start + distance
            origin.withOffset(CGVector(dx: start, dy: viewport.midY))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: end, dy: viewport.midY)))
        }
        XCTAssertTrue(isCentered(in: viewport), "\(identifier) at \(frame) stays outside \(strip.identifier) \(viewport)", file: file, line: line)
        XCTAssertTrue(isHittable, "\(identifier) is visible but covered", file: file, line: line)
    }
}
