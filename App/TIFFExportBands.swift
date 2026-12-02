import CoreImage
import CryptoKit
import Foundation
import ImageIO

// Single-image classic TIFF, uncompressed chunky unsigned RGB. A tiny TIFF wrapper lets
// ImageIO interpret the samples (including byte order and color) exactly as in ImageSourceDecoder.
final class TIFFExportBands {
    static let maximumBandPixels = 512 * 1024
    private let file: FileHandle
    private let little: Bool
    private let width, height, bits, rowsPerStrip: Int
    private let offsets: [Int]
    private let profile: Data?

    private init(file: FileHandle, little: Bool, width: Int, height: Int, bits: Int,
                 rowsPerStrip: Int, offsets: [Int], profile: Data?) {
        self.file = file; self.little = little; self.width = width; self.height = height
        self.bits = bits; self.rowsPerStrip = rowsPerStrip; self.offsets = offsets; self.profile = profile
    }

    private static func matchesProfile(_ bytes: Data, _ known: Data) -> Bool {
        if bytes == known { return true }
        // macOS may omit the ICC v4 profile ID that iOS supplies for the identical color transform.
        let id = 84..<100
        guard bytes.count == known.count, bytes[8] == 4, bytes[..<id.lowerBound] == known[..<id.lowerBound],
              bytes[id.upperBound...] == known[id.upperBound...] else { return false }
        if bytes[id].allSatisfy({ $0 == 0 }) { return true }
        // ICC.1: the checksum treats flags, rendering intent and the ID itself as zero.
        var input = bytes
        for range in [44..<48, 64..<68, id] { input.resetBytes(in: range) }
        return bytes[id].elementsEqual(Insecure.MD5.hash(data: input))
    }

    static func open(url: URL, metadata: AppleRAWMetadata,
                     checkCancellation: () throws -> Void = {}) throws -> TIFFExportBands? {
        try checkCancellation()
        guard metadata.decoderIdentity == "apple-imageio-v1:public.tiff", metadata.defaultUserCrop == nil,
              metadata.width == metadata.originalWidth, metadata.height == metadata.originalHeight else { return nil }
        let file = try FileHandle(forReadingFrom: url), length = try file.seekToEnd()
        // Keep file open on success; ARC closes the FileHandle on every early exit.
        func read(_ offset: Int, _ size: Int) throws -> Data {
            try checkCancellation()
            guard UInt64(offset) <= length, UInt64(size) <= length - UInt64(offset) else {
                throw AppleRAWError("A TIFF metadata offset is outside the file.")
            }
            try file.seek(toOffset: UInt64(offset))
            guard let data = try file.read(upToCount: size), data.count == size else {
                throw AppleRAWError("The TIFF metadata is incomplete.")
            }
            return data
        }
        let header = try read(0, 8), little = header[0] == 73
        guard (little || header[0] == 77), header[0] == header[1] else { return nil }
        func uint(_ data: Data, _ i: Int, _ bytes: Int) -> Int {
            (0..<bytes).reduce(0) { $0 | Int(data[i+$1]) << (8 * (little ? $1 : bytes-1-$1)) }
        }
        guard uint(header, 2, 2) == 42 else { return nil }
        let ifd = uint(header, 4, 4)
        guard ifd >= 8, ifd.isMultiple(of: 2) else { return nil }
        let n = uint(try read(ifd, 2), 0, 2)
        guard (1...64).contains(n) else { return nil }
        let entries = try read(ifd + 2, n*12 + 4)
        guard uint(entries, n*12, 4) == 0 else { return nil }
        var ranges = [0..<8, ifd..<(ifd + 2 + entries.count)]
        var numbers = [Int: [Int]](), previousTag = -1, profile: Data?
        for i in stride(from: 0, to: n*12, by: 12) {
            let tag = uint(entries, i, 2), type = uint(entries, i+2, 2), count = uint(entries, i+4, 4)
            guard tag > previousTag else { return nil }
            previousTag = tag
            let word: Int
            switch tag {
            case 254: guard type == 4, count == 1 else { return nil }; word = 4
            case 256, 257, 278: guard [3,4].contains(type), count == 1 else { return nil }; word = type == 3 ? 2 : 4
            case 258, 339: guard type == 3, count == 3 else { return nil }; word = 2
            case 259, 262, 266, 274, 277, 284, 296, 317: guard type == 3, count == 1 else { return nil }; word = 2
            case 273, 279: guard [3,4].contains(type), (1...65_536).contains(count) else { return nil }; word = type == 3 ? 2 : 4
            case 282, 283: guard type == 5, count == 1 else { return nil }; word = 8
            case 305, 306, 315, 33432: guard type == 2, (1...8192).contains(count) else { return nil }; word = 1
            case 34675: guard type == 7, (128...1_048_576).contains(count) else { return nil }; word = 1
            default: return nil // Includes EXIF IFD, crop, transfer function, extra samples, tiles and DNG.
            }
            let size = word * count, bytes: Data
            if size <= 4 {
                bytes = entries.subdata(in: (i+8)..<(i+8+size))
            } else {
                let offset = uint(entries, i+8, 4)
                guard offset >= 8, offset.isMultiple(of: 2) else { return nil }
                bytes = try read(offset, size)
                ranges.append(offset..<(offset + size))
            }
            if tag == 34675 {
                // Unknown profiles, including malformed ICCs tolerated by ColorSync, take the regular path.
                let spaces = [CGColorSpace.sRGB, CGColorSpace.displayP3, CGColorSpace.adobeRGB1998,
                              CGColorSpace.rommrgb, CGColorSpace.linearSRGB]
                guard spaces.contains(where: { name in
                    guard let known = CGColorSpace(name: name)?.copyICCData() as Data? else { return false }
                    return matchesProfile(bytes, known)
                }) else { return nil }
                profile = bytes
            } else if type == 5 {
                guard uint(bytes, 4, 4) > 0 else { return nil }
            } else if type == 2 {
                guard bytes.last == 0 else { return nil }
            } else {
                numbers[tag] = (0..<count).map { uint(bytes, $0*word, word) }
            }
        }
        let width = Int(metadata.width), height = Int(metadata.height)
        guard width > 0, height > 0, width <= AppleRAW.maximumPixels / height, width <= maximumBandPixels,
              numbers[256] == [width], numbers[257] == [height], numbers[262] == [2], numbers[277] == [3],
              (numbers[254] ?? [0]) == [0], (numbers[259] ?? [1]) == [1], (numbers[266] ?? [1]) == [1],
              (numbers[284] ?? [1]) == [1], (numbers[317] ?? [1]) == [1], (numbers[339] ?? [1,1,1]) == [1,1,1],
              (1...8).contains(metadata.orientation), (numbers[274] ?? [1]) == [Int(metadata.orientation)],
              (1...3).contains(numbers[296]?.first ?? 2), let bits = numbers[258]?.first, [8,16].contains(bits),
              numbers[258] == [bits,bits,bits], let offsets = numbers[273], let counts = numbers[279] else { return nil }
        let rows = numbers[278]?.first ?? height, stride = width * 3 * (bits / 8)
        guard rows > 0, offsets.count == (height-1)/rows + 1, counts.count == offsets.count else { return nil }
        for (i, start) in offsets.enumerated() {
            let size = min(rows, height-i*rows) * stride
            guard size == counts[i], UInt64(start + size) <= length else { return nil }
            ranges.append(start..<(start + size))
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        guard !zip(ranges, ranges.dropFirst()).contains(where: { $0.upperBound > $1.lowerBound }) else { return nil }
        try checkCancellation()
        return TIFFExportBands(file: file, little: little, width: width, height: height, bits: bits,
                               rowsPerStrip: rows, offsets: offsets, profile: profile)
    }

    // Top-down stored rows. Orientation stays in the caller's metadata, never in this temporary image.
    func image(y: Int, rows: Int, checkCancellation: () throws -> Void = {}) throws -> CIImage {
        try checkCancellation()
        guard y >= 0, rows > 0, y <= height, rows <= height-y, rows <= Self.maximumBandPixels / width else {
            throw AppleRAWError("The requested TIFF band exceeds its geometry or memory budget.")
        }
        let stride = width * 3 * (bits / 8), n = profile == nil ? 9 : 10
        let bitsOffset = 8 + 2 + 12*n + 4, profileOffset = bitsOffset + 6
        let pixelsOffset = (profileOffset + (profile?.count ?? 0) + 1) & ~1
        var data = Data()
        data.reserveCapacity(pixelsOffset + rows*stride)
        func put(_ value: Int, _ size: Int) {
            for i in 0..<size { data.append(UInt8(truncatingIfNeeded: value >> (8 * (little ? i : size-1-i)))) }
        }
        func field(_ tag: Int, _ type: Int, _ count: Int, _ value: Int) {
            put(tag, 2); put(type, 2); put(count, 4)
            if type == 3 && count == 1 { put(value, 2); put(0, 2) } else { put(value, 4) }
        }
        put(little ? 0x4949 : 0x4d4d, 2); put(42, 2); put(8, 4); put(n, 2)
        field(256, 4, 1, width); field(257, 4, 1, rows); field(258, 3, 3, bitsOffset)
        field(259, 3, 1, 1); field(262, 3, 1, 2); field(273, 4, 1, pixelsOffset)
        field(277, 3, 1, 3); field(278, 4, 1, rows); field(279, 4, 1, rows*stride)
        if let profile { field(34675, 7, profile.count, profileOffset) }
        put(0, 4); for _ in 0..<3 { put(bits, 2) }
        if let profile { data.append(profile) }
        if !data.count.isMultiple(of: 2) { data.append(0) }
        var row = y
        while row < y+rows {
            try checkCancellation()
            let inStrip = row % rowsPerStrip, count = min(y+rows-row, rowsPerStrip-inStrip)
            try file.seek(toOffset: UInt64(offsets[row/rowsPerStrip] + inStrip*stride))
            guard let chunk = try file.read(upToCount: count*stride), chunk.count == count*stride else {
                throw AppleRAWError("The TIFF strip was truncated during export.")
            }
            data.append(chunk); row += count
        }
        try checkCancellation()
        let options = [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldAllowFloat: true] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, options),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              decoded.width == width, decoded.height == rows else { throw AppleRAWError("ImageIO could not decode the TIFF band.") }
        let image = CIImage(cgImage: decoded)
        return image.composited(over: CIImage(color: .black).cropped(to: image.extent))
    }
}
