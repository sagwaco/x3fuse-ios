import CoreImage
import CryptoKit
import Darwin
import Foundation
import Metal

// Run each mode in its own Release process. Reference uses the unchanged full-buffer decoder.
@main struct Probe {
    static func main() {
        do { try run() } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
    }

    static func run() throws {
        let args = CommandLine.arguments
        guard args.count == 5, let rows = Int(args[3]), (1...4096).contains(rows) else {
            throw AppleRAWError("Usage: probe <inspect|reference|native|spool> SOURCE ROWS OUTPUT")
        }
        let mode = args[1], url = URL(fileURLWithPath: args[2]), out = URL(fileURLWithPath: args[4])
        let env = ProcessInfo.processInfo.environment
        let wb: AppleRAW.WhiteBalance?
        if let t = env["BAND_TEMPERATURE"], let v = Float(t), let tint = Float(env["BAND_TINT"] ?? "0") {
            wb = AppleRAW.WhiteBalance(temperature: v,tint: tint)
        } else { wb = nil }
        var details = [String:Any]()
        let start = Date(), gpu = MTLCreateSystemDefaultDevice()
        var gpuBytes = 0, hash = SHA256(), sampleBytes = 0
        func sample(_ data: Data) { hash.update(data: data); sampleBytes += data.count; gpuBytes = max(gpuBytes, gpu?.currentAllocatedSize ?? 0) }
        let metadata: AppleRAWMetadata
        switch mode {
        case "inspect": metadata = try ExportBands.inspect(url: url, whiteBalance: wb, checkCancellation: {}).metadata
        case "reference":
            let decoded = try ImageSourceDecoder.decode(url: url, availableMemory: .max, mode: .full, whiteBalance: wb, checkCancellation: {})
            metadata = decoded.metadata
            let pixels = decoded.rgba.count / 4
            var rgb = [Float](repeating: 0, count: min(65536, pixels) * 3)
            for p in stride(from: 0, to: pixels, by: 65536) {
                let n = min(pixels - p, 65536)
                for i in 0..<n { for c in 0..<3 { rgb[i*3+c] = decoded.rgba[(p+i)*4+c] } }
                rgb.withUnsafeMutableBytes { sample(Data(bytesNoCopy: $0.baseAddress!, count: n*12, deallocator: .none)) }
            }
        case "spool":
            let snapshot = try ExportBands.inspect(url: url, whiteBalance: wb, checkCancellation: {})
            metadata = snapshot.metadata
            let spool = out.deletingPathExtension().appendingPathExtension("rgb32f")
            let budget = UInt64(env["BAND_HEADROOM_MIB"] ?? "1024").map { min(65536, $0) << 20 } ?? 0
            let stop = env["BAND_STOP_AFTER"].flatMap(Int.init)
            var checkpoints = 0
            try ExportBands.prepare(url: url, expected: snapshot, spool: spool, bandRows: rows, availableMemory: { budget },
                                    checkCancellation: {}) { y in
                gpuBytes = max(gpuBytes, gpu?.currentAllocatedSize ?? 0)
                checkpoints += 1
                if let stop, y >= stop { throw AppleRAWError("Injected interruption after syncing \(y) rows.") }
            }
            details["headroomBudgetBytes"] = budget
            details["checkpointsObserved"] = checkpoints
            let file = try FileHandle(forReadingFrom: spool)
            while try autoreleasepool(invoking: {
                guard let data = try file.read(upToCount: 1 << 20), !data.isEmpty else { return false }
                sample(data); return true
            }) {}
        case "linear":
            metadata = try ExportBands.inspect(url: url, whiteBalance: wb, checkCancellation: {}).metadata
            guard let dng = try ExportBands.LinearDNG.open(url, metadata) else { throw AppleRAWError("Not a supported linear DNG") }
            let renderer = try ExportBands.Renderer(), w = dng.width, h = dng.height
            let r = min(rows, (512*1024)/w)
            var buffer = [Float](repeating: 0, count: w*r*4)
            for y in stride(from: 0, to: h, by: r) {
                let n = min(r,h-y)
                try autoreleasepool {
                    try renderer.packed(dng.image(y: y, rows: n, metadata: metadata), width: w, height: n, y: 0, rows: n,
                                        buffer: &buffer, checkCancellation: {}, consume: sample)
                }
            }
        case "diagnose":
            // Diagnostics only, including pixels rejected by production's opaque/finite checks.
            let s = try ImageSourceDecoder.prepare(url: url, availableMemory: .max, mode: .full, whiteBalance: wb, checkCancellation: {})
            metadata = s.metadata
            let image = try s.image(), renderer = try ExportBands.Renderer(), w = s.plan.width, h = s.plan.height
            var ref = [Float](repeating: .nan, count: w*h*4), band = [Float](repeating: .nan, count: w*min(rows,h)*4)
            ref.withUnsafeMutableBytes { renderer.context.render(image,toBitmap:$0.baseAddress!,rowBytes:w*16,bounds:image.extent, format:.RGBAf,colorSpace:renderer.color) }
            var mismatches=0, invalid=0, nonfinite=0, nonopaque=0, maxDelta: Float = 0
            for y in stride(from: 0,to:h,by:rows) {
                let n = min(rows,h-y)
                band.withUnsafeMutableBytes { renderer.context.render(image,toBitmap:$0.baseAddress!,rowBytes:w*16,bounds:CGRect(x:0,y:h-y-n,width:w,height:n),format:.RGBAf,colorSpace:renderer.color) }
                for i in 0..<w*n*4 {
                    let a = ref[y*w*4+i], b = band[i]
                    if !a.isFinite || (i % 4 == 3 && a != 1) {
                        if invalid == 0 { print("first invalid reference at sample \(y*w*4+i), channel \(i%4): \(a) (bits \(a.bitPattern))") }
                        invalid += 1
                    }
                    if !a.isFinite { nonfinite += 1 }
                    if i % 4 == 3 && a != 1 { nonopaque += 1 }
                    if a.bitPattern != b.bitPattern {
                        if mismatches == 0 { print("first mismatch at sample \(y*w*4+i): reference=\(a), band=\(b)") }
                        mismatches += 1; maxDelta = max(maxDelta, abs(a-b))
                    }
                }
            }
            details["mismatchedRGBASamples"] = mismatches; details["invalidReferenceSamples"] = invalid
            details["maximumAbsoluteSampleDifference"] = maxDelta
            details["nonfiniteReferenceSamples"] = nonfinite; details["nonopaqueReferencePixels"] = nonopaque
            print("RGBA sample mismatches=\(mismatches), invalid reference samples=\(invalid), max absolute difference=\(maxDelta)")
        case "native":
            let s = try ImageSourceDecoder.prepare(url: url, availableMemory: .max, mode: .full, whiteBalance: wb, checkCancellation: {})
            metadata = s.metadata
            let image = try s.image(), renderer = try ExportBands.Renderer(), w = s.plan.width, h = s.plan.height
            guard image.extent == CGRect(x: 0, y: 0, width: w, height: h) else { throw AppleRAWError("Native geometry mismatch") }
            var buffer = [Float](repeating: 0, count: min(h, rows)*w*4)
            for y in stride(from: 0, to: h, by: rows) {
                try autoreleasepool { try renderer.packed(image, width: w, height: h, y: y, rows: min(rows,h-y), buffer: &buffer,
                                                          checkCancellation: {}, consume: sample) }
            }
        default: throw AppleRAWError("Unknown probe mode")
        }
        var usage = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &usage) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) == 0 }
        }
        let report: [String: Any] = ["source":url.lastPathComponent, "mode":mode, "bandRows":rows,
            "metadata":try JSONSerialization.jsonObject(with: JSONEncoder().encode(metadata)),
            "seconds":Date().timeIntervalSince(start), "physicalFootprintPeakBytes":ok ? usage.ri_lifetime_max_phys_footprint : 0,
            "metalAllocatedBytesSampled":gpuBytes, "packedSHA256":hash.finalize().map{String(format:"%02x",$0)}.joined(),
            "packedBytes":sampleBytes, "os":ProcessInfo.processInfo.operatingSystemVersionString]
        let json = try JSONSerialization.data(withJSONObject: report.merging(details) { _, v in v }, options: [.prettyPrinted,.sortedKeys])
        try json.write(to: out, options: .atomic); print(String(decoding:json,as:UTF8.self))
    }
}
