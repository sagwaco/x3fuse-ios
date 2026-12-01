import XCTest

@MainActor
final class FilmSmokeTests: XCTestCase {
    func testFilmDraftCancelApplyAndPersistence() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchStudioAsset("DP0Q0010.X3F", tool: "film")
        let editorScroll = app.scrollViews["editor.inspector"]
        let enabled = app.switches["editor.filmEnabled"].firstMatch
        app.revealControl(enabled, in: editorScroll)
        waitUntilEnabled(enabled)
        if enabled.value as? String != "1" { tapSwitch(enabled) }
        let stocks = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'film.stock.'"))
        XCTAssertGreaterThan(stocks.count, 1, "The native stock catalog must show in the strip.")
        let selectedStock = stocks.matching(NSPredicate(format: "selected == true"))
        XCTAssertTrue(selectedStock.firstMatch.exists, "The current stock must be marked.")
        let strip = app.scrollViews["editor.filmStock"]
        app.revealControl(strip, in: editorScroll)
        let status = app.staticTexts["editor.status"]
        wait(for: NSPredicate(format: "label CONTAINS 'ms render'"), status, timeout: 120)
        capture("Film stock strip with RAW canvas", app)
        // Pick another visible color stock, so a rerun after a saved stock still changes it.
        let colorStocks = stocks.matching(NSPredicate(format: "selected == false AND label ENDSWITH ', Color'"))
        let candidates = colorStocks.allElementsBoundByIndex
        let viewport = XCUIElement.viewport(of: strip, in: app)
        guard let nextStock = candidates.first(where: { $0.isCentered(in: viewport) }) ?? candidates.first else {
            return XCTFail("No other color stock in the strip.")
        }
        nextStock.revealHorizontally(in: strip, app: app)
        let nextID = nextStock.identifier
        let canvas = app.descendants(matching: .any)["editor.preview"].firstMatch
        XCTAssertTrue(canvas.exists, "The canvas must show the rendered image before the stock changes.")
        let pixelsBefore = canvas.screenshot().pngRepresentation
        nextStock.tap()
        wait(for: NSPredicate(format: "selected == true AND enabled == true"), app.buttons[nextID], timeout: 90)
        XCTAssertEqual(selectedStock.count, 1, "Only the chosen stock may be selected.")
        // Timing text is not a revision, so compare the visible canvas pixels.
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in canvas.exists && canvas.screenshot().pngRepresentation != pixelsBefore }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 120), .completed, "The canvas must show the new stock.")
        wait(for: NSPredicate(format: "label CONTAINS 'ms render'"), status, timeout: 120)
        XCTAssertEqual(enabled.value as? String, "1")
        capture("Color stock rendered on canvas", app)
        let quickGrain = app.switches["film.quickGrain"].firstMatch
        app.revealControl(quickGrain, in: editorScroll)
        waitUntilEnabled(quickGrain)
        let grainBefore = quickGrain.value as? String
        tapSwitch(quickGrain)
        XCTAssertNotEqual(quickGrain.value as? String, grainBefore)
        let quickCancel = app.buttons["film.quickCancel"]
        app.revealControl(quickCancel, in: editorScroll)
        XCTAssertTrue(app.buttons["film.quickApply"].exists)
        let advanced = app.buttons["editor.filmAdvanced"]
        wait(for: NSPredicate(format: "exists == true AND enabled == false"), advanced, timeout: 10)
        capture("Film finish draft", app)
        quickCancel.tap()
        XCTAssertFalse(quickCancel.exists)
        waitUntilEnabled(advanced)
        app.revealControl(quickGrain, in: editorScroll)
        XCTAssertEqual(quickGrain.value as? String, grainBefore, "Cancel must discard the finish draft.")
        tapSwitch(quickGrain)
        let grainDrafted = quickGrain.value as? String
        XCTAssertNotEqual(grainDrafted, grainBefore)
        let quickApply = app.buttons["film.quickApply"]
        app.revealControl(quickApply, in: editorScroll)
        quickApply.tap()
        wait(for: NSPredicate(format: "exists == false"), quickApply, timeout: 10)
        app.revealControl(quickGrain, in: editorScroll)
        XCTAssertEqual(quickGrain.value as? String, grainDrafted, "Apply must commit the finish draft to the recipe.")
        let undo = app.buttons["editor.undo"]
        waitUntilEnabled(undo)
        undo.tap()
        wait(for: NSPredicate(format: "value == %@", grainBefore ?? ""), quickGrain, timeout: 30)
        app.revealControl(advanced, in: editorScroll)
        app.waitForSavedRender()
        advanced.tap()
        XCTAssertTrue(app.buttons["film.apply"].waitForExistence(timeout: 10))
        let form = app.scrollViews["film.scroll"]
        let exposure = app.sliders["film.evFilm"]
        app.revealControl(exposure, in: form)
        let originalPixels = try app.canvasPixels(alongside: exposure)
        let original = number(exposure)
        exposure.adjust(toNormalizedSliderPosition: original > 0 ? 0.25 : 0.75)
        let editedExposure = number(exposure)
        XCTAssertNotEqual(editedExposure, original)
        app.waitForDraftPixels(comparedTo: originalPixels)
        capture("Film exposure draft on canvas", app)
        XCTAssertEqual(number(exposure), editedExposure, accuracy: 0.001, "Rendering must keep the draft.")
        app.buttons["film.cancel"].tap()
        app.waitForDraftPixels(comparedTo: originalPixels, restored: true)
        XCTAssertTrue(advanced.isHittable, "Returning from advanced film must preserve the inspector scroll position.")
        advanced.tap()
        XCTAssertTrue(exposure.waitForExistence(timeout: 10))
        XCTAssertEqual(number(exposure), original, accuracy: 0.001, "Cancel must preserve film exposure.")

        let negative = app.switches["film.negative"].firstMatch
        app.revealControl(negative, in: form)
        if negative.value as? String == "1" { tapSwitch(negative) }
        let paper = app.buttons["film.paper"].firstMatch
        app.revealControl(paper, in: form)
        paper.tap()
        let paperChoice = app.buttons["Kodak Professional Endura Premier"].firstMatch
        XCTAssertTrue(paperChoice.waitForExistence(timeout: 5), "The native paper catalog must decode.")
        paperChoice.tap()
        let autoPaper = app.switches["film.autoPaper"].firstMatch
        app.revealControl(autoPaper, in: form)
        if autoPaper.value as? String == "1" { tapSwitch(autoPaper) }
        wait(for: NSPredicate(format: "value == '0'"), autoPaper, timeout: 5)
        let paperExposure = app.sliders["film.evPaper"]
        app.revealControl(paperExposure, in: form)
        paperExposure.adjust(toNormalizedSliderPosition: 0.6)
        app.revealControl(autoPaper, in: form)
        tapSwitch(autoPaper)
        wait(for: NSPredicate(format: "value == '1'"), autoPaper, timeout: 5)
        XCTAssertFalse(paperExposure.exists, "Auto paper exposure must clear the manual value.")
        app.revealControl(exposure, in: form)
        exposure.adjust(toNormalizedSliderPosition: original > 0 ? 0.25 : 0.75)
        let savedExposure = number(exposure)
        let grain = app.switches["film.grain"].firstMatch
        app.revealControl(grain, in: form)
        if grain.value as? String != "1" { tapSwitch(grain) }
        let rms = app.sliders["film.rmsGranularity"]
        app.revealControl(rms, in: form)
        rms.adjust(toNormalizedSliderPosition: 0.1)
        let savedRMS = number(rms)
        capture("Native grain controls", app)
        let halation = app.switches["film.halation"].firstMatch
        app.revealControl(halation, in: form)
        if halation.value as? String != "1" { tapSwitch(halation) }
        let amount = app.sliders["film.halationAmount"]
        app.revealControl(amount, in: form)
        amount.adjust(toNormalizedSliderPosition: 0.4)
        let savedAmount = number(amount)
        capture("Native halation controls", app)
        app.buttons["film.apply"].tap()
        XCTAssertFalse(app.buttons["film.apply"].exists)
        XCTAssertTrue(advanced.isHittable, "Apply must return to the Advanced film row.")
        XCTAssertFalse(app.alerts.firstMatch.exists)

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.terminate()
        app.launchStudioAsset("DP0Q0010.X3F", tool: "film")
        app.revealControl(advanced, in: app.scrollViews["editor.inspector"])
        waitUntilEnabled(advanced)
        advanced.tap()
        XCTAssertTrue(exposure.waitForExistence(timeout: 10))
        XCTAssertEqual(number(exposure), savedExposure, accuracy: 0.001)
        app.revealControl(autoPaper, in: form)
        XCTAssertEqual(autoPaper.value as? String, "1")
        app.revealControl(rms, in: form)
        XCTAssertEqual(number(rms), savedRMS, accuracy: 0.001)
        app.revealControl(amount, in: form)
        XCTAssertEqual(number(amount), savedAmount, accuracy: 0.001)
        capture("Saved film controls after restart", app)
        app.buttons["film.cancel"].tap()
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    private func tapSwitch(_ element: XCUIElement) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
    }

    private func number(_ element: XCUIElement) -> Double {
        Double(element.value as? String ?? "") ?? .nan
    }

    private func wait(for predicate: NSPredicate, _ element: XCUIElement, timeout: TimeInterval) {
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout), .completed,
                       "\(element.identifier) did not match \(predicate)")
    }

    private func waitUntilEnabled(_ element: XCUIElement) {
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 60), .completed)
    }

    private func capture(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
