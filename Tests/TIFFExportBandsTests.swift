import CoreImage
import CryptoKit
import Darwin
import XCTest
@testable import X3FuseNative

final class TIFFExportBandsTests: XCTestCase {
    // Write the last strip first. Rows repeat every five, but every row/column/channel
    // differs within the period, including zero, maximum and low-byte 16-bit detail.
    private func fixture(width: Int = 13, height: Int = 7, rows: Int = 3, bits: Int = 16,
                         little: Bool = true, profile: Data? = nil) throws -> URL {
        func word(_ value: Int, _ bytes: Int) -> Data {
            Data((0..<bytes).map { UInt8(truncatingIfNeeded: value >> (8 * (little ? $0 : bytes-1-$0))) })
        }
        let strips = (height + rows-1)/rows, stride = width*3*(bits/8), fields = profile == nil ? 10 : 11
        let bitsAt = 8 + 2 + fields*12 + 4, offsetsAt = bitsAt + 6, countsAt = offsetsAt + strips*4
        let profileAt = countsAt + strips*4, dataAt = (profileAt + (profile?.count ?? 0) + 1) & ~1
        let counts = (0..<strips).map { min(rows, height-$0*rows) * stride }
        var offsets = [Int](repeating: 0, count: strips), end = dataAt
        for i in offsets.indices.reversed() { offsets[i] = end; end += counts[i] }
        var header = Data(little ? [73,73] : [77,77]) + word(42,2) + word(8,4) + word(fields,2)
        func tag(_ id: Int, _ type: Int, _ count: Int, _ value: Int) {
            header += word(id,2) + word(type,2) + word(count,4)
            header += type == 3 && count == 1 ? word(value,2) + Data([0,0]) : word(value,4)
        }
        tag(256,4,1,width); tag(257,4,1,height); tag(258,3,3,bitsAt); tag(259,3,1,1); tag(262,3,1,2)
        tag(273,4,strips,strips == 1 ? offsets[0] : offsetsAt); tag(274,3,1,6); tag(277,3,1,3)
        tag(278,4,1,rows); tag(279,4,strips,strips == 1 ? counts[0] : countsAt)
        if let profile { tag(34675,7,profile.count,profileAt) }
        header += word(0,4) + word(bits,2) + word(bits,2) + word(bits,2)
        for v in offsets + counts { header += word(v,4) }
        if let profile { header += profile }
        header += Data(repeating: 0, count: dataAt-header.count)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tif")
        try header.write(to: url, options: .withoutOverwriting)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        let max = (1 << bits)-1
        var pattern = [Data]()
        for y in 0..<5 {
            var row = Data(); row.reserveCapacity(stride)
            for i in 0..<width*3 {
                let v = (i*3251 + y*9923) & max
                row += word(i == 0 ? max : (i == 1 ? 0 : v), bits/8)
            }
            pattern.append(row)
        }
        for i in offsets.indices.reversed() {
            for y in i*rows..<min(height,(i+1)*rows) { try file.write(contentsOf: pattern[y%5]) }
        }
        return url
    }

    private func visit(_ url: URL, rows: Int, consume: (Int, Data) throws -> Void) throws {
        let metadata = try ExportBands.inspect(url: url, checkCancellation: {}).metadata
        let reader = try XCTUnwrap(TIFFExportBands.open(url: url, metadata: metadata))
        let renderer = try ExportBands.Renderer(), w = Int(metadata.width), h = Int(metadata.height)
        var buffer = [Float](repeating: 0, count: rows*w*4)
        for y in stride(from: 0, to: h, by: rows) {
            try autoreleasepool {
                let n = min(rows,h-y), image = try reader.image(y: y, rows: n)
                try renderer.packed(image, width: w, height: n, y: 0, rows: n, buffer: &buffer,
                                    checkCancellation: {}) { try consume(y,$0) }
            }
        }
    }

    private func reference(_ url: URL) throws -> [Float] {
        let full = try ImageSourceDecoder.decode(url: url, availableMemory: .max, mode: .full, checkCancellation: {})
        XCTAssertEqual(full.metadata.orientation, 6)
        var packed: [Float] = []
        for i in stride(from: 0, to: full.rgba.count, by: 4) { packed.append(contentsOf: full.rgba[i..<i+3]) }
        return packed
    }

    func testOddBandsAndStripsMatchFullFloatIncludingProfileAndOrientation() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData() as Data?)
        for bits in [8,16] { for little in [false,true] { for profile in [nil,p3] {
            let url = try fixture(bits: bits, little: little, profile: profile)
            let expected = try reference(url)
            if profile != nil { XCTAssertTrue(expected.contains(where: { $0 > 1 }), "Extended P3 red must survive.") }
            try visit(url, rows: 4) { y, packed in
                expected.withUnsafeBytes {
                    let offset = y*13*12
                    XCTAssertTrue(packed.elementsEqual($0[offset..<offset+packed.count]), "RGB\(bits), little=\(little), y=\(y)")
                }
            }
        } } }
    }

    func testCrossOSDisplayP3OptionalProfileIDPreservesPixels() throws {
        var p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData() as Data?)
        p3.resetBytes(in: 84..<100)
        // Flags and rendering intent are zero in this platform profile.
        var signed = p3
        signed.replaceSubrange(84..<100, with: Data(Insecure.MD5.hash(data: p3)))
        for data in [p3, signed] {
            let url = try fixture(profile: data), expected = try reference(url)
            try visit(url, rows: 3) { y, packed in
                expected.withUnsafeBytes { bytes in
                    let i = y*13*12
                    XCTAssertTrue(packed.elementsEqual(bytes[i..<i+packed.count]))
                }
            }
        }
        let m = try ExportBands.inspect(url: fixture(), checkCancellation: {}).metadata
        signed[84] ^= 1
        XCTAssertNil(try TIFFExportBands.open(url: fixture(profile: signed), metadata: m))
        p3[p3.count-1] ^= 1
        XCTAssertNil(try TIFFExportBands.open(url: fixture(profile: p3), metadata: m))
    }

    func testRejectsUnsupportedSemanticsAndMalformedMetadata() throws {
        let url = try fixture(), original = try Data(contentsOf: url)
        let m = try ExportBands.inspect(url: url, checkCancellation: {}).metadata
        func rejected(_ changes: (inout Data) -> Void, line: UInt = #line) throws {
            var data = original; changes(&data); try data.write(to: url)
            do {
                let result = try TIFFExportBands.open(url: url, metadata: m)
                XCTAssertNil(result, line: line)
            } catch { XCTAssertTrue(error is AppleRAWError, line: line) }
        }
        let entry = { (i: Int) in 10 + i*12 }, offsets = 140, counts = offsets+3*4
        try rejected { $0[entry(7)+8] = 4 } // Extra/alpha sample
        try rejected { $0[entry(3)+8] = 5 } // LZW
        try rejected { $0[entry(6)+8] = 2 } // Orientation inconsistent with inspection
        try rejected { $0[entry(0)+8] = 12 } // Width inconsistent with inspection
        try rejected { $0[entry(8)+8] = 0 } // Zero rows per strip
        try rejected { $0[entry(8)] = 18; $0[entry(8)+1] = 1 } // Duplicate orientation
        try rejected { $0[entry(6)] = 0x20; $0[entry(6)+1] = 0xc6 } // DNG DefaultCropSize
        try rejected { $0[entry(6)] = 0x52; $0[entry(6)+1] = 1 } // ExtraSamples
        try rejected { $0[entry(6)] = 0x1c; $0[entry(6)+1] = 1; $0[entry(6)+8] = 2 } // Planar
        try rejected { $0[entry(6)] = 0x42; $0[entry(6)+1] = 1 } // TileWidth
        try rejected { $0[entry(5)+4] = 4 } // Too many offsets
        try rejected { $0.replaceSubrange(entry(5)+8..<entry(5)+12, with: [254,255,255,255]) } // Table beyond EOF
        try rejected { $0[counts] -= 1 } // Short strip
        try rejected { $0.replaceSubrange(offsets..<offsets+4, with: [8,0,0,0]) } // Into IFD
        try rejected { $0.replaceSubrange(offsets..<offsets+4, with: $0[offsets+4..<offsets+8]) } // Overlapping strips
        try rejected { $0[entry(10)] = 8 } // More IFDs
        try rejected { $0.removeLast() }
        var crop = m; crop.defaultUserCrop = [0,0,0.5,0.5]
        try original.write(to: url)
        XCTAssertNil(try TIFFExportBands.open(url: url, metadata: crop))
        let badICC = try fixture(profile: Data(repeating: 0, count: 512))
        XCTAssertNil(try TIFFExportBands.open(url: badICC, metadata: m))
    }

    func testCancellationAtStripBoundaryAndInvalidRequests() throws {
        let url = try fixture(), m = try ExportBands.inspect(url: url, checkCancellation: {}).metadata
        XCTAssertThrowsError(try TIFFExportBands.open(url: url, metadata: m) { throw CancellationError() })
        let reader = try XCTUnwrap(TIFFExportBands.open(url: url, metadata: m))
        for (y,n) in [(-1,1),(0,0),(7,1),(0,Int.max)] { XCTAssertThrowsError(try reader.image(y: y, rows: n)) }
        var calls = 0
        XCTAssertThrowsError(try reader.image(y: 2, rows: 4) {
            calls += 1; if calls == 3 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertNoThrow(try reader.image(y: 2, rows: 4))
    }

    // Lifetime peak includes previous tests. Run alone in a fresh process (SIM_UDID is the test simulator):
    // TEST_RUNNER_X3FUSE_TEST_ISOLATED_PEAK=1 xcodebuild test -scheme X3FuseNative -configuration Release \
    //   -destination "id=$SIM_UDID" -parallel-testing-enabled NO \
    //   -only-testing:X3FuseNativeTests/TIFFExportBandsTests/test100MPPanoramaUnderOneGiB
    func test100MPPanoramaUnderOneGiB() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["X3FUSE_TEST_ISOLATED_PEAK"] == "1",
                          "The lifetime footprint gate requires an isolated, single-test process.")
        let width = 20_000, height = 5000, bytesPerRow = width*12
        let referenceURL = try fixture(width: width, height: 5, rows: 3, little: false)
        let expected = try reference(referenceURL)
        let url = try fixture(width: width, height: height, rows: 89, little: false)
        try visit(url, rows: 23) { y, band in
            try expected.withUnsafeBytes { bytes in
                try band.withUnsafeBytes { actual in
                    for row in 0..<band.count/bytesPerRow {
                        let src = ((y+row)%5)*bytesPerRow, dst = row*bytesPerRow
                        guard memcmp(bytes.baseAddress! + src, actual.baseAddress! + dst, bytesPerRow) == 0 else {
                            throw AppleRAWError("100MP float parity failed at row \(y+row).")
                        }
                    }
                }
            }
        }
        var usage = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: usage) / MemoryLayout<integer_t>.size)
        let rc = withUnsafeMutablePointer(to: &usage) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        XCTAssertEqual(rc, KERN_SUCCESS); XCTAssertGreaterThan(usage.ledger_phys_footprint_peak, 0)
        XCTAssertLessThan(usage.ledger_phys_footprint_peak, 1_073_741_824)
    }
}
