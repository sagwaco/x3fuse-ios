import XCTest
@testable import X3FuseNative

final class OriginalConversionTests: XCTestCase {
    func testJPEGWithoutRAWOrEditAndExistingDestinationSurvives() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("original.x3f")
        let out = dir.appendingPathComponent("preview.jpg")
        // A valid X3F directory containing only a four-byte JPEG section, no CAMF or pixels.
        let input = try XCTUnwrap(Data(base64Encoded: "Rk9WYgAAAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFNFQ2kAAAIAAgAAABIAAAABAAAAAQAAAAAAAAD/2P/ZU0VDZAAAAgABAAAAKAAAACAAAAAAAAAASAAAAA=="))
        try input.write(to: source)
        let warnings = try await OriginalConversion.convert(source: source, destination: out, format: .embeddedJPEG)
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertEqual(try Data(contentsOf: out), Data([0xff, 0xd8, 0xff, 0xd9]))
        let sentinel = Data("keep me".utf8)
        try sentinel.write(to: out)
        do {
            try await OriginalConversion.convert(source: source, destination: out, format: .embeddedJPEG)
            XCTFail("Conversion replaced an existing file")
        } catch {
            XCTAssertEqual(try Data(contentsOf: out), sentinel)
        }
        XCTAssertEqual(try Data(contentsOf: source), input)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)), ["original.x3f", "preview.jpg"])
    }

    func testOnlyApplicableOptionsReachEachFormat() throws {
        var options = OriginalConversionOptions()
        options.highlightRecovery = true
        options.denoiseIntensity = 4
        options.noise.algorithm = .bm3d
        options.profile = .adobeRgb
        options.mode = .classicBlue
        func wire(_ format: OriginalConversion.Format) throws -> [String: Any] {
            let data = Data(try options.engineJSON(for: format).utf8)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let dng = try wire(.dng)
        XCTAssertEqual(Set(dng.keys), ["compress", "highlightRecovery", "denoiseOptions", "denoiseIntensity"])
        XCTAssertEqual(dng["highlightRecovery"] as? Bool, true)
        XCTAssertEqual(dng["denoiseIntensity"] as? Int, 4)
        XCTAssertEqual((dng["denoiseOptions"] as? [String: Any])?["algorithm"] as? String, "bm3d")
        let tiff = try wire(.tiff)
        XCTAssertEqual(tiff["colorProfile"] as? String, "adobeRgb")
        XCTAssertEqual(tiff["colorMode"] as? String, "FOV Classic Blue")
        XCTAssertNil(tiff["highlightRecovery"])
        options.cineon = true
        XCTAssertEqual(try wire(.tiff)["cineon"] as? Bool, true)
        XCTAssertNil(try wire(.tiff)["colorMode"])
        options.profile = .none
        XCTAssertEqual(try wire(.tiff)["cineon"] as? Bool, false)
        options.noise.nlm.chromaSearch = 2
        XCTAssertThrowsError(try wire(.tiff))
        XCTAssertThrowsError(try wire(.dng))
        XCTAssertTrue(try wire(.embeddedJPEG).isEmpty)
    }

    func testMigrationAndInvalidDraftPreserveSavedOptions() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "originalExport.v1.compress")
        defaults.set(true, forKey: "originalExport.v1.highlightRecovery")
        var options = OriginalConversionOptions.load(from: defaults)
        XCTAssertTrue(options.compress)
        XCTAssertTrue(options.highlightRecovery)
        options.compress = false
        options.profile = .proPhotoRgb
        options.noise.nlm.chromaPatch = 7
        options.save(to: defaults)
        let saved = OriginalConversionOptions.load(from: defaults)
        XCTAssertEqual(saved, options)
        options.denoiseIntensity = 11
        options.save(to: defaults)
        XCTAssertEqual(OriginalConversionOptions.load(from: defaults), saved)
    }

    func testCancelledJobDoesNotPublish() async throws {
        let dir = FileManager.default.temporaryDirectory
        let out = dir.appendingPathComponent(UUID().uuidString)
        let job = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await OriginalConversion.convert(source: out, destination: out, format: .tiff)
        }
        do {
            try await job.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
        }
    }
}
