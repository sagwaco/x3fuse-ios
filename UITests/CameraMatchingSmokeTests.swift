import XCTest

@MainActor
final class CameraMatchingSmokeTests: XCTestCase {
    func testQuattroCameraMatchingAndPersistence() { checkCameraMatching("DP0Q0010.X3F") }
    func testMerrillCameraMatchingAndPersistence() { checkCameraMatching("DP2M0643.X3F") }

    private func checkCameraMatching(_ filename: String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchStudioAsset(filename, tool: "looks")
        waitUntilEnabled(app.buttons["editor.cameraMatching"])
        let initialProfile = app.buttons["editor.cameraMatching"].value as? String
        let savedProfile = initialProfile == "Vivid" ? "FCBlue" : "Vivid"
        choose("Standard", app)
        XCTAssertEqual(app.buttons["editor.cameraMatching"].value as? String, "Standard")
        XCTAssertEqual(app.switches["editor.filmEnabled"].value as? String, "0")
        choose("Vivid", app)
        XCTAssertEqual(app.buttons["editor.cameraMatching"].value as? String, "Vivid")
        choose("Monochrome", app)
        XCTAssertEqual(app.buttons["editor.cameraMatching"].value as? String, "Monochrome")
        capture("\(filename) camera matching", app)

        let film = app.switches["editor.filmEnabled"]
        reveal(film, app)
        film.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        waitUntilEnabled(app.buttons["editor.cameraMatching"])
        XCTAssertEqual(film.value as? String, "1")
        XCTAssertEqual(app.buttons["editor.cameraMatching"].value as? String, "Film stock")
        choose(savedProfile, app)
        let savedLabel = app.buttons["editor.cameraMatching"].value as? String
        XCTAssertNotNil(savedLabel)
        XCTAssertNotEqual(savedLabel, initialProfile)
        XCTAssertNotEqual(savedLabel, "Standard")
        XCTAssertNotEqual(savedLabel, "Monochrome")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.terminate()
        app.launchStudioAsset(filename, tool: "looks")
        reveal(app.buttons["editor.cameraMatching"], app)
        waitUntilEnabled(app.buttons["editor.cameraMatching"])
        XCTAssertEqual(app.buttons["editor.cameraMatching"].value as? String, savedLabel)
        XCTAssertEqual(app.switches["editor.filmEnabled"].value as? String, "0")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        capture("\(filename) saved matching", app)
    }

    private func choose(_ id: String, _ app: XCUIApplication) {
        let menu = app.buttons["editor.cameraMatching"]
        reveal(menu, app)
        waitUntilEnabled(menu)
        menu.tap()
        let choice = app.buttons["editor.cameraMatching.\(id)"]
        XCTAssertTrue(choice.waitForExistence(timeout: 5))
        choice.tap()
        waitUntilEnabled(menu)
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
