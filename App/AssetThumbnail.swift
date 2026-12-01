import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The tile announces the words instead of making VoiceOver spell two letters.
struct ThumbnailBadges: View {
    let raw: Bool
    let edited: Bool

    init(raw: Bool, edited: Bool) {
        self.raw = raw
        self.edited = edited
    }

    init(asset: ImportedAsset, editedIDs: Set<UUID>) {
        self.init(raw: ImageSourceTypes.isRAW(filenameExtension: (asset.sourceName as NSString).pathExtension),
                  edited: editedIDs.contains(asset.id))
    }

    var spoken: String {
        [raw ? "RAW" : nil, edited ? "Edited" : nil].compactMap { $0 }.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 2) {
            if raw { tag("R") }
            if edited { tag("E") }
        }
        .padding(4).allowsHitTesting(false).accessibilityHidden(true)
    }

    private func tag(_ letter: String) -> some View {
        Text(letter).font(.caption2.weight(.heavy)).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .padding(.horizontal, 3).frame(minWidth: 15, minHeight: 15)
            .foregroundStyle(.black).background(.white.opacity(0.94), in: .rect(cornerRadius: 3))
    }
}

/// A square-agnostic thumbnail that fills the frame its parent gives it.
/// It reads only embedded previews or bounded photo thumbnails. It never prepares a RAW image.
struct AssetThumbnail: View {
    let asset: ImportedAsset
    var root: URL = AssetStore.application.root
    /// The last load result with the asset it belongs to, so a reused view never shows another asset's image.
    @State private var loaded: (id: UUID, image: UIImage?)?

    var body: some View {
        let current = loaded?.id == asset.id ? loaded : nil
        Rectangle()
            .fill(Color(.secondarySystemBackground))
            .overlay {
                if let image = current?.image ?? ThumbnailLoader.cached(asset.id) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if current != nil {
                    VStack(spacing: 4) {
                        Image(systemName: "camera.aperture").font(.title2)
                        Text("No preview").font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: asset.id) {
                let id = asset.id
                guard ThumbnailLoader.cached(id) == nil else { return }
                let image = await ThumbnailLoader.shared.image(for: asset, root: root)
                guard !Task.isCancelled else { return }
                loaded = (id, image)
            }
    }
}

actor ThumbnailLoader {
    static let shared = ThumbnailLoader()
    static let maxPixelSize = 384
    // NSCache is thread-safe.
    private nonisolated(unsafe) static let cache: NSCache<NSUUID, UIImage> = {
        let cache = NSCache<NSUUID, UIImage>()
        cache.totalCostLimit = 96 * 1_048_576
        return cache
    }()
    private let retryAfter: Duration
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Recent failures only. A failure can be transient, such as low memory or a busy file, so it expires.
    private var failures: [UUID: ContinuousClock.Instant] = [:]

    init(retryAfter: Duration = .seconds(60)) { self.retryAfter = retryAfter }

    nonisolated static func cached(_ id: UUID) -> UIImage? { cache.object(forKey: id as NSUUID) }

    /// Returns nil when the source has no usable preview or when the caller was cancelled.
    func image(for asset: ImportedAsset, root: URL) async -> UIImage? {
        if let image = Self.cached(asset.id) { return image }
        if let failed = failures[asset.id], failed.duration(to: .now) < retryAfter { return nil }
        // ponytail: fixed limit of 3 decodes; tune if fast scrolling on old devices stalls.
        if running >= 3 { await withCheckedContinuation { waiters.append($0) } } else { running += 1 }
        defer { if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() } }
        guard !Task.isCancelled else { return nil }
        if let image = Self.cached(asset.id) { return image }
        do {
            let cgImage = try await Self.decode(asset.sourceURL(in: root), maxPixelSize: Self.maxPixelSize)
            let image = UIImage(cgImage: cgImage)
            Self.cache.setObject(image, forKey: asset.id as NSUUID, cost: cgImage.bytesPerRow * cgImage.height)
            failures[asset.id] = nil
            return image
        } catch {
            guard !(error is CancellationError), !Task.isCancelled else { return nil }
            let now = ContinuousClock.now
            failures = failures.filter { $0.value.duration(to: now) < retryAfter }
            failures[asset.id] = now
            return nil
        }
    }

    enum Source: Equatable { case sigma, raw, raster }

    /// Unknown types are treated as RAW, so they never get a full decode.
    static func source(for url: URL) -> Source {
        if ImageSourceTypes.isSigma(url) { return .sigma }
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()), !type.conforms(to: .rawImage),
              ImageSourceTypes.photos.contains(where: { type.conforms(to: $0) }) else { return .raw }
        return .raster
    }

    /// RAW: only an embedded preview, never a decode of the RAW pixels.
    /// Raster: always downsample the full image, so a small EXIF thumbnail is not stretched.
    static func options(for source: Source, maxPixelSize: Int) -> [CFString: Any] {
        let decodesImage = source != .raw
        return [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: decodesImage,
            kCGImageSourceCreateThumbnailFromImageAlways: decodesImage,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
    }

    /// Sigma RAW: the embedded camera JPEG, downsampled as a raster. Other RAW: an ImageIO embedded preview.
    /// Photos: a bounded ImageIO thumbnail of the original.
    static func decode(_ url: URL, maxPixelSize: Int) async throws -> CGImage {
        let source = source(for: url)
        guard source == .sigma else {
            return try await Task.detached(priority: .utility) {
                try thumbnail(url, options: options(for: source, maxPixelSize: maxPixelSize))
            }.value
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("x3f-thumbs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let scratch = folder.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: scratch) }
        try await OriginalConversion.convert(source: url, destination: scratch, format: .embeddedJPEG)
        try Task.checkCancellation()
        return try await Task.detached(priority: .utility) {
            try thumbnail(scratch, options: options(for: .raster, maxPixelSize: maxPixelSize))
        }.value
    }

    static func thumbnail(_ url: URL, options: [CFString: Any]) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }
}
