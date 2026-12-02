import XCTest

final class ExportRecoverySmokeTests: XCTestCase {
    @MainActor
    func testInterruptedExportResumesAfterProcessRelaunch() throws {
        #if targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        guard let name = env["X3F_LARGE_DNG_UI_FIXTURE"], let path = env["X3FUSE_QA_APP_CONTAINER"] else {
            throw XCTSkip("Seed the 100 MP ColorChart in an isolated simulator and pass its data container to inspect synced checkpoints.")
        }
        continueAfterFailure = false
        let fm = FileManager.default
        // The simulator can rename the app's data container on install and launch. Find it again at each use.
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        func container() throws -> URL { try XCTUnwrap(try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil).filter { candidate in
            let plist = candidate.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
            guard let data = try? Data(contentsOf: plist),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String:Any] else { return false }
            return info["MCMMetadataIdentifier"] as? String == "com.sagwa.X3Fuse.native"
        }.only, "Cannot identify this isolated simulator's installed test app container") }
        func jobs() throws -> URL { try container().appendingPathComponent("Library/Application Support/ExportJobs") }
        func exports() throws -> URL { try container().appendingPathComponent("Documents/Exports") }
        func entries(_ dir: URL) throws -> [URL] {
            guard fm.fileExists(atPath: dir.path) else { return [] }
            return try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        }
        func values(_ url: URL) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String:Any])
        }
        XCTAssertEqual(try entries(exports()).count, 0, "Use a fresh simulator export directory")
        XCTAssertEqual(try entries(jobs()).count, 0, "An existing job must not be replaced")
        let app = XCUIApplication()
        app.launchEnvironment["X3FUSE_QA_EXPORT_MIB"] = "1024"
        app.launchStudioAsset(name, tool: "light")
        XCTAssertTrue(app.staticTexts["editor.previewSource"].waitForExistence(timeout: 90))
        app.openExportMenu(); app.buttons["16-bit TIFF (sRGB)"].tap() // Default TIFF is ZIP, no resize.
        let phase = app.staticTexts["export.job.progress"], share = app.buttons["export.share"]
        let height = 8000
        func interruptAfterRows(_ verb: String) throws -> String {
            var observed: String?
            let event = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard phase.exists else { return false }
                let label = phase.label
                guard let r = label.range(of: verb + " "), let n = Int(label[r.upperBound...].prefix(while: \.isNumber)),
                      n > 0, n < height, label.contains(" of \(height) ") else { return false }
                observed = label; return true
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [event], timeout: 180), .completed, "No committed, nonfinal \(verb) band")
            app.terminate()
            return try XCTUnwrap(observed)
        }
        func relaunchAndResume() {
            app.launchStudioAsset(name, tool: "light")
            let resume = app.buttons["export.job.resume"]
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: resume)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 90), .completed)
            XCTAssertFalse(share.exists, "Unfinished export is not shareable")
            resume.tap()
        }
        let preparedLabel = try interruptAfterRows("Prepared")
        XCTAssertTrue(try entries(exports()).isEmpty)
        let jobID = try XCTUnwrap(try entries(jobs()).only).lastPathComponent
        func job() throws -> URL { try jobs().appendingPathComponent(jobID) }
        let manifest = try values(job().appendingPathComponent("job.json"))
        let item = try XCTUnwrap((manifest["items"] as? [[String:Any]])?.only), itemID = try XCTUnwrap(item["id"] as? String)
        func work() throws -> URL { try job().appendingPathComponent(itemID).appendingPathComponent("work") }
        func sourceMarker() throws -> URL { try work().appendingPathComponent("source.rgb32f.checkpoint.json") }
        func developedMarker() throws -> URL { try work().appendingPathComponent(".bounded-developed-v1.json") }
        let first = try XCTUnwrap(try values(sourceMarker())["rows"] as? Int)
        XCTAssertTrue((1..<height).contains(first), "Source was not interrupted at a committed partial band: \(first)")
        relaunchAndResume()

        let renderedLabel = try interruptAfterRows("Rendered")
        XCTAssertTrue(try entries(exports()).isEmpty); XCTAssertEqual(try values(sourceMarker())["rows"] as? Int, height)
        let second = try XCTUnwrap(try values(developedMarker())["rows"] as? Int)
        XCTAssertTrue((1..<height).contains(second), "Developed spool was not interrupted at a committed partial band: \(second)")
        relaunchAndResume()

        // Observe actual private encoder bytes, not the broad controller 'Rendering …' label.
        // Filesystem sampling avoids XCTest's ~1s AX polling interval racing a fast ZIP encoder.
        let partialRoot = try work().appendingPathComponent("X3FusePublish-v1")
        let deadline = Date().addingTimeInterval(240)
        var partial: URL?, byteCount = 0
        while Date() < deadline, partial == nil {
            for dir in try entries(partialRoot) where dir.lastPathComponent.hasSuffix(".partial") {
                let file = dir.appendingPathComponent("output")
                if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 8192 { partial = file; byteCount = size; break }
            }
            if partial == nil { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        }
        app.terminate()
        let payload = try XCTUnwrap(partial, "No nonempty private encoding payload before termination")
        let stoppedBytes = try XCTUnwrap(try payload.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                                         "Encoding had already completed before termination")
        XCTAssertTrue(try entries(exports()).isEmpty)
        let developed = try values(developedMarker())
        XCTAssertEqual(developed["rows"] as? Int, height)
        let digest = try XCTUnwrap(developed["sha256"] as? String)
        relaunchAndResume()
        XCTAssertTrue(share.waitForExistence(timeout: 240)); XCTAssertFalse(app.buttons["export.job.resume"].exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        let output = try XCTUnwrap(try entries(exports()).only)
        XCTAssertTrue(output.lastPathComponent.hasSuffix("\(itemID).tif"))
        XCTAssertLessThan(stoppedBytes, try XCTUnwrap(try output.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                          "Termination must interrupt the in-progress encode, not only its final publication")
        XCTAssertFalse(fm.fileExists(atPath: try job().path), "Completed export job still present")
        let evidence: [String:Any] = ["prepared":preparedLabel, "committedSourceRows":first, "rendered":renderedLabel,
            "committedDevelopedRows":second, "encodingPartialBytesSeen":byteCount, "encodingPartialBytesStopped":stoppedBytes, "developedSHA256":digest,
            "job":jobID, "item":itemID, "output":output.lastPathComponent]
        let json = try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys])
        let a = XCTAttachment(data: json, uniformTypeIdentifier: "public.json"); a.name = "BoundedRecoveryEvidence"; a.lifetime = .keepAlways; add(a)
        print("BoundedRecoveryEvidence \(String(decoding: json, as: UTF8.self))")
        #else
        throw XCTSkip("Only use the dedicated simulator; this test intentionally terminates an exporting app.")
        #endif
    }
}

private extension Array {
    var only: Element? { count == 1 ? self[0] : nil }
}
