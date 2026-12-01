import XCTest
@testable import X3FuseNative

final class StudioHistogramTests: XCTestCase {
    private func scope(_ frame: PixelFrame, _ mode: StudioScope, _ width: Int, _ height: Int) throws -> ScopeDensity {
        try XCTUnwrap(ScopeDensity(frame: frame, mode: mode, width: width, height: height))
    }

    func testWaveformAndParadeKeepHorizontalPositionAndFractionalLuma() throws {
        let row: [UInt8] = [255, 0, 0, 5, 0, 255, 0, 127, 0, 0, 255, 254, 42, 42, 42, 42]
        let frame = PixelFrame(width: 3, height: 2, bytesPerRow: 16, pixels: Data(row + row))
        let parade = try scope(frame, .rgbParade, 3, 256), wave = try scope(frame, .waveform, 3, 256)
        XCTAssertEqual(Array(wave.counts.prefix(parade.counts.count)), parade.counts)
        let area = 3 * 256
        for c in 0..<3 {
            XCTAssertEqual(parade.counts[c * area + c], 2)
            XCTAssertEqual(parade.counts[c * area + 255 * 3 + c], 0)
            XCTAssertEqual(parade.counts[c * area + 255 * 3 + (c + 1) % 3], 2)
            var weight = 0.0, position = 0.0
            for y in 0..<256 {
                let count = Double(wave.counts[3 * area + y * 3 + c]); weight += count; position += Double(y) * count
            }
            XCTAssertEqual(weight, 2, accuracy: 1e-5)
            XCTAssertEqual(position / weight, (1 - [0.2126, 0.7152, 0.0722][c]) * 255, accuracy: 1e-5)
        }
    }

    func testFractionalFootprintsKeepRampUniformEvenWhenStretched() throws {
        let ramp = (0...255).flatMap { value -> [UInt8] in [UInt8(value), UInt8(value), UInt8(value), 255] }
        let frame = PixelFrame(width: 1, height: 256, bytesPerRow: 4, pixels: Data(ramp))
        let grid = try scope(frame, .waveform, 7, 166)
        let expected = 256.0 / (7 * 166)
        XCTAssertTrue(grid.counts.allSatisfy { abs(Double($0) - expected) < 1e-6 })
        let (image, summary) = try XCTUnwrap(grid.raster())
        XCTAssertEqual(image.width, 7); XCTAssertEqual(image.height, 166)
        XCTAssertTrue(summary.contains("256 rendered preview samples"))
    }

    func testVectorscopeBinsMatchDesktopChromaTargetsAndCenterNeutrals() throws {
        let bars: [[UInt8]] = [[191, 0, 0], [191, 191, 0], [0, 191, 0], [0, 191, 191], [0, 0, 191], [191, 0, 191],
                               [0, 0, 0], [128, 128, 128], [255, 255, 255]]
        let frame = PixelFrame(width: bars.count, height: 1, bytesPerRow: bars.count * 4, pixels: Data(bars.flatMap { $0 + [255] }))
        let grid = try scope(frame, .vectorscope, 101, 101)
        // Output of desktop scopes.ts scopeDensity on the six 75% reference bars, R/Y/G/C/B/M.
        for (x, y) in [(44, 24), (24, 48), (30, 74), (56, 76), (76, 52), (70, 26)] { XCTAssertEqual(grid.counts[y * 101 + x], 1) }
        XCTAssertEqual(grid.counts[50 * 101 + 50], 3)
        XCTAssertEqual(grid.counts.reduce(0, +), 9)
    }

    func testScopeWorkIsBoundedAndMalformedFrameIsRejected() throws {
        let width = 701, height = 419, bytes = Data(repeating: 128, count: width * height * 4)
        let frame = PixelFrame(width: width, height: height, bytesPerRow: width * 4, pixels: bytes)
        let grid = try scope(frame, .vectorscope, 101, 101)
        XCTAssertEqual(grid.samples, ScopeDensity.sampleEdge * ScopeDensity.sampleEdge)
        XCTAssertEqual(grid.counts.reduce(0, +), Float(grid.samples))
        XCTAssertNil(ScopeDensity(frame: frame, mode: .waveform, width: 257, height: 1))
        XCTAssertNil(ScopeDensity(frame: PixelFrame(width: width, height: height + 1, bytesPerRow: width * 4, pixels: bytes),
                                  mode: .rgbParade, width: 64, height: 64))
    }

    func testReadsRenderedRGBAAndSkipsAlphaAndRowPadding() throws {
        let bytes = Data([255, 0, 64, 19, 123, 123, 123, 123, 255, 0, 64, 21, 99, 99, 99, 99])
        let frame = PixelFrame(width: 1, height: 2, bytesPerRow: 8, pixels: bytes)
        let histogram = try XCTUnwrap(RGBHistogram(frame: frame))
        XCTAssertEqual(histogram.peaks, [63, 0, 16])
        XCTAssertEqual(histogram.maximum, 2)
        XCTAssertEqual(histogram.bins.map { $0.reduce(0, +) }, [2, 2, 2])
    }

    func testSamplesStayBoundedAndRejectIncompleteFrame() throws {
        let width = 700, height = 400
        let pixels = Data(repeating: 47, count: width * height * 4)
        let histogram = try XCTUnwrap(RGBHistogram(frame: PixelFrame(width: width, height: height, bytesPerRow: width * 4, pixels: pixels)))
        XCTAssertGreaterThan(histogram.maximum, 0)
        XCTAssertLessThanOrEqual(histogram.maximum, RGBHistogram.sampleEdge * RGBHistogram.sampleEdge)
        XCTAssertNil(RGBHistogram(frame: PixelFrame(width: width, height: height + 1, bytesPerRow: width * 4, pixels: pixels)))
    }
}
