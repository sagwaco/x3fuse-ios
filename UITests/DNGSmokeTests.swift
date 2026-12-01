import XCTest

@MainActor
final class DNGSmokeTests: XCTestCase {
    func testDNGEditingExportAndPersistence() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let fullSizeFixture = ProcessInfo.processInfo.environment["X3F_DNG_UI_FIXTURE"] ?? "accepted-linear-o1.dng"
        app.launchStudioAsset(fullSizeFixture, tool: "light")
        let exposure = app.sliders["editor.exposure"]
        reveal(exposure, app)
        waitEnabled(exposure)
        let original = exposure.value as? String
        exposure.adjust(toNormalizedSliderPosition: original?.hasPrefix("+") == true ? 0.4 : 0.6)
        let saved = exposure.value as? String
        XCTAssertNotEqual(saved, original)
        app.selectStudioTool("color")
        let balance = app.buttons["editor.whiteBalance"], temperature = app.sliders["editor.temperature"], tint = app.sliders["editor.tint"]
        reveal(balance, app)
        balance.tap()
        app.buttons["Tungsten"].tap()
        reveal(temperature, app)
        XCTAssertEqual(temperature.value as? String, "2850 K")
        temperature.adjust(toNormalizedSliderPosition: 0.11)
        let customTemperature = try XCTUnwrap(temperature.value as? String)
        XCTAssertNotEqual(customTemperature, "2850 K")
        reveal(tint, app)
        let presetTint = try XCTUnwrap(tint.value as? String)
        tint.adjust(toNormalizedSliderPosition: 0.58)
        let customTint = try XCTUnwrap(tint.value as? String)
        XCTAssertNotEqual(customTint, presetTint)
        app.waitForSavedRender()
        XCTAssertEqual(balance.value as? String, "Custom")
        app.selectStudioTool("film")
        XCTAssertFalse(app.buttons["editor.tool.raw"].exists)
        XCTAssertFalse(app.buttons["editor.cameraMatching"].exists)
        let film = app.switches["editor.filmEnabled"]
        reveal(film, app)
        film.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(film.value as? String, "1")
        waitEnabled(film)
        film.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(film.value as? String, "0")
        app.openExportMenu()
        XCTAssertTrue(app.buttons["JPEG"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["16-bit TIFF (sRGB)"].exists)
        XCTAssertFalse(app.buttons["Original DNG"].exists)
        XCTAssertFalse(app.buttons["Import sidecar…"].exists)
        XCTAssertFalse(app.buttons["Export sidecar"].exists)
        app.buttons["JPEG"].tap()
        let share = app.buttons["export.share"]
        XCTAssertTrue(share.waitForExistence(timeout: 90))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.terminate()
        app.launchStudioAsset(fullSizeFixture, tool: "light")
        reveal(exposure, app)
        waitEnabled(exposure)
        XCTAssertEqual(exposure.value as? String, saved)
        app.selectStudioTool("color")
        reveal(balance, app)
        XCTAssertEqual(balance.value as? String, "Custom")
        XCTAssertEqual(temperature.value as? String, customTemperature)
        XCTAssertEqual(tint.value as? String, customTint)
        balance.tap()
        app.buttons["As Shot"].tap()
        XCTAssertEqual(balance.value as? String, "As Shot")
        app.selectStudioTool("film")
        XCTAssertEqual(app.switches["editor.filmEnabled"].value as? String, "0")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "DNG saved edits"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testQuattroDNGCameraCropCanBeClearedAndRestored() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchStudioAsset("DP0Q0010.X3F.dng", tool: "frame")
        app.waitForSavedRender()
        let status = app.staticTexts["editor.status"]
        let initial = try XCTUnwrap(status.label.components(separatedBy: " preview").first)
        XCTAssertTrue(initial.contains(" × "))
        func crop(_ action: String) {
            let workspace = app.buttons["editor.crop"], done = app.buttons["crop.apply"]
            reveal(workspace, app)
            waitEnabled(workspace)
            workspace.tap()
            waitEnabled(done)
            app.buttons["crop." + action].tap()
            waitEnabled(done)
            done.tap()
        }
        crop("full")
        let changed = NSPredicate(format: "label CONTAINS 'ms render' AND NOT (label BEGINSWITH %@)", initial + " preview")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: changed, object: status)], timeout: 90), .completed)
        crop("reset")
        let restored = NSPredicate(format: "label BEGINSWITH %@", initial + " preview")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: restored, object: status)], timeout: 90), .completed)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testZoomRendersDetailInTheVisibleRAWRegion() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = ProcessInfo.processInfo.environment["X3F_LARGE_DNG_UI_FIXTURE"] ?? "L1003185.DNG"
        app.launchStudioAsset(name, tool: "light")
        app.waitForSavedRender()
        let canvas = app.descendants(matching: .any)["editor.preview"].firstMatch
        let original = app.sliders["editor.exposure"].value as? String
        let fit = NSPredicate(format: "value == 'Fit, base preview'")
        let sharp = NSPredicate(format: "value ENDSWITH 'detail displayed'")
        XCTAssertTrue(fit.evaluate(with: canvas))
        let fitCapture = XCTAttachment(screenshot: app.screenshot())
        fitCapture.name = "Fitted RAW preview"; fitCapture.lifetime = .keepAlways; add(fitCapture)
        canvas.pinch(withScale: 3.5, velocity: 3)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: sharp, object: canvas)], timeout: 90), .completed)
        let beforePan = canvas.screenshot().pngRepresentation
        let center = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.42)))
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: sharp, object: canvas)], timeout: 90), .completed)
        XCTAssertNotEqual(canvas.screenshot().pngRepresentation, beforePan)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Panned RAW detail"; capture.lifetime = .keepAlways; add(capture)
        canvas.doubleTap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: fit, object: canvas)], timeout: 10), .completed)
        XCTAssertEqual(app.sliders["editor.exposure"].value as? String, original)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testLargeDNGPreviewAndSavedEdits() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let name = ProcessInfo.processInfo.environment["X3F_LARGE_DNG_UI_FIXTURE"] ?? "L1003185.DNG"
        app.launchStudioAsset(name, tool: "light")
        let exposure = app.sliders["editor.exposure"]
        reveal(exposure, app)
        waitEnabled(exposure)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertTrue(app.staticTexts["editor.previewSource"].exists)
        let original = exposure.value as? String
        exposure.adjust(toNormalizedSliderPosition: original?.hasPrefix("+") == true ? 0.4 : 0.6)
        let saved = exposure.value as? String
        XCTAssertNotEqual(original, saved)
        app.selectStudioTool("color")
        let balance = app.buttons["editor.whiteBalance"]
        reveal(balance, app)
        let preset = balance.value as? String == "Tungsten" ? "Daylight" : "Tungsten"
        balance.tap()
        app.buttons[preset].tap()
        app.waitForSavedRender()
        XCTAssertEqual(balance.value as? String, preset)
        app.openExportMenu()
        XCTAssertTrue(app.buttons["JPEG"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["JPEG"].isEnabled)
        XCTAssertTrue(app.buttons["16-bit TIFF (sRGB)"].isEnabled)
        XCTAssertTrue(app.buttons["editor.exportPreview"].isEnabled)
        app.buttons["JPEG"].tap()
        XCTAssertTrue(app.buttons["export.share"].waitForExistence(timeout: 180))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.terminate()
        app.launchStudioAsset(name, tool: "light")
        reveal(exposure, app)
        waitEnabled(exposure)
        XCTAssertEqual(exposure.value as? String, saved)
        app.selectStudioTool("color")
        reveal(balance, app)
        XCTAssertEqual(balance.value as? String, preset)
        // Relaunch cleared the previous Share link, so this one can only belong to the TIFF.
        app.openExportMenu()
        app.buttons["16-bit TIFF (sRGB)"].tap()
        XCTAssertTrue(app.buttons["export.share"].waitForExistence(timeout: 180))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Large DNG preview and saved edits"
        attachment.lifetime = .keepAlways
        add(attachment)
    }


    private func waitEnabled(_ element: XCUIElement) {
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: element)], timeout: 60), .completed)
    }

    private func reveal(_ element: XCUIElement, _ app: XCUIApplication) {
        app.revealControl(element, in: app.scrollViews["editor.inspector"])
    }
}
