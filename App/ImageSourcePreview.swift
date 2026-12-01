import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImageSourcePreview {
    static func cgImage(_ frame: PixelFrame) throws -> CGImage {
        guard (1...1536).contains(frame.width), (1...1536).contains(frame.height),
              frame.bytesPerRow == frame.width * 4, frame.pixels.count == frame.height * frame.bytesPerRow,
              let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: frame.pixels as CFData),
              let image = CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: frame.bytesPerRow, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw AppleRAWError("Invalid preview frame.")
        }
        return image
    }

    // Only the bounded, oriented sRGB display frame is encoded. Never resize or label it as a full export.
    static func writeJPEG(_ frame: PixelFrame, to url: URL, beforePublishing: () throws -> Void) throws {
        let image = try cgImage(frame)
        let files = FileManager.default
        let parent = try AssetStore.stagingParent(beside: url.deletingLastPathComponent())
        let staging = parent.appendingPathComponent(".preview-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let pending = staging.appendingPathComponent("preview.jpg")
        guard let writer = CGImageDestinationCreateWithURL(pending as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw AppleRAWError("Could not create the preview JPEG.")
        }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw AppleRAWError("Could not finish the preview JPEG.") }
        try beforePublishing()
        try files.linkItem(at: pending, to: url)
    }
}
