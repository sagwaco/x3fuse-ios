import XCTest
@testable import X3FuseNative

final class RenderExportOptionsTests: XCTestCase {
    private func wire(_ options: RenderExportOptions, _ format: ExportFormat) throws -> [String: Any] {
        let data = Data(try options.engineJSON(format: format).utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testDefaultsAndAllRenderedOptions() throws {
        var options = RenderExportOptions()
        let legacy = try wire(options, .jpeg)
        XCTAssertEqual(legacy["jpegQuality"] as? Int, 95)
        XCTAssertEqual(legacy["colorProfile"] as? String, "srgb")
        XCTAssertNil(legacy["resize"])
        XCTAssertEqual(try wire(options, .tiff)["compress"] as? Bool, true)
        XCTAssertThrowsError(try wire(options, .dng))
        options.profile = .proPhotoRgb
        options.jpegQuality = 34
        options.compress = false
        options.fit = true
        options.maxWidth = "450"
        options.maxHeight = "320"
        for method in RenderExportOptions.Method.allCases {
            options.method = method
            let value = try wire(options, .tiff)
            XCTAssertEqual(value["format"] as? String, "tiff")
            XCTAssertEqual(value["colorProfile"] as? String, "proPhotoRgb")
            XCTAssertEqual(value["compress"] as? Bool, false)
            XCTAssertEqual(value["jpegQuality"] as? Int, 34)
            let resize = try XCTUnwrap(value["resize"] as? [String: Any])
            XCTAssertEqual(resize["maxWidth"] as? Int, 450)
            XCTAssertEqual(resize["maxHeight"] as? Int, 320)
            XCTAssertEqual(resize["method"] as? String, method.rawValue)
        }
    }

    func testOnlyValidSettingsReplaceSavedPreferences() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var draft = RenderExportOptions()
        draft.fit = true
        draft.maxHeight = "65535"
        draft.profile = .adobeRgb
        draft.save(to: defaults)
        XCTAssertEqual(RenderExportOptions.load(from: defaults), draft)
        let saved = draft
        for input in ["", "0", "-1", "1.5", "65536", "18446744073709551616"] {
            draft.maxWidth = input
            XCTAssertFalse(draft.isValid)
            XCTAssertThrowsError(try wire(draft, .jpeg))
            draft.save(to: defaults)
            XCTAssertEqual(RenderExportOptions.load(from: defaults), saved)
        }
        draft.fit = false
        XCTAssertNil(try wire(draft, .jpeg)["resize"])
        draft.jpegQuality = 101
        XCTAssertThrowsError(try wire(draft, .jpeg))
    }
}
