import SwiftUI
import MetalKit
import CoreImage
import os

struct PixelFrame {
    let id = UUID()
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let pixels: Data
}

// Both rectangles are normalized in the edited output, measured from its top left.
// The engine returns its actual pixel-snapped region and never upscales to maxEdge.
typealias PixelDetail = (frame: PixelFrame, region: CGRect)
typealias PixelDetailProvider = @MainActor (CGRect, Int) async -> PixelDetail?

struct PixelView: UIViewRepresentable {
    let frame: PixelFrame
    let sourceID: UUID
    var detailProvider: PixelDetailProvider? = nil
    var detailEnded: (() -> Void)? = nil

    func makeCoordinator() -> Renderer { Renderer() }

    func makeUIView(context: Context) -> Canvas {
        let view = Canvas(frame: .zero)
        view.backgroundColor = .black
        view.isAccessibilityElement = true
        view.accessibilityLabel = "Edited image preview"
        view.accessibilityHint = "Pinch to zoom, drag to pan, or double-tap to fit the image."
        let renderer = context.coordinator
        view.renderer = renderer
        renderer.view = view
        let pinch = UIPinchGestureRecognizer(target: renderer, action: #selector(Renderer.pinch(_:)))
        view.addGestureRecognizer(pinch)
        let pan = UIPanGestureRecognizer(target: renderer, action: #selector(Renderer.pan(_:)))
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        pan.delegate = renderer
        pinch.delegate = renderer
        let reset = UITapGestureRecognizer(target: renderer, action: #selector(Renderer.resetZoom))
        reset.numberOfTapsRequired = 2
        view.addGestureRecognizer(reset)
        view.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Zoom in", target: renderer, selector: #selector(Renderer.zoomIn)),
                                           UIAccessibilityCustomAction(name: "Fit image", target: renderer, selector: #selector(Renderer.resetZoom))]
        return view
    }

    func updateUIView(_ view: Canvas, context: Context) {
        context.coordinator.update(frame: frame, sourceID: sourceID, provider: detailProvider, ended: detailEnded)
    }

    static func dismantleUIView(_ view: Canvas, coordinator: Renderer) {
        view.renderer = nil
        coordinator.view = nil
        coordinator.refresh(force: true)
    }

    final class Canvas: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
        var metal: CAMetalLayer { layer as! CAMetalLayer }
        weak var renderer: Renderer?

        override init(frame: CGRect) {
            super.init(frame: frame)
            metal.device = MTLCreateSystemDefaultDevice()
            metal.framebufferOnly = false
            metal.pixelFormat = .bgra8Unorm
            metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() { super.layoutSubviews(); renderer?.refresh() }
        override func didMoveToWindow() { super.didMoveToWindow(); renderer?.refresh(force: true) }
    }

    @MainActor final class Renderer: NSObject, UIGestureRecognizerDelegate {
        weak var view: Canvas?
        private let painter = PixelPainter()
        private var base: PixelFrame?
        private var viewport = ViewportTransform()
        private var gestureStart = ViewportTransform()
        private var pinchAnchor = CGPoint.zero
        private var layout: PixelLayout?
        private var provider: PixelDetailProvider?
        private var detailEnded: (() -> Void)?
        private var releaseUsedDetail: (() -> Void)?
        private var detail: PixelDetail?
        private var sampledWidth: CGFloat = 0
        private var debounce: Task<Void, Never>?
        private var detailJob: Task<Void, Never>?
        private var settled = false
        private var generation: UInt = 0
        private var painting = false

        func update(frame: PixelFrame, sourceID: UUID, provider: PixelDetailProvider?, ended: (() -> Void)?) {
            let changed = frame.id != base?.id || sourceID != viewport.sourceID || (provider == nil) != (self.provider == nil)
            if sourceID != viewport.sourceID { endDetail() }
            self.provider = provider
            detailEnded = ended
            base = frame
            viewport.select(sourceID)
            if changed { refresh(force: true) }
        }

        @objc func resetZoom() -> Bool {
            viewport.reset()
            refresh()
            return true
        }

        @objc func zoomIn() -> Bool {
            viewport.zoom(from: viewport, scale: 2, startAnchor: .zero, anchor: .zero)
            refresh()
            return true
        }

        @objc func pinch(_ gesture: UIPinchGestureRecognizer) {
            guard let view, gesture.numberOfTouches >= 2 else { return }
            let location = gesture.location(in: view)
            let anchor = CGPoint(x: location.x - view.bounds.midX, y: location.y - view.bounds.midY)
            if gesture.state == .began { gestureStart = viewport; pinchAnchor = anchor }
            viewport.zoom(from: gestureStart, scale: gesture.scale, startAnchor: pinchAnchor, anchor: anchor)
            refresh()
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            guard let view else { return }
            let translation = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)
            guard gesture.numberOfTouches == 1 else { return }
            viewport.offset.x += translation.x
            viewport.offset.y += translation.y
            refresh()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
                || (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer)
        }

        func refresh(force: Bool = false) {
            var next: PixelLayout?
            if let base, let view, view.window != nil {
                let size = view.bounds.size
                let scale = view.traitCollection.displayScale
                let drawable = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
                let image = CGSize(width: base.width, height: base.height)
                if drawable.width > 0, drawable.height > 0, image.width > 0, image.height > 0 {
                    if view.metal.drawableSize != drawable { view.metal.drawableSize = drawable }
                    viewport.clamp(imageSize: image, viewSize: size)
                    next = PixelLayout(viewport: viewport, imageSize: image, viewSize: size, drawableSize: drawable)
                }
            }
            guard force || next != layout else { return }
            layout = next
            generation &+= 1
            debounce?.cancel()
            detailJob?.cancel()
            settled = false
            if force || provider == nil || viewport.zoom == 1 || next?.needsMorePixels != true { detail = nil }
            updateAccessibility(hasDetail: false)
            paint()
            guard viewport.zoom > 1, next?.needsMorePixels == true else { endDetail(); return }
            // A pending edit temporarily has no provider but can reuse its prepared RAW after settle.
            guard provider != nil, let next else { return }
            if let detail, next.isCovered(by: detail.region, sampledWidth: sampledWidth) { return }
            let ticket = generation
            debounce = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                guard let self, generation == ticket else { return }
                settled = true
                requestDetailIfIdle()
            }
        }

        private func endDetail() {
            let release = releaseUsedDetail
            releaseUsedDetail = nil
            release?()
        }

        private func requestDetailIfIdle() {
            // A cancelled native render may still be unwinding. Keep only the latest settled request.
            guard settled, detailJob == nil, let provider, let layout else { return }
            settled = false
            let ticket = generation
            let request = layout.detailRequest
            detailJob = Task { [weak self] in
                var result: PixelDetail?
                if !Task.isCancelled {
                    self?.releaseUsedDetail = self?.detailEnded
                    result = await provider(request.region, request.maxEdge)
                }
                guard let self else { return }
                detailJob = nil
                if generation == ticket, let result, let base,
                   CGFloat(result.frame.width) > CGFloat(base.width) * result.region.width + 0.5 ||
                   CGFloat(result.frame.height) > CGFloat(base.height) * result.region.height + 0.5 {
                    detail = result
                    sampledWidth = request.sampleWidth
                    paint()
                }
                requestDetailIfIdle()
            }
        }

        private func updateAccessibility(hasDetail: Bool) {
            let zoom = viewport.zoom == 1 ? "Fit" : "\(Int((viewport.zoom * 100).rounded()))% of fit"
            view?.accessibilityValue = "\(zoom), \(hasDetail ? "detail displayed" : "base preview")"
        }

        private func paint() {
            guard !painting, let base, let layout, let layer = view?.metal, layer.device != nil else { return }
            painting = true
            let ticket = generation, tile = detail
            let sharp = tile.map { layout.isCovered(by: $0.region, sampledWidth: sampledWidth) } ?? false
            Task { [weak self, painter] in
                let drawable = await painter.draw(base: base, detail: tile, layout: layout, layer: layer)
                guard let self else { return }
                painting = false
                // Present moving frames, but never resurrect a removed tile or announce partial coverage.
                if let drawable, self.base?.id == base.id, self.layout?.drawableSize == layout.drawableSize,
                   ticket == generation || tile == nil || tile?.frame.id == detail?.frame.id {
                    drawable.present()
                    updateAccessibility(hasDetail: ticket == generation && sharp)
                }
                if ticket != generation || tile?.frame.id != detail?.frame.id { paint() }
            }
        }
    }
}

// Geometry is shared by viewport requests and both Metal layers. Keep it in drawable pixels.
struct PixelLayout: Equatable {
    let drawableSize: CGSize
    let needsMorePixels: Bool
    private let imageRect: CGRect   // top-left origin

    init(viewport: ViewportTransform, imageSize: CGSize, viewSize: CGSize, drawableSize: CGSize) {
        self.drawableSize = drawableSize
        let scale = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height) * viewport.zoom
        let width = imageSize.width * scale, height = imageSize.height * scale
        let points = CGRect(x: (viewSize.width - width) / 2 + viewport.offset.x,
                            y: (viewSize.height - height) / 2 + viewport.offset.y, width: width, height: height)
        imageRect = points.applying(CGAffineTransform(scaleX: drawableSize.width / viewSize.width,
                                                       y: drawableSize.height / viewSize.height))
        needsMorePixels = imageRect.width > imageSize.width + 0.5 || imageRect.height > imageSize.height + 0.5
    }

    var detailRequest: (region: CGRect, maxEdge: Int, sampleWidth: CGFloat) {
        let visible = imageRect.intersection(CGRect(origin: .zero, size: drawableSize))
        let region = CGRect(x: (visible.minX - imageRect.minX) / imageRect.width,
                            y: (visible.minY - imageRect.minY) / imageRect.height,
                            width: visible.width / imageRect.width, height: visible.height / imageRect.height)
        let visibleEdge = max(visible.width, visible.height)
        let maxEdge = Int(min(4096, ceil(visibleEdge)))
        return (region, maxEdge, imageRect.width * CGFloat(maxEdge) / visibleEdge)
    }

    func isCovered(by region: CGRect, sampledWidth: CGFloat) -> Bool {
        let request = detailRequest
        // Engine placement uses Float. Tolerate subpixel roundoff, not an uncovered strip.
        let tile = destination(for: region).insetBy(dx: -0.01, dy: -0.01)
        return sampledWidth + 0.5 >= request.sampleWidth && tile.contains(destination(for: request.region))
    }

    // Core Image uses bottom-left coordinates. Place the returned snapped rect, not the request.
    func destination(for region: CGRect) -> CGRect {
        CGRect(x: imageRect.minX + region.minX * imageRect.width,
               y: drawableSize.height - imageRect.minY - region.maxY * imageRect.height,
               width: region.width * imageRect.width, height: region.height * imageRect.height)
    }
}

actor PixelPainter {
    private var context: CIContext?
    private var queue: MTLCommandQueue?
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var baseCache: (UUID, CIImage)?
    private var tileCache: (UUID, CIImage)?

    private func placed(_ frame: PixelFrame, in rect: CGRect, cache: inout (UUID, CIImage)?) -> CIImage {
        if cache?.0 != frame.id {
            cache = (frame.id, CIImage(bitmapData: frame.pixels, bytesPerRow: frame.bytesPerRow,
                                       size: CGSize(width: frame.width, height: frame.height), format: .RGBA8, colorSpace: colorSpace))
        }
        return cache!.1.transformed(by: CGAffineTransform(a: rect.width / CGFloat(frame.width), b: 0, c: 0,
                                                          d: rect.height / CGFloat(frame.height), tx: rect.minX, ty: rect.minY))
    }

    func draw(base: PixelFrame, detail: PixelDetail?, layout: PixelLayout, layer: CAMetalLayer) async -> CAMetalDrawable? {
        guard let drawable = layer.nextDrawable(),
              await render(base: base, detail: detail, layout: layout, to: drawable.texture) else { return nil }
        return drawable
    }

    func render(base: PixelFrame, detail: PixelDetail?, layout: PixelLayout, to texture: MTLTexture) async -> Bool {
        if context == nil { context = CIContext(mtlDevice: texture.device); queue = texture.device.makeCommandQueue() }
        guard let context, let command = queue?.makeCommandBuffer(),
              texture.width == Int(layout.drawableSize.width), texture.height == Int(layout.drawableSize.height) else { return false }
        let bounds = CGRect(origin: .zero, size: layout.drawableSize)
        var image = placed(base, in: layout.destination(for: CGRect(x: 0, y: 0, width: 1, height: 1)), cache: &baseCache)
        if let detail {
            image = placed(detail.frame, in: layout.destination(for: detail.region), cache: &tileCache).composited(over: image)
        } else { tileCache = nil }
        let interval = AppMetrics.signposter.beginInterval("Present")
        image = image.composited(over: CIImage(color: .black).cropped(to: bounds))
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: command)
        destination.colorSpace = colorSpace
        destination.isFlipped = true // Metal presents texture row zero at the top, not at CI's lower left.
        do { _ = try context.startTask(toRender: image, from: bounds, to: destination, at: .zero) }
        catch { AppMetrics.signposter.endInterval("Present", interval); return false }
        return await withCheckedContinuation { continuation in
            command.addCompletedHandler { buffer in
                AppMetrics.signposter.endInterval("Present", interval)
                continuation.resume(returning: buffer.status == .completed)
            }
            command.commit()
        }
    }
}

struct ViewportTransform {
    private(set) var sourceID: UUID?
    var zoom: CGFloat = 1
    var offset = CGPoint.zero

    mutating func select(_ id: UUID) {
        guard sourceID != id else { return }
        sourceID = id
        reset()
    }

    mutating func reset() { zoom = 1; offset = .zero }

    mutating func zoom(from start: ViewportTransform, scale: CGFloat, startAnchor: CGPoint, anchor: CGPoint) {
        zoom = min(max(start.zoom * scale, 1), 8)
        let ratio = zoom / start.zoom
        offset = CGPoint(x: anchor.x - (startAnchor.x - start.offset.x) * ratio,
                         y: anchor.y - (startAnchor.y - start.offset.y) * ratio)
    }

    mutating func clamp(imageSize: CGSize, viewSize: CGSize) {
        let fit = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let xLimit = max(0, (imageSize.width * fit * zoom - viewSize.width) / 2)
        let yLimit = max(0, (imageSize.height * fit * zoom - viewSize.height) / 2)
        offset.x = min(max(offset.x, -xLimit), xLimit)
        offset.y = min(max(offset.y, -yLimit), yLimit)
    }
}

enum AppMetrics {
    static let signposter = OSSignposter(subsystem: "com.sagwa.X3Fuse.native", category: "Pipeline")
}
