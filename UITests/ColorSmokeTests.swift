import UIKit
import XCTest

@MainActor
final class ColorSmokeTests: XCTestCase {
    func testColorDraftsGesturesAndSavedEdits() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        // The fixture may still have a monochrome film or profile from another smoke run.
        app.launchStudioAsset("DP0Q0010.X3F", tool: "raw")
        let profile = app.buttons["editor.cameraMatching.Standard"]
        waitUntilEnabled(profile)
        if !profile.isSelected {
            let strip = app.scrollViews["editor.cameraMatchingStrip"]
            app.revealControl(strip, in: app.scrollViews["editor.inspector"])
            profile.revealHorizontally(in: strip, app: app)
            profile.tap()
        }
        app.selectStudioTool("color")
        app.waitForSavedRender()

        let hsl = app.buttons["editor.hsl"]
        app.revealControl(hsl, in: app.scrollViews["editor.inspector"])
        waitUntilEnabled(hsl)
        hsl.tap()
        let hslScroll = app.scrollViews["hsl.scroll"]
        XCTAssertTrue(app.buttons["hsl.apply"].waitForExistence(timeout: 10))
        let hue = app.sliders["hsl.hue"]
        app.revealControl(hue, in: hslScroll)
        let originalHue = hue.value as? String
        let hslPixels = try app.canvasPixels(alongside: hue)
        hue.adjust(toNormalizedSliderPosition: number(hue) > 0 ? 0.1 : 0.9)
        XCTAssertNotEqual(hue.value as? String, originalHue)
        app.waitForDraftPixels(comparedTo: hslPixels)
        capture("HSL draft on canvas", app)
        app.buttons["hsl.cancel"].tap()
        app.waitForDraftPixels(comparedTo: hslPixels, restored: true)
        hsl.tap()
        XCTAssertTrue(hue.waitForExistence(timeout: 10))
        XCTAssertEqual(hue.value as? String, originalHue, "Cancel must leave saved HSL unchanged.")
        app.revealControl(app.buttons["hsl.resetBand"], in: hslScroll)
        app.buttons["hsl.resetBand"].tap()
        app.revealControl(hue, in: hslScroll)
        hue.adjust(toNormalizedSliderPosition: (Double(originalHue ?? "") ?? 0) > 0 ? 0.25 : 0.75)
        let savedHue = number(hue)
        app.buttons["hsl.apply"].tap()
        XCTAssertFalse(app.buttons["hsl.apply"].exists)

        let grading = app.buttons["editor.grading"]
        app.revealControl(grading, in: app.scrollViews["editor.inspector"])
        app.waitForSavedRender()
        grading.tap()
        let gradingScroll = app.scrollViews["grading.scroll"]
        XCTAssertTrue(app.buttons["grading.apply"].waitForExistence(timeout: 10))
        let strength = app.sliders["grading.strength"]
        app.revealControl(strength, in: gradingScroll)
        let originalStrength = strength.value as? String
        let luminance = app.sliders["grading.luminance"]
        app.revealControl(luminance, in: gradingScroll)
        let originalLuminance = number(luminance)
        let wheel = app.descendants(matching: .any).matching(identifier: "grading.wheel").firstMatch
        app.revealControl(wheel, in: gradingScroll)
        let gradingPixels = try app.canvasPixels(alongside: wheel)
        let center = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.1, thenDragTo: wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.2)))
        app.revealControl(strength, in: gradingScroll)
        XCTAssertNotEqual(strength.value as? String, originalStrength, "Dragging the wheel must change its strength.")
        app.waitForDraftPixels(comparedTo: gradingPixels)
        capture("Grading draft on canvas", app)
        app.buttons["grading.cancel"].tap()
        app.waitForDraftPixels(comparedTo: gradingPixels, restored: true)
        grading.tap()
        app.revealControl(strength, in: gradingScroll)
        XCTAssertEqual(strength.value as? String, originalStrength, "Cancel must leave saved grading unchanged.")
        app.revealControl(app.buttons["grading.resetZone"], in: gradingScroll)
        app.buttons["grading.resetZone"].tap()
        app.revealControl(strength, in: gradingScroll)
        strength.adjust(toNormalizedSliderPosition: 0.25)
        app.revealControl(luminance, in: gradingScroll)
        luminance.adjust(toNormalizedSliderPosition: originalLuminance > 0 ? 0.25 : 0.75)
        let savedLuminance = number(luminance)
        app.buttons["grading.apply"].tap()
        XCTAssertFalse(app.buttons["grading.apply"].exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)

        // Backgrounding must flush the saved edits before the process restarts.
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.terminate()
        app.launchStudioAsset("DP0Q0010.X3F", tool: "color")
        app.revealControl(hsl, in: app.scrollViews["editor.inspector"])
        waitUntilEnabled(hsl)
        hsl.tap()
        XCTAssertTrue(hue.waitForExistence(timeout: 10))
        XCTAssertEqual(number(hue), savedHue, accuracy: 0.001, "Stored f32 values can round the draft value.")
        app.buttons["hsl.cancel"].tap()
        app.revealControl(grading, in: app.scrollViews["editor.inspector"])
        grading.tap()
        app.revealControl(luminance, in: gradingScroll)
        XCTAssertEqual(number(luminance), savedLuminance, accuracy: 0.001)
        capture("Saved grading after restart", app)
        app.buttons["grading.cancel"].tap()
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testHSLDraftSurvivesRotationUntilCancel() throws {
        continueAfterFailure = false
        let app = XCUIApplication(), device = XCUIDevice.shared
        let initialOrientation = device.orientation
        device.orientation = .portrait
        defer { device.orientation = initialOrientation.isValidInterfaceOrientation ? initialOrientation : .portrait }
        app.launchStudioAsset("DP0Q0010.X3F", tool: "color")
        let hsl = app.buttons["editor.hsl"], hue = app.sliders["hsl.hue"], scroll = app.scrollViews["hsl.scroll"]
        let canvas = app.descendants(matching: .any)["editor.preview"].firstMatch
        func openHSL() {
            app.revealControl(hsl, in: app.scrollViews["editor.inspector"])
            waitUntilEnabled(hsl)
            hsl.tap()
            app.revealControl(hue, in: scroll)
        }
        openHSL()
        let original = try XCTUnwrap(hue.value as? String)
        hue.adjust(toNormalizedSliderPosition: number(hue) > 0 ? 0.2 : 0.8)
        let draft = try XCTUnwrap(hue.value as? String)
        XCTAssertNotEqual(draft, original)
        let status = app.staticTexts["editor.status"]
        let rendered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS[c] 'unsaved draft'"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [rendered], timeout: 120), .completed)
        XCTAssertLessThan(app.frame.width, app.frame.height)
        XCTAssertTrue(canvas.isHittable && hue.isHittable)
        XCTAssertFalse(canvas.frame.intersects(scroll.frame))
        if UIDevice.current.userInterfaceIdiom == .phone { XCTAssertLessThanOrEqual(canvas.frame.maxY, scroll.frame.minY) }
        capture("Portrait HSL draft", app)

        device.orientation = .landscapeLeft
        app.revealControl(hue, in: scroll)
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        XCTAssertTrue(canvas.isHittable && hue.isHittable)
        XCTAssertLessThanOrEqual(canvas.frame.maxX, scroll.frame.minX, "Landscape must place the inspector beside the canvas.")
        XCTAssertEqual(hue.value as? String, draft)
        XCTAssertTrue(status.label.localizedCaseInsensitiveContains("unsaved draft"))
        capture("Landscape HSL draft", app)
        app.buttons["hsl.cancel"].tap()
        XCTAssertTrue(hsl.isHittable, "Cancel must return to the Color tool.")
        XCTAssertFalse(status.label.localizedCaseInsensitiveContains("draft"))

        device.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.terminate()
        app.launchStudioAsset("DP0Q0010.X3F", tool: "color")
        openHSL()
        XCTAssertEqual(hue.value as? String, original, "Rotating must not persist the canceled draft.")
        app.buttons["hsl.cancel"].tap()
    }

    private func number(_ slider: XCUIElement) -> Double {
        Double(slider.value as? String ?? "") ?? .nan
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
