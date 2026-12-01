import XCTest

@MainActor
final class MediaWorkflowTests: XCTestCase {
    // Only the helper creates and seeds a simulator with this name. Do not touch Photos on other devices.
    private func launch(skipWelcome: Bool = false) throws -> (XCUIApplication, String) {
        let device = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? ""
        let prefix = "X3Fuse-MediaQA-"
        guard device.hasPrefix(prefix), let uuid = UUID(uuidString: String(device.dropFirst(prefix.count))) else {
            throw XCTSkip("Use scripts/test-media-workflow.sh to prepare an isolated simulator.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if skipWelcome { app.launchArguments.append("--skip-welcome") }
        app.launch()
        return (app, String(uuid.uuidString.prefix(8)))
    }

    func testPhotosOriginalEditExportAndRelaunch() throws {
        let (app, token) = try launch()
        let skip = app.buttons["welcome.skip"]
        XCTAssertTrue(skip.waitForExistence(timeout: 10), "Expected a fresh install with no previous Photos access")
        skip.tap()
        let authorize = app.buttons["welcome.allowPhotos"]
        XCTAssertTrue(authorize.waitForExistence(timeout: 5))
        authorize.tap()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = system.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["Allow Full Access", "Allow Access to All Photos"])).firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 15), system.debugDescription)
        allow.tap()
        let original = app.buttons["photos.asset.0"]
        // iOS 26 can expose a system button before its presentation animation accepts touches.
        if !original.waitForExistence(timeout: 4), allow.exists, allow.isHittable { allow.tap() }
        XCTAssertTrue(original.waitForExistence(timeout: 20), app.debugDescription)
        original.tap()
        let name = "Photo-\(token).jpg"
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 30), app.debugDescription)
        let changed = try changeExposure(app)
        app.buttons["Export and recipes"].tap()
        app.buttons["JPEG"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["export.share"].waitForExistence(timeout: 60), app.debugDescription)

        reopen(app, name: name, expectedExposure: changed)
        app.terminate()
        app.launch()
        app.tabBars.buttons["Photos"].tap()
        let linked = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Edited in X3Fuse"), object: original)
        XCTAssertEqual(XCTWaiter.wait(for: [linked], timeout: 15), .completed, "Show E on the exact linked Photos original.")
    }

    func testFilesPickerImportsFromOnMyIPhone() throws {
        let (app, token) = try launch(skipWelcome: true)
        let stem = "File-\(token)"
        openDocuments(app, picker: "library.importFiles", target: stem)
        let file = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", stem)).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 10), app.debugDescription)
        file.tap()
        let open = app.buttons["Open"].firstMatch
        let editor = app.navigationBars["\(stem).jpg"]
        if open.waitForExistence(timeout: 2), open.isHittable { open.tap() }
        if !editor.waitForExistence(timeout: 4), open.exists, open.isHittable { open.tap() }
        XCTAssertTrue(editor.waitForExistence(timeout: 30), app.debugDescription)
        waitForEnabled(app.sliders["editor.exposure"])
        app.terminate()
        app.launch()
        _ = libraryTile(app, name: "\(stem).jpg", value: "JPG")
    }

    func testFolderPickerImportsRealSigmaRAW() throws {
        let (app, _) = try launch(skipWelcome: true)
        openDocuments(app, picker: "library.importFolder", target: "DCIM")
        let dcim = item("DCIM", in: app)
        XCTAssertTrue(dcim.waitForExistence(timeout: 10), app.debugDescription)
        dcim.tap()
        let open = app.buttons["Open"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 10), app.debugDescription)
        open.tap()
        let bar = app.navigationBars.matching(NSPredicate(format: "identifier ENDSWITH[c] '.x3f' OR label ENDSWITH[c] '.x3f'")).firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 60), app.debugDescription)
        let name = try XCTUnwrap([bar.identifier, bar.label].first { $0.lowercased().hasSuffix(".x3f") })
        waitForRenderedPreview(app)
        app.terminate()
        app.launch()
        libraryTile(app, name: name, value: "X3F, RAW").tap()
        waitForRenderedPreview(app)
        let changed = try changeExposure(app)
        waitForRenderedPreview(app)
        reopen(app, name: name, expectedExposure: changed)
        waitForRenderedPreview(app)
    }

    private func openDocuments(_ app: XCUIApplication, picker: String, target: String) {
        let button = app.buttons[picker].firstMatch
        if !button.waitForExistence(timeout: 3) { app.buttons["library.import"].tap() }
        button.tap()
        // Files remembers its last directory between the document and folder picker tests.
        if app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", target)).firstMatch.waitForExistence(timeout: 2) { return }
        let local = item("On My iPhone", in: app)
        for _ in 0..<3 where !local.waitForExistence(timeout: 2) {
            let browse = app.buttons["Browse"].firstMatch
            XCTAssertTrue(browse.waitForExistence(timeout: 5), app.debugDescription)
            browse.tap()
        }
        XCTAssertTrue(local.waitForExistence(timeout: 5), app.debugDescription)
        local.tap()
        let documents = item("X3Fuse", in: app)
        XCTAssertTrue(documents.waitForExistence(timeout: 10), app.debugDescription)
        documents.tap()
    }

    private func changeExposure(_ app: XCUIApplication) throws -> String {
        let exposure = app.sliders["editor.exposure"]
        waitForEnabled(exposure)
        let baseline = try XCTUnwrap(exposure.value as? String)
        exposure.adjust(toNormalizedSliderPosition: 0.67)
        let changed = try XCTUnwrap(exposure.value as? String)
        XCTAssertNotEqual(changed, baseline)
        return changed
    }

    private func reopen(_ app: XCUIApplication, name: String, expectedExposure: String) {
        app.terminate()
        app.launch()
        let isRaw = name.lowercased().hasSuffix(".x3f")
        let tile = libraryTile(app, name: name, value: isRaw ? "X3F, RAW, Edited" : "JPG, Edited")
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = isRaw ? "RAW and edited badges" : "Saved edit badge"
        capture.lifetime = .keepAlways
        add(capture)
        tile.tap()
        let exposure = app.sliders["editor.exposure"]
        waitForEnabled(exposure)
        XCTAssertEqual(exposure.value as? String, expectedExposure, "The edited exposure should survive a fresh launch")
    }

    private func libraryTile(_ app: XCUIApplication, name: String, value: String) -> XCUIElement {
        let tile = app.buttons["library.asset.\(name)"]
        let status = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND value == %@", value), object: tile)
        XCTAssertEqual(XCTWaiter.wait(for: [status], timeout: 15), .completed, "Expected \(name) to announce \(value).")
        return tile
    }

    private func waitForRenderedPreview(_ app: XCUIApplication) {
        let rendered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label CONTAINS ' ms render'"), object: app.staticTexts["editor.status"])
        XCTAssertEqual(XCTWaiter.wait(for: [rendered], timeout: 120), .completed, app.debugDescription)
    }

    private func item(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", title, title + ",")).firstMatch
    }

    private func waitForEnabled(_ element: XCUIElement) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 60), .completed)
    }
}
