import SwiftUI

struct RGBHistogram {
    let bins: [[Int]]
    let maximum: Int
    static let sampleEdge = 160
    static let binCount = 64

    init?(frame: PixelFrame) {
        guard frame.width > 0, frame.height > 0, frame.bytesPerRow > 0,
              frame.width <= frame.bytesPerRow / 4, frame.height <= frame.pixels.count / frame.bytesPerRow else { return nil }
        var bins = Array(repeating: Array(repeating: 0, count: Self.binCount), count: 3)
        // Sample a centered grid from the actual RGBA preview, never the full-resolution source.
        let dx = 1 + (frame.width - 1) / Self.sampleEdge, dy = 1 + (frame.height - 1) / Self.sampleEdge
        let complete = frame.pixels.withUnsafeBytes { raw -> Bool in
            let rgba = raw.bindMemory(to: UInt8.self)
            for y in stride(from: dy / 2, to: frame.height, by: dy) {
                if Task.isCancelled { return false }
                for x in stride(from: dx / 2, to: frame.width, by: dx) {
                    let offset = y * frame.bytesPerRow + x * 4
                    for c in 0..<3 { bins[c][Int(rgba[offset + c]) * Self.binCount / 256] += 1 }
                }
            }
            return true
        }
        guard complete else { return nil }
        self.bins = bins
        maximum = bins.compactMap { $0.max() }.max() ?? 0
    }

    var peaks: [Int] { bins.map { $0.firstIndex(of: $0.max() ?? 0) ?? 0 } }
}

enum StudioScope: String, CaseIterable, Identifiable {
    case histogram = "RGB histogram", waveform = "Luma waveform", rgbParade = "RGB parade", vectorscope = "Vectorscope"
    var id: Self { self }
}

struct StudioScopePicker: View {
    @Binding var mode: StudioScope

    var body: some View {
        Picker("Preview scope", selection: $mode) {
            ForEach(StudioScope.allCases) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.menu).accessibilityIdentifier("editor.scopePicker")
    }
}

/// Full-range, gamma-encoded Rec.709 signal math from desktop scopes.ts, not scene-linear RAW values.
struct ScopeDensity {
    static let sampleEdge = 256
    let width: Int, height: Int, samples: Int
    let mode: StudioScope
    let counts: [Float] // contiguous channel planes: R/G/B/Y, R/G/B, or chroma density

    static func chroma(_ r: Double, _ g: Double, _ b: Double) -> CGPoint {
        let y = luma(r, g, b)
        return CGPoint(x: (b - y) / (1.8556 * sqrt(0.5)), y: (r - y) / (1.5748 * sqrt(0.5)))
    }

    private static func luma(_ r: Double, _ g: Double, _ b: Double) -> Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }

    init?(frame: PixelFrame, mode: StudioScope, width: Int, height: Int) {
        guard mode != .histogram, (1...256).contains(width), (1...256).contains(height),
              frame.width > 0, frame.height > 0, frame.bytesPerRow > 0,
              frame.width <= frame.bytesPerRow / 4, frame.height <= frame.pixels.count / frame.bytesPerRow else { return nil }
        self.mode = mode; self.width = width; self.height = height
        let nx = min(frame.width, Self.sampleEdge), ny = min(frame.height, Self.sampleEdge)
        samples = nx * ny
        let area = width * height, layers = mode == .vectorscope ? 1 : (mode == .waveform ? 4 : 3)
        var density = Array(repeating: Float.zero, count: area * layers)
        let columnWidth = Double(width) / Double(nx), rowHeight = Double(height) / 256
        func splat(_ level: Double, _ layer: Int, _ left: Double, _ right: Double) {
            let top = max(0, (255 - level) * rowHeight), bottom = min(Double(height), top + rowHeight)
            for y in Int(top)..<Int(ceil(bottom)) {
                let coverageY = (min(Double(y + 1), bottom) - max(Double(y), top)) / rowHeight
                for x in Int(left)..<min(width, Int(ceil(right))) {
                    let coverageX = (min(Double(x + 1), right) - max(Double(x), left)) / columnWidth
                    density[layer * area + y * width + x] += Float(coverageY * coverageX)
                }
            }
        }
        let complete = frame.pixels.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            for row in 0..<ny {
                if Task.isCancelled { return false }
                let y = Int((Double(row) + 0.5) * Double(frame.height) / Double(ny))
                for col in 0..<nx {
                    let x = Int((Double(col) + 0.5) * Double(frame.width) / Double(nx))
                    let i = y * frame.bytesPerRow + x * 4
                    let r = Double(bytes[i]), g = Double(bytes[i + 1]), b = Double(bytes[i + 2])
                    if mode == .vectorscope {
                        let p = Self.chroma(r / 255, g / 255, b / 255)
                        let vx = min(width - 1, max(0, Int(((p.x + 1) / 2 * Double(width - 1)).rounded())))
                        let vy = min(height - 1, max(0, Int(((1 - p.y) / 2 * Double(height - 1)).rounded())))
                        density[vy * width + vx] += 1
                    } else {
                        // Fractional footprints conserve sample weight and fill columns even for a one-pixel-wide crop.
                        let left = Double(col) * columnWidth, right = Double(col + 1) * columnWidth
                        splat(r, 0, left, right); splat(g, 1, left, right); splat(b, 2, left, right)
                        if mode == .waveform { splat(Self.luma(r, g, b), 3, left, right) }
                    }
                }
            }
            return true
        }
        guard complete else { return nil }
        counts = density
    }

    func raster() -> (CGImage, String)? {
        let area = width * height, gap = 2
        let outWidth = mode == .rgbParade ? width * 3 + gap * 2 : width
        var rgba = [UInt8](repeating: 0, count: outWidth * height * 4)
        var peaks: [Int] = []
        for channel in 0..<(counts.count / area) {
            if Task.isCancelled { return nil }
            let start = channel * area
            let layer = counts[start..<(start + area)]
            guard let peak = layer.indices.max(by: { layer[$0] < layer[$1] }), layer[peak] > 0 else { return nil }
            peaks.append(peak - start)
            let gain = (channel == 3 ? 160.0 : 235.0) / log1p(Double(layer[peak]))
            for i in layer.indices where layer[i] > 0 {
                let index = i - start, x = index % width + (mode == .rgbParade ? channel * (width + gap) : 0)
                let dest = (index / width * outWidth + x) * 4, brightness = Int((log1p(Double(layer[i])) * gain).rounded())
                if channel == 3 || mode == .vectorscope {
                    for c in 0..<3 { rgba[dest + c] = UInt8(min(255, Int(rgba[dest + c]) + brightness)) }
                } else { rgba[dest + channel] = UInt8(brightness) }
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: outWidth, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: outWidth * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        let levels = peaks.map { Int((100 * (1 - Double($0 / width) / Double(max(1, height - 1)))).rounded()) }
        let summary: String
        switch mode {
        case .vectorscope:
            let col = Double(peaks[0] % width) / Double(max(1, width - 1)), row = Double(peaks[0] / width) / Double(max(1, height - 1))
            summary = "Densest chroma bin: Cb \(Int(((2 * col - 1) * 100).rounded()))%, Cr \(Int(((1 - 2 * row) * 100).rounded()))%."
        case .rgbParade: summary = "Densest signal bins: red \(levels[0])%, green \(levels[1])%, blue \(levels[2])%."
        case .waveform: summary = "Densest luma bin: \(levels[3])%. White is luma; color traces are RGB."
        case .histogram: return nil
        }
        return (image, "\(samples) rendered preview samples. " + summary)
    }
}

struct StudioHistogram: View {
    let frame: PixelFrame
    var mode: StudioScope = .histogram

    var body: some View {
        if mode == .histogram { RGBHistogramOverlay(frame: frame) }
        else { DensityOverlay(frame: frame, mode: mode).id(mode) }
    }
}

private struct DensityOverlay: View {
    let frame: PixelFrame, mode: StudioScope
    @State private var plot: (CGImage, String)?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(mode.rawValue).font(.caption2.monospaced().weight(.semibold)).foregroundStyle(.white)
            Canvas { context, size in
                guard let (image, _) = plot else { return }
                let side = min(size.width, size.height)
                let rect = mode == .vectorscope
                    ? CGRect(x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
                    : CGRect(x: 19, y: 0, width: max(0, size.width - 19), height: size.height)
                context.draw(Image(decorative: image, scale: 1), in: rect)
                if mode == .vectorscope {
                    let radius = rect.width / 2
                    var guides = Path(ellipseIn: rect)
                    guides.addEllipse(in: rect.insetBy(dx: radius / 2, dy: radius / 2))
                    guides.move(to: CGPoint(x: rect.midX, y: rect.minY)); guides.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
                    guides.move(to: CGPoint(x: rect.minX, y: rect.midY)); guides.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
                    context.stroke(guides, with: .color(.white.opacity(0.45)), lineWidth: 0.5)
                    let angle = 123.0 * Double.pi / 180
                    var skin = Path(); skin.move(to: CGPoint(x: rect.midX, y: rect.midY))
                    skin.addLine(to: CGPoint(x: rect.midX + radius * cos(angle), y: rect.midY - radius * sin(angle)))
                    context.stroke(skin, with: .color(.orange.opacity(0.8)), style: StrokeStyle(lineWidth: 0.6, dash: [2, 2]))
                    for (name, r, g, b) in [("R", 0.75, 0.0, 0.0), ("Y", 0.75, 0.75, 0), ("G", 0, 0.75, 0), ("C", 0, 0.75, 0.75), ("B", 0, 0, 0.75), ("M", 0.75, 0, 0.75)] {
                        let p = ScopeDensity.chroma(r, g, b), target = CGPoint(x: rect.midX + p.x * radius, y: rect.midY - p.y * radius)
                        context.stroke(Path(CGRect(x: target.x - 2, y: target.y - 2, width: 4, height: 4)), with: .color(.white.opacity(0.7)), lineWidth: 0.6)
                        context.draw(Text(name).font(.system(size: 8)).foregroundStyle(.white), at: CGPoint(x: target.x + p.x * 9, y: target.y - p.y * 9))
                    }
                } else {
                    for n in 0...4 {
                        let y = rect.height * CGFloat(n) / 4
                        var guide = Path(); guide.move(to: CGPoint(x: rect.minX, y: y)); guide.addLine(to: CGPoint(x: rect.maxX, y: y))
                        context.stroke(guide, with: .color(.white.opacity(0.28)), lineWidth: 0.5)
                        if n.isMultiple(of: 2) {
                            context.draw(Text("\(100 - 25 * n)%").font(.system(size: 7)).foregroundStyle(.white),
                                         at: CGPoint(x: rect.minX - 2, y: max(4, min(rect.height - 4, y))), anchor: .trailing)
                        }
                    }
                }
            }
        }
        .padding(7).background(.black.opacity(0.8), in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.18)) }
        .accessibilityElement(children: .ignore).accessibilityLabel("Rendered \(mode.rawValue)")
        .accessibilityValue(plot?.1 ?? "Calculating").accessibilityIdentifier("editor.previewScope")
        .task(id: frame.id) {
            let job = Task.detached(priority: .utility) { [frame, mode] in
                let width = mode == .vectorscope ? 101 : (mode == .rgbParade ? 56 : 160)
                return ScopeDensity(frame: frame, mode: mode, width: width, height: mode == .vectorscope ? 101 : 96)?.raster()
            }
            let result = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            if !Task.isCancelled { plot = result }
        }
    }
}

private struct RGBHistogramOverlay: View {
    let frame: PixelFrame
    @State private var histogram: RGBHistogram?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("RGB").font(.caption2.monospaced().weight(.semibold))
            Canvas { context, size in
                guard let histogram, histogram.maximum > 0 else { return }
                let colors: [Color] = [.red, .green, .blue]
                let step = size.width / CGFloat(RGBHistogram.binCount)
                context.blendMode = .plusLighter
                for channel in 0..<3 {
                    var trace = Path()
                    trace.move(to: CGPoint(x: 0, y: size.height))
                    for (i, n) in histogram.bins[channel].enumerated() {
                        let y = size.height * (1 - CGFloat(n) / CGFloat(histogram.maximum))
                        trace.addLine(to: CGPoint(x: CGFloat(i) * step, y: y))
                        trace.addLine(to: CGPoint(x: CGFloat(i + 1) * step, y: y))
                    }
                    trace.addLine(to: CGPoint(x: size.width, y: size.height))
                    trace.closeSubpath()
                    context.fill(trace, with: .color(colors[channel].opacity(0.65)))
                }
            }
        }
        .padding(7).background(.black.opacity(0.8), in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.18)) }
        .accessibilityElement(children: .ignore).accessibilityLabel("Rendered RGB histogram")
        .accessibilityValue(accessibilitySummary).accessibilityIdentifier("editor.histogram")
        .task(id: frame.id) {
            let job = Task.detached(priority: .utility) { [frame] in RGBHistogram(frame: frame) }
            let sample = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            if !Task.isCancelled { histogram = sample }
        }
    }

    private var accessibilitySummary: String {
        guard let histogram else { return "Calculating" }
        let peaks = histogram.peaks.map { $0 * 100 / (RGBHistogram.binCount - 1) }
        return "Most frequent levels: red \(peaks[0]) percent, green \(peaks[1]) percent, blue \(peaks[2]) percent."
    }
}
