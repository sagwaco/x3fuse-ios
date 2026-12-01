import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImageSourceTypes {
    static let photos: [UTType] = [.jpeg, .heic, .heif, .png, .tiff]
    static let allowedContentTypes = photos + [.rawImage] + ["x3f", "x3i", "dng"].compactMap { UTType(filenameExtension: $0) }

    static func isSigma(_ url: URL) -> Bool { ["x3f", "x3i"].contains(url.pathExtension.lowercased()) }

    static func isRAW(filenameExtension ext: String) -> Bool {
        let ext = ext.lowercased()
        return ["dng", "x3f", "x3i"].contains(ext) || UTType(filenameExtension: ext)?.conforms(to: .rawImage) == true
    }

    static func decoderPrefix(for url: URL) -> String? {
        if url.pathExtension.lowercased() == "dng" { return "apple-raw-v1" }
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else { return nil }
        if photos.contains(type) { return "apple-imageio-v1" }
        return type.conforms(to: .rawImage) ? "apple-camera-raw-v1" : nil
    }

    static func supports(_ url: URL) -> Bool { isSigma(url) || decoderPrefix(for: url) != nil }
}

enum ImageSourceDecoder {
    // Called on EngineWorker's serial queue. Both decoders return unrotated linear sRGB;
    // the shared engine applies the single saved EXIF orientation to previews and exports.
    static func decode(url: URL, availableMemory: UInt64, mode: AppleRAW.DecodeMode, whiteBalance: AppleRAW.WhiteBalance? = nil,
                       checkCancellation: () throws -> Void) throws -> AppleRAWImage {
        if url.pathExtension.lowercased() == "dng" {
            return try AppleRAW.decode(url: url, availableMemory: availableMemory, mode: mode, whiteBalance: whiteBalance,
                                       checkCancellation: checkCancellation)
        }
        return try autoreleasepool {
            let revision = try AppleRAW.sourceHash(url, checkCancellation: checkCancellation)
            guard let prefix = ImageSourceTypes.decoderPrefix(for: url),
                  let expected = UTType(filenameExtension: url.pathExtension.lowercased()),
                  let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
                  type == expected || ([UTType.heic, .heif].contains(type) && [UTType.heic, .heif].contains(expected)),
                  CGImageSourceGetStatus(source) == .statusComplete else {
                throw AppleRAWError("The file is incomplete or its contents do not match the selected image format.")
            }
            let index = CGImageSourceGetPrimaryImageIndex(source)
            guard index < CGImageSourceGetCount(source),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any],
                  properties[kCGImagePropertyDNGDictionary as String] == nil else {
                throw AppleRAWError("The source is not a supported photo or native camera RAW image.")
            }
            let identity: String
            var baseline: Double = 0
            var asShot = AppleRAW.WhiteBalance(temperature: 6500, tint: 0)
            let orientation: UInt16, plan: AppleRAW.DecodePlan, image: CIImage, normalizeCoverage: Bool
            if type.conforms(to: .rawImage) {
                // Never fall back to the ImageIO image of a RAW: that may be its embedded JPEG.
                guard let raw = CIRAWFilter(imageURL: url), raw.supportedDecoderVersions.contains(raw.decoderVersion),
                      !raw.decoderVersion.rawValue.hasSuffix(".dng"),
                      raw.properties[kCGImagePropertyDNGDictionary as String] == nil else {
                    throw AppleRAWError("Core Image has no native RAW decoder for this camera.")
                }
                orientation = UInt16(raw.orientation.rawValue)
                let os = ProcessInfo.processInfo.operatingSystemVersionString.replacingOccurrences(of: " ", with: "_")
                identity = "\(prefix):\(os):\(type.identifier):\(raw.decoderVersion.rawValue)"
                baseline = Double(raw.baselineExposure)
                guard (1...8).contains(orientation), abs(baseline) <= 16 else { throw AppleRAWError("Invalid camera RAW metadata.") }
                try AppleRAW.configure(raw, baseline: baseline)
                asShot = try AppleRAW.applyWhiteBalance(whiteBalance, to: raw)
                plan = try decodePlan(raw.nativeSize, mode: mode, availableMemory: availableMemory)
                raw.scaleFactor = plan.scale
                try checkCancellation()
                guard let output = raw.outputImage else { throw AppleRAWError("Core Image could not decode the camera RAW.") }
                image = output
                normalizeCoverage = plan.scale < 1
            } else {
                guard whiteBalance == nil else { throw AppleRAWError("Camera white balance is not available for rendered photos.") }
                guard ImageSourceTypes.photos.contains(type),
                      let width = properties[kCGImagePropertyPixelWidth as String] as? NSNumber,
                      let height = properties[kCGImagePropertyPixelHeight as String] as? NSNumber else {
                    throw AppleRAWError("Missing photo dimensions.")
                }
                identity = "\(prefix):\(type.identifier)"
                let exif = (properties[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue ?? 1
                guard (1...8).contains(exif) else { throw AppleRAWError("Invalid photo orientation.") }
                orientation = UInt16(exif)
                plan = try decodePlan(CGSize(width: width.doubleValue, height: height.doubleValue),
                                      mode: mode, availableMemory: availableMemory)
                var options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldAllowFloat: true]
                let decoded: CGImage?
                try checkCancellation()
                if plan.scale < 1 {
                    // Some codecs need to decompress the primary image to downsample it.
                    guard availableMemory >= UInt64(plan.width * plan.height) * 16 + 128 * 1024 * 1024 else {
                        throw AppleRAWError("Not enough available memory to downsample the photo.")
                    }
                    options[kCGImageSourceCreateThumbnailFromImageAlways] = true
                    options[kCGImageSourceCreateThumbnailWithTransform] = false
                    options[kCGImageSourceThumbnailMaxPixelSize] = AppleRAW.previewMaximumEdge
                    decoded = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
                } else {
                    decoded = CGImageSourceCreateImageAtIndex(source, index, options as CFDictionary)
                }
                guard let decoded, CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else {
                    throw AppleRAWError("ImageIO could not decode the complete photo.")
                }
                let color = CIImage(cgImage: decoded)
                // The Rust renderer and its JPEG/TIFF exports are opaque. Flatten in linear light.
                image = color.composited(over: CIImage(color: .black).cropped(to: color.extent))
                normalizeCoverage = false
            }
            try checkCancellation()
            let rgba = try AppleRAW.linearPixels(image, plan: plan, availableMemory: availableMemory,
                                                 normalizeCoverage: normalizeCoverage, checkCancellation: checkCancellation)
            guard try AppleRAW.sourceHash(url, checkCancellation: checkCancellation) == revision else {
                throw AppleRAWError("The source changed during decoding. Reopen the image before editing.")
            }
            return AppleRAWImage(rgba: rgba, metadata: AppleRAWMetadata(
                width: UInt32(image.extent.width), height: UInt32(image.extent.height),
                originalWidth: UInt32(plan.width), originalHeight: UInt32(plan.height), orientation: orientation,
                sourceRevision: revision, decoderIdentity: identity, baselineExposure: baseline, asShotTemperature: asShot.temperature,
                asShotTint: asShot.tint, preparedWhiteBalance: whiteBalance),
                canExportFullResolution: plan.width * plan.height <= AppleRAW.maximumPixels)
        }
    }

    private static func decodePlan(_ size: CGSize, mode: AppleRAW.DecodeMode, availableMemory: UInt64) throws -> AppleRAW.DecodePlan {
        guard size.width >= 1, size.height >= 1, size.width * size.height <= CGFloat(AppleRAW.maximumSourcePixels),
              size.width.rounded() == size.width, size.height.rounded() == size.height else {
            throw AppleRAWError("Invalid dimensions or source above 100 megapixels.")
        }
        let plan = try AppleRAW.decodePlan(width: Int(size.width), height: Int(size.height), mode: mode)
        _ = try plan.outputDimensions(CGRect(x: 0, y: 0, width: ceil(size.width * CGFloat(plan.scale)),
            height: ceil(size.height * CGFloat(plan.scale))), availableMemory: availableMemory)
        return plan
    }
}
