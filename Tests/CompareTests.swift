import XCTest
@testable import X3FuseNative

final class CompareTests: XCTestCase {
    func testOriginalKeepsSourceDefaultsButUsesCurrentFraming() throws {
        let defaults = try EditSettings(canonicalJSON: """
            {"exposure":0,"contrast":0,"denoise":6,"dngDemosaic":null,"crop":null,"rotation":0,"straighten":0,
             "pitch":0,"yaw":0,"x3iSource":"merge","film":null,"cameraProfile":"Standard"}
            """)
        let current = try EditSettings(canonicalJSON: """
            {"exposure":1.5,"contrast":40,"denoise":2,"dngDemosaic":"fast","crop":{"x":0.1,"y":0.2,"width":0.5,"height":0.6},
             "rotation":3,"straighten":-2.5,"pitch":12,"yaw":-4,"film":{"film":3},"cameraProfile":"Vivid"}
            """)
        let fields = CompareRecipe.original(defaults: defaults, current: current).fields
        // Look and source preparation stay at the validated defaults.
        XCTAssertEqual(fields["exposure"], .integer(0))
        XCTAssertEqual(fields["contrast"], .integer(0))
        XCTAssertEqual(fields["denoise"], .integer(6))
        XCTAssertEqual(fields["dngDemosaic"], .null)
        XCTAssertEqual(fields["film"], .null)
        XCTAssertEqual(fields["cameraProfile"], .string("Standard"))
        // Framing follows the edit, so both sides show the same region.
        XCTAssertEqual(fields["crop"], current.fields["crop"])
        XCTAssertEqual(fields["rotation"], .integer(3))
        XCTAssertEqual(fields["straighten"], .number(-2.5))
        XCTAssertEqual(fields["pitch"], .integer(12))
        XCTAssertEqual(fields["yaw"], .integer(-4))
        // The renderer omits the middle exposure, so a missing source must not keep the default merge.
        XCTAssertEqual(fields["x3iSource"], .string("middle_exposure"))
    }

    func testOriginalResetsMissingFramingAndKeepsMergedSource() throws {
        let defaults = try EditSettings(canonicalJSON: #"{"exposure":0,"crop":{"x":0,"y":0,"width":0.5,"height":0.5},"rotation":2}"#)
        let current = try EditSettings(canonicalJSON: #"{"exposure":2,"x3iSource":"merge"}"#)
        let fields = CompareRecipe.original(defaults: defaults, current: current).fields
        XCTAssertEqual(fields["crop"], .null)
        XCTAssertEqual(fields["rotation"], .integer(0))
        XCTAssertEqual(fields["straighten"], .number(0))
        XCTAssertEqual(fields["x3iSource"], .string("merge"))
        XCTAssertEqual(fields["exposure"], .integer(0))
    }

    func testDividerGeometry() {
        let wide = CompareSplit.fittedRect(image: CGSize(width: 3000, height: 2000), in: CGSize(width: 400, height: 800))
        XCTAssertEqual(wide.width, 400, accuracy: 0.001)
        XCTAssertEqual(wide.height, 266.667, accuracy: 0.001)
        XCTAssertEqual(wide.minY, 266.667, accuracy: 0.001)
        let tall = CompareSplit.fittedRect(image: CGSize(width: 1000, height: 2000), in: CGSize(width: 800, height: 400))
        XCTAssertEqual(tall, CGRect(x: 300, y: 0, width: 200, height: 400))
        XCTAssertEqual(CompareSplit.fittedRect(image: .zero, in: CGSize(width: 10, height: 10)), .zero)

        XCTAssertEqual(CompareSplit.fraction(atX: 350, in: tall), 0.25)
        XCTAssertEqual(CompareSplit.fraction(atX: 10, in: tall), 0)
        XCTAssertEqual(CompareSplit.fraction(atX: 900, in: tall), 1)
        XCTAssertEqual(CompareSplit.adjusted(0.5, increment: true), 0.6, accuracy: 1e-9)
        XCTAssertEqual(CompareSplit.adjusted(0.95, increment: true), 1)
        XCTAssertEqual(CompareSplit.adjusted(0.02, increment: false), 0)
    }

    func testFramesMustAlignAndConvert() throws {
        let a = PixelFrame(width: 4, height: 2, bytesPerRow: 16, pixels: Data(repeating: 255, count: 32))
        let b = PixelFrame(width: 2, height: 1, bytesPerRow: 8, pixels: Data(repeating: 0, count: 8))
        let c = PixelFrame(width: 2, height: 2, bytesPerRow: 8, pixels: Data(repeating: 0, count: 16))
        XCTAssertTrue(CompareSplit.aligned(a, b))
        XCTAssertFalse(CompareSplit.aligned(a, c))
        let image = try XCTUnwrap(CompareView.image(a))
        XCTAssertEqual(image.width, 4)
        XCTAssertEqual(image.height, 2)
        XCTAssertNil(CompareView.image(PixelFrame(width: 4, height: 2, bytesPerRow: 8, pixels: Data(count: 32))))
        XCTAssertNil(CompareView.image(PixelFrame(width: 4, height: 2, bytesPerRow: 16, pixels: Data(count: 16))))
    }
}
