import CoreImage
import CryptoKit
import Darwin
import Foundation

// All entry points run on the serial engine queue, never the UI thread.
enum ExportBands {
    struct Inspection: Equatable {
        let metadata: AppleRAWMetadata
        let storedPixels: Int
        let fullDecodeBytes: UInt64

        init(_ source: AppleRAW.Prepared) {
            metadata = source.metadata
            storedPixels = source.plan.storedPixels
            fullDecodeBytes = source.plan.plannedMemory
        }
    }

    struct ResourceLimit: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    static func inspect(url: URL, whiteBalance: AppleRAW.WhiteBalance? = nil,
                        checkCancellation: () throws -> Void) throws -> Inspection {
        try autoreleasepool {
            Inspection(try ImageSourceDecoder.prepare(url: url, availableMemory: .max, mode: .full,
                        whiteBalance: whiteBalance, checkCancellation: checkCancellation))
        }
    }

    private struct Checkpoint: Codable {
        let version: Int
        let os: String
        let metadata: AppleRAWMetadata
        let rows: Int
        let method: String
        let digest: String
    }

    private static func failure() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    private static func openFile(_ url: URL, _ flags: Int32) throws -> FileHandle {
        let fd = Darwin.open(url.path, flags | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw failure() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw AppleRAWError("Unsafe export scratch file. The existing file was kept unchanged.")
        }
        return file
    }

    private static func load(_ url: URL) throws -> Checkpoint? {
        let f: FileHandle
        do { f = try openFile(url, O_RDONLY) }
        catch let e as NSError where e.domain == NSPOSIXErrorDomain && e.code == Int(ENOENT) { return nil }
        guard let data = try f.read(upToCount: 8193), data.count <= 8192 else { throw AppleRAWError("Invalid source band checkpoint.") }
        return try JSONDecoder().decode(Checkpoint.self, from: data)
    }

    private static func save(_ checkpoint: Checkpoint, _ url: URL) throws {
        let dir = url.deletingLastPathComponent(), tmp = dir.appendingPathComponent(".checkpoint-\(UUID().uuidString)")
        let f = try openFile(tmp, O_CREAT | O_EXCL | O_WRONLY)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try f.write(contentsOf: JSONEncoder().encode(checkpoint)); try f.synchronize(); try f.close()
        guard rename(tmp.path,url.path) == 0 else { throw failure() }
        let d = Darwin.open(dir.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard d >= 0 else { throw failure() }
        defer { close(d) }
        guard fsync(d) == 0 else { throw failure() }
    }

    private static func digest(_ hash: SHA256) -> String { hash.finalize().map { String(format: "%02x",$0) }.joined() }

    private static func noSpace(_ e: NSError) -> Bool {
        if e.domain == NSPOSIXErrorDomain && [Int(ENOSPC),Int(EDQUOT)].contains(e.code) { return true }
        if e.domain == NSCocoaErrorDomain && e.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
        return (e.userInfo[NSUnderlyingErrorKey] as? NSError).map(noSpace) ?? false
    }

    private static func noMemory(_ error: NSError) -> Bool {
        if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOMEM) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(noMemory) ?? false
    }

    static func prepare(url: URL, expected: Inspection, spool: URL, bandRows: Int, availableMemory: () -> UInt64,
                        checkCancellation: () throws -> Void, checkpoint: (Int) throws -> Void) throws {
        guard bandRows > 0 else { throw AppleRAWError("Invalid source band height.") }
        let reserve: UInt64 = 128 << 20
        guard availableMemory() >= reserve else { throw ResourceLimit("More app memory is needed to validate this export. Resume when memory is available.") }
        let actual = try inspect(url: url, whiteBalance: expected.metadata.preparedWhiteBalance, checkCancellation: checkCancellation)
        guard actual == expected else { throw AppleRAWError("Source, geometry, white balance or decoder changed since export was requested.") }
        let m = actual.metadata, w = Int(m.width), h = Int(m.height), os = ProcessInfo.processInfo.operatingSystemVersionString
        let total = UInt64(w*h*12), stateURL = spool.appendingPathExtension("checkpoint.json")
        var remaining = total
        do {
            let state = try load(stateURL)
            var rows = state?.rows ?? 0
            var method = state?.method ?? ""
            if let state {
                guard state.version == 2, ["linear8","tiff","full"].contains(method), state.os == os, state.metadata == m, (0...h).contains(rows) else {
                    throw AppleRAWError("This source band checkpoint is incompatible. Cancel this job to start over.")
                }
            }
            let file = try openFile(spool, state == nil ? O_RDWR | O_CREAT : O_RDWR)
            let size = try file.seekToEnd(), prefix = UInt64(rows*w*12)
            guard size >= prefix, size <= total, !(state == nil && size > 0), rows != h || size == total else {
                throw AppleRAWError("Incomplete or unrecognized source spool. Existing data was kept unchanged.")
            }
            try file.seek(toOffset: 0)
            var read: UInt64 = 0, hash = SHA256()
            while read < prefix {
                try checkCancellation()
                try autoreleasepool {
                    guard let chunk = try file.read(upToCount: Int(min(1 << 20, prefix-read))), !chunk.isEmpty else {
                        throw AppleRAWError("The source spool was truncated.")
                    }
                    hash.update(data: chunk); read += UInt64(chunk.count)
                }
            }
            guard state == nil || state?.digest == digest(hash) else { throw AppleRAWError("The source spool checksum changed. Cancel this job to start over.") }
            func saveRows(_ row: Int) throws {
                try save(Checkpoint(version: 2, os: os, metadata: m, rows: row, method: method, digest: digest(hash)), stateURL)
            }
            if rows == h {
                guard try AppleRAW.sourceHash(url, checkCancellation: checkCancellation) == m.sourceRevision else { throw AppleRAWError("The original changed during spool verification.") }
                try checkpoint(rows); return
            }
            if size > prefix { try file.truncate(atOffset: prefix) } // Discard only the uncommitted tail.
            remaining = total-prefix
            var space = statfs()
            guard fstatfs(file.fileDescriptor,&space) == 0 else { throw failure() }
            let free = UInt64(space.f_bavail) * UInt64(space.f_bsize)
            guard free >= remaining + (2 << 20) else { throw ResourceLimit("Source bands need \((remaining + (1 << 20) - 1) >> 20) MiB more scratch space plus room for the finished export. Free space and resume.") }
            var linear = try LinearDNG.open(url,m)
            let tiff = try TIFFExportBands.open(url: url, metadata: m, checkCancellation: checkCancellation)
            let maxPixels = TIFFExportBands.maximumBandPixels
            func pixelBudget() -> Int {
                let headroom = availableMemory()
                return headroom > reserve ? Int(min(UInt64(maxPixels), (headroom-reserve)/96)) : 0
            }
            if method == "full" { linear = nil }
            var renderer = linear != nil || tiff != nil ? try Renderer() : nil
            if let candidate = linear {
                let probeRows = min(max(8,bandRows),pixelBudget()/w,h)
                guard probeRows > 0, pixelBudget()/w >= candidate.minimumRows else {
                    throw ResourceLimit("More app memory is needed to verify the next linear DNG stripe.")
                }
                do {
                    if try !candidate.verifySeams(rows: probeRows, metadata: m, renderer: renderer!, checkCancellation: checkCancellation) { linear = nil }
                } catch is AppleRAWError { linear = nil } // Decoder rejected this stripe or WB: only the full reference is eligible.
            }
            let full: AppleRAWImage?
            if linear == nil && tiff == nil {
                renderer = nil
                // Hybrid only: an opaque decoder can need the entire frame, or return different
                // CFA edge samples for an ROI. Never lower its original full-resolution guard.
                let budget = availableMemory()
                guard budget >= actual.fullDecodeBytes else {
                    throw ResourceLimit("This decoder needs \((actual.fullDecodeBytes + (1 << 20) - 1) >> 20) MiB of available app memory for full-resolution pixels. Resume when that memory is available.")
                }
                full = try ImageSourceDecoder.decode(url: url, availableMemory: budget, mode: .full,
                                                     whiteBalance: m.preparedWhiteBalance, checkCancellation: checkCancellation)
                guard full?.metadata == m else { throw AppleRAWError("The full decoder no longer matches this export job.") }
            } else { full = nil }
            let nextMethod = full != nil ? "full" : (linear != nil ? "linear8" : "tiff")
            if method != nextMethod {
                // Never mix a rejected stripe prefix with full-reference pixels, even across a crash.
                method = nextMethod; hash = SHA256(); rows = 0; remaining = total
                try saveRows(0); try file.truncate(atOffset: 0); try file.seek(toOffset: 0)
            }
            var y = rows, rowLimit = bandRows, buffer = [Float]()
            while y < h {
                try checkCancellation()
                // Both the framework input AND the destination are at most one small stripe. On the
                // 100MP host probe, 400k pixels peaked at 51 MB total. Leave 128 MiB plus 96 B/pixel.
                let rowBudget = pixelBudget()/w, n = min(rowLimit,h-y,rowBudget)
                guard n > 0, rowBudget >= (linear?.minimumRows ?? 1) else { throw ResourceLimit("More app memory is needed for the next source band. Resume when memory is available.") }
                if buffer.count != n*w*4 { buffer = [Float](repeating: 0,count: n*w*4) }
                try autoreleasepool {
                    if let full {
                        for row in 0..<n {
                            try checkCancellation()
                            for x in 0..<w {
                                let i = ((y+row)*w+x)*4, j = (row*w+x)*3
                                buffer[j] = full.rgba[i]; buffer[j+1] = full.rgba[i+1]; buffer[j+2] = full.rgba[i+2]
                            }
                        }
                    } else {
                        do {
                            let image = try linear?.image(y: y,rows: n,metadata: m) ?? tiff!.image(y: y,rows: n,checkCancellation: checkCancellation)
                            try renderer!.packed(image,width: w,height: n,y: 0,rows: n,buffer: &buffer,checkCancellation: checkCancellation)
                        } catch let e as NSError where noMemory(e) && n > 1 {
                            renderer?.context.clearCaches(); buffer.removeAll(); rowLimit = n/2
                            return // No spool bytes or digest have been changed; retry these rows.
                        }
                    }
                    try buffer.withUnsafeMutableBytes {
                        let data = Data(bytesNoCopy: $0.baseAddress!,count: n*w*12,deallocator: .none)
                        try file.write(contentsOf: data); hash.update(data: data)
                    }
                    try file.synchronize()
                    if y+n == h {
                        guard try AppleRAW.sourceHash(url,checkCancellation: checkCancellation) == m.sourceRevision else {
                            throw AppleRAWError("The source changed while decoding its bands.")
                        }
                    }
                    try saveRows(y+n)
                }
                if rowLimit < n { continue }
                y += n; remaining = UInt64((h-y)*w*12); try checkpoint(y)
            }
        } catch let e as NSError where noMemory(e) {
            throw ResourceLimit("The decoder could not allocate its working memory. Resume when more app memory is available.")
        } catch let e as NSError where noSpace(e) {
            throw ResourceLimit("Disk full. Free at least \((remaining + (1 << 20) - 1) >> 20) MiB for remaining source bands plus space for the final export, then resume.")
        }
    }

    // Single-IFD, uncompressed, contiguous RGB16 LinearRaw only. Preserve all photometric
    // metadata verbatim. Unknown tags, CFA, opcodes, crops, tiles and profiles fail closed:
    // removing image rows is not a valid input transformation for a spatial RAW operation.
    struct LinearDNG {
        let file: FileHandle
        let header: Data
        let entries: [Int:Int]
        let active: Int
        let pixelOffset: Int
        let width: Int
        let height: Int
        let version: String

        static func open(_ url: URL, _ metadata: AppleRAWMetadata) throws -> Self? {
            guard url.pathExtension.lowercased() == "dng" else { return nil }
            let file = try FileHandle(forReadingFrom: url)
            let size = try file.seekToEnd()
            try file.seek(toOffset: 0)
            guard let data = try file.read(upToCount: 256 * 1024), data.count >= 12 else { return nil }
            func u16(_ at: Int) -> Int { Int(data[at]) | Int(data[at + 1]) << 8 }
            func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
            guard u32(0) == 0x002a4949, u32(4) == 8 else { return nil }
            let count = u16(8), firstData = 14 + 12 * count
            guard count <= 32, firstData <= data.count, u32(firstData-4) == 0 else { return nil }
            var e = [Int:Int](), high = firstData, ranges = [0..<firstData]
            // Exactly the simple DNG 1.x matrix pipeline: no optional processing instructions.
            let schema: [Int:(Int,ClosedRange<Int>)] = [254:(4,1...1),256:(4,1...1),257:(4,1...1),258:(3,3...3),
                259:(3,1...1),262:(3,1...1),273:(4,1...16384),274:(3,1...1),277:(3,1...1),278:(4,1...1),
                279:(4,1...16384),284:(3,1...1),50706:(1,4...4),50707:(1,4...4),50708:(2,2...128),
                50717:(4,3...3),50718:(5,2...2),50719:(3,2...2),50720:(3,2...2),50721:(10,9...9),
                50728:(5,3...3),50778:(3,1...1),50829:(4,4...4)]
            guard count == schema.count else { return nil }
            for i in 0..<count {
                let p = 10 + 12*i, tag = u16(p), type = u16(p+2), n = u32(p+4)
                guard let (t, allowed) = schema[tag], t == type, allowed.contains(n), e[tag] == nil else { return nil }
                e[tag] = p
                let bytes = [1:1,2:1,3:2,4:4,5:8,10:8][type]! * n
                if bytes > 4 {
                    let offset = u32(p+8), end = offset + bytes, range = offset..<end
                    guard end <= data.count, ranges.allSatisfy({ !$0.overlaps(range) }) else { return nil }
                    ranges.append(range); high = max(high, end)
                }
            }
            func value(_ tag: Int) -> Int { u32(e[tag]!+8) }
            let w = Int(metadata.width), h = Int(metadata.height), rps = value(278), active = value(50829)
            guard value(254) == 0, value(256) == w, value(257) == h, rps > 0,
                  value(259) == 1, value(262) == 34892, value(277) == 3, value(284) == 1,
                  (0..<3).allSatisfy({ u16(value(258)+$0*2) == 16 }), value(50719) == 0,
                  u16(e[50720]!+8) == w, u16(e[50720]!+10) == h,
                  [0,0,h,w].enumerated().allSatisfy({ u32(active+$0.offset*4) == $0.element }),
                  metadata.defaultUserCrop == nil else { return nil }
            let n = (h+rps-1)/rps
            guard u32(e[273]!+4) == n, u32(e[279]!+4) == n else { return nil }
            func strip(_ tag: Int, _ i: Int) -> Int { n == 1 ? value(tag) : u32(value(tag)+i*4) }
            let offset = strip(273,0)
            guard offset >= high, UInt64(offset + w*h*6) <= size else { return nil }
            for i in 0..<n {
                guard strip(273,i) == offset+i*rps*w*6, strip(279,i) == min(rps,h-i*rps)*w*6 else { return nil }
            }
            guard let version = metadata.decoderIdentity.split(separator: ":").dropFirst(2).first,
                  version == "8.dng" else { return nil }
            return Self(file: file, header: data.prefix(high), entries: e, active: active, pixelOffset: offset,
                        width: w, height: h, version: String(version))
        }

        // Some camera decoders refuse an extremely short image. Pad a small final band with
        // real adjacent source rows (never synthetic samples), then crop only the destination.
        var minimumRows: Int { min(height, max(8,(65536+width-1)/width)) }

        func image(y: Int, rows requested: Int, metadata: AppleRAWMetadata) throws -> CIImage {
            let rows = max(requested,minimumRows), start = min(y,height-rows)
            guard y >= 0, requested > 0, y <= height-requested, rows <= TIFFExportBands.maximumBandPixels/width else {
                throw AppleRAWError("Invalid linear DNG stripe.")
            }
            let bytes = width*rows*6
            var dng = header
            func put(_ at: Int, _ v: Int, _ n: Int = 4) {
                for i in 0..<n { dng[at+i] = UInt8(truncatingIfNeeded: v >> (8*i)) }
            }
            put(entries[257]!+8, rows); put(entries[273]!+4, 1); put(entries[273]!+8, header.count)
            put(entries[278]!+8, rows); put(entries[279]!+4, 1); put(entries[279]!+8, bytes)
            put(entries[50720]!+10, rows, 2); put(active+8, rows)
            try file.seek(toOffset: UInt64(pixelOffset+start*width*6))
            guard let pixels = try file.read(upToCount: bytes), pixels.count == bytes else { throw AppleRAWError("Incomplete linear DNG strip.") }
            dng.append(pixels)
            guard let raw = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image"),
                  let decoder = raw.supportedDecoderVersions.first(where: { $0.rawValue == version }) else {
                throw AppleRAWError("The original linear DNG decoder is unavailable for this band.")
            }
            raw.decoderVersion = decoder
            guard raw.decoderVersion == decoder, raw.orientation.rawValue == metadata.orientation, raw.properties[kCGImagePropertyDNGDictionary as String] != nil else {
                throw AppleRAWError("The band decoder does not match the validated linear DNG.")
            }
            try AppleRAW.configure(raw, baseline: metadata.baselineExposure)
            let wb = try AppleRAW.applyWhiteBalance(metadata.preparedWhiteBalance, to: raw)
            guard wb.temperature == metadata.asShotTemperature, wb.tint == metadata.asShotTint,
                  let output = raw.outputImage, output.extent == CGRect(x: 0,y: 0,width: width,height: rows) else {
                throw AppleRAWError("Linear DNG band color or geometry does not match the source.")
            }
            if requested == rows { return output }
            let dy = rows - (y-start) - requested
            return output.cropped(to: CGRect(x: 0,y: dy,width: width,height: requested))
                         .transformed(by: CGAffineTransform(translationX: 0,y: -CGFloat(dy)))
        }

        // Decoder version alone cannot prove that an OS build still processes these rows
        // independently. Compare both sides of a real seam with a differently bounded RAW decode.
        func verifySeams(rows: Int, metadata: AppleRAWMetadata, renderer: Renderer,
                         checkCancellation: () throws -> Void) throws -> Bool {
            let n = min(rows,height/2)
            guard n > 0 else { return true }
            let k = min(2,n)
            var buffer = [Float](repeating: 0,count: width*k*4)
            func edge(_ y: Int, _ row: Int) throws -> Data {
                try checkCancellation()
                return try autoreleasepool {
                    let image = try self.image(y: y,rows: n,metadata: metadata)
                    var copied = Data()
                    try renderer.packed(image,width: width,height: n,y: row,rows: k,buffer: &buffer,checkCancellation: checkCancellation) {
                        copied = $0.withUnsafeBytes { Data($0) }
                    }
                    return copied
                }
            }
            let half = n/2
            guard half >= k, n-half >= k else { return false }
            for seam in Set([n, max(n,min(height-n,height/2))]).sorted() {
                let above = try edge(seam-n,n-k), below = try edge(seam,0)
                guard try above == edge(seam-half,half-k), try below == edge(seam-half,half) else { return false }
            }
            return true
        }
    }

    final class Renderer {
        let context: CIContext
        let color: CGColorSpace
        init() throws {
            guard let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else {
                throw AppleRAWError("The linear RAW color space is unavailable.")
            }
            color = linear
            context = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
        }
        deinit { context.clearCaches() }

        func packed(_ image: CIImage, width: Int, height: Int, y: Int, rows: Int, buffer: inout [Float],
                    checkCancellation: () throws -> Void, consume: (Data) throws -> Void = { _ in }) throws {
            guard image.extent == CGRect(x: 0,y: 0,width: width,height: height), y >= 0, rows > 0,
                  y <= height-rows, buffer.count >= rows * width * 4 else {
                throw AppleRAWError("The band does not match the validated native image geometry.")
            }
            try buffer.withUnsafeMutableBufferPointer { rgba in
                let n = width * rows
                // Sentinel also catches a failed/silent partial Core Image render on a reused buffer.
                rgba.baseAddress!.update(repeating: .nan, count: n * 4)
                context.render(image, toBitmap: rgba.baseAddress!, rowBytes: width * 16,
                               bounds: CGRect(x: 0, y: Int(image.extent.height) - y - rows, width: width, height: rows),
                               format: .RGBAf, colorSpace: color)
                for p in 0..<n {
                    if p % 16384 == 0 { try checkCancellation() }
                    let i = p * 4, j = p * 3, r = rgba[i], g = rgba[i+1], b = rgba[i+2]
                    guard r.isFinite, g.isFinite, b.isFinite, rgba[i+3] == 1 else {
                        throw AppleRAWError("The native decoder returned incomplete or nonfinite band pixels.")
                    }
                    rgba[j] = r; rgba[j+1] = g; rgba[j+2] = b
                }
                try consume(Data(bytesNoCopy: rgba.baseAddress!, count: n * 12, deallocator: .none))
            }
        }
    }
}
