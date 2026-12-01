import XCTest

@MainActor
final class CameraMatchingSmokeTests: XCTestCase {
    func testQuattroCameraMatchingAndPersistence() { checkCameraMatching("DP0Q0010.X3F") }
    func testMerrillCameraMatchingAndPersistence() { checkCameraMatching("DP2M0643.X3F") }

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
