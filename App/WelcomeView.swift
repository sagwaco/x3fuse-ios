import Photos
import SwiftUI

/// First-run intro pager. The last page invites photo access.
/// The view requests access only when the user taps the button on that page.
/// `onFinish` runs once. Its value is true only when that request gives full or limited access.
/// "Use Files Only" and a denied request give false.
struct WelcomeView: View {
    let onFinish: (_ photosGranted: Bool) -> Void

    @State private var page = 0
    @State private var finishing = false
    @State private var controlsHeight: CGFloat = 120
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private static let pages = WelcomePage.all
    private var lastPage: Int { Self.pages.count - 1 }
    private var isLast: Bool { page == lastPage }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                TabView(selection: $page) {
                    ForEach(Self.pages.indices, id: \.self) { index in
                        WelcomePageView(
                            page: Self.pages[index],
                            index: index,
                            insets: geo.safeAreaInsets,
                            bottomReserve: geo.safeAreaInsets.bottom + controlsHeight,
                            compact: verticalSizeClass == .compact,
                            animating: !reduceMotion && abs(index - page) <= 1
                        )
                        .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
                // After rotation, a page TabView can ignore selection changes. A new identity per size rebuilds it at `page`.
                .id("\(Int(geo.size.width))x\(Int(geo.size.height))")

                VStack {
                    skipButton
                    Spacer(minLength: 0)
                    controls
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controlsHeight = $0 }
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .onChange(of: page) { _, newValue in
            AccessibilityNotification.Announcement(Self.pages[newValue].title).post()
        }
    }

    private var skipButton: some View {
        HStack {
            Spacer()
            if !isLast {
                Button("Skip") { go(to: lastPage) }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(.white)
                    .accessibilityHint("Goes to the photo access step.")
                    .accessibilityIdentifier("welcome.skip")
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .frame(minHeight: 44)
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private var controls: some View {
        VStack(spacing: 16) {
            PageDots(page: page, count: Self.pages.count, go: go)
            if isLast {
                let layout = verticalSizeClass == .compact
                    ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
                layout {
                    Button(action: requestAccess) {
                        Text("Allow Photo Access").foregroundStyle(.black).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("welcome.allowPhotos")
                    Button { finish(photosGranted: false) } label: {
                        Text("Use Files Only").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint("Skips photo access. You can import from the Files app.")
                    .accessibilityIdentifier("welcome.filesOnly")
                }
                .disabled(finishing)
            } else {
                Button { go(to: page + 1) } label: {
                    Text("Continue").foregroundStyle(.black).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("welcome.continue")
            }
        }
        .tint(.white)
        .controlSize(.large)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .frame(maxWidth: verticalSizeClass == .compact ? 560 : 420)
        .padding(.horizontal, 24)
        .padding(.bottom, verticalSizeClass == .compact ? 8 : 16)
    }

    private func go(to target: Int) {
        let clamped = min(max(target, 0), lastPage)
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.45)) { page = clamped }
    }

    private func requestAccess() {
        guard !finishing else { return }
        finishing = true
        Task {
            // Every result finishes the intro. Only the value tells the caller what happened.
            let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            onFinish(status == .authorized || status == .limited)
        }
    }

    private func finish(photosGranted: Bool) {
        guard !finishing else { return }
        finishing = true
        onFinish(photosGranted)
    }
}

// MARK: Pages

private struct WelcomePage {
    enum Art { case brand, layers, film, library }
    let title: String
    let message: String
    let art: Art

    static let all = [
        WelcomePage(title: "Welcome to X3Fuse",
                    message: "Develop Sigma X3F and DNG RAW files with a native engine made for iPhone and iPad.",
                    art: .brand),
        WelcomePage(title: "Every layer of light",
                    message: "Foveon sensors stack three color layers at each pixel. X3Fuse reads all of them to keep fine color detail.",
                    art: .layers),
        WelcomePage(title: "Color with character",
                    message: "Shape your images with curves, camera matching profiles, and film looks with grain and halation.",
                    art: .film),
        WelcomePage(title: "Bring in your photos",
                    message: "Allow photo access to find RAW files in your library, or use the Files app only. X3Fuse copies each file and keeps the original unchanged.",
                    art: .library),
    ]
}

private struct WelcomePageView: View {
    let page: WelcomePage
    let index: Int
    let insets: EdgeInsets
    let bottomReserve: CGFloat
    let compact: Bool
    let animating: Bool
    @State private var textHeight: CGFloat = 150

    var body: some View {
        GeometryReader { geo in
            let top = insets.top + 52
            let textBottom = geo.size.height - bottomReserve - (compact ? 10 : 12)
            let textTop = max(top, textBottom - textHeight)
            let bottom = max(top + 80, textTop - 12)
            let stage = CGRect(x: insets.leading, y: top,
                               width: geo.size.width - insets.leading - insets.trailing, height: bottom - top)
            ZStack(alignment: .bottom) {
                TimelineView(.animation(paused: !animating)) { context in
                    // A fixed time gives a still, well-composed frame when motion is off.
                    let t = animating ? context.date.timeIntervalSinceReferenceDate : 2
                    art(size: geo.size, stage: stage, t: t)
                }
                .accessibilityHidden(true)

                // The scrim is dark from the measured top of the text down, so text and buttons stay readable on any art.
                let height = max(geo.size.height, 1)
                let solid = max(0, min(1, (textTop - 8) / height))
                let fade = max(0, solid - (compact ? 60 : 140) / height)
                LinearGradient(stops: [.init(color: .black.opacity(0), location: fade),
                                       .init(color: .black.opacity(0.8), location: solid),
                                       .init(color: .black.opacity(0.95), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .accessibilityHidden(true)

                GeometryReader { textGeo in
                    ScrollView {
                        text
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
                            .frame(maxWidth: .infinity, minHeight: textGeo.size.height, alignment: .bottom)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicatorsFlash(onAppear: true)
                }
                .padding(.top, top)
                .padding(.bottom, bottomReserve + (compact ? 10 : 12))
                .padding(.leading, insets.leading + 24)
                .padding(.trailing, insets.trailing + 24)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }

    private var text: some View {
        VStack(spacing: compact ? 6 : 12) {
            Text(page.title)
                .font((compact ? Font.title : .largeTitle).weight(.bold))
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("welcome.title.\(index)")
            Text(page.message)
                .font(compact ? .callout : .body)
                .foregroundStyle(.white.opacity(0.84))
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 560)
        .shadow(color: .black.opacity(0.5), radius: 8)
    }

    @ViewBuilder
    private func art(size: CGSize, stage: CGRect, t: Double) -> some View {
        switch page.art {
        case .brand: BrandArt(stage: stage, t: t)
        case .layers: LayersArt(stage: stage, t: t)
        case .film: FilmArt(size: size, stage: stage, t: t)
        case .library: LibraryArt(t: t)
        }
    }
}

private struct PageDots: View {
    let page: Int
    let count: Int
    let go: (Int) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { index in
                Capsule()
                    .fill(.white.opacity(index == page ? 1 : 0.38))
                    .frame(width: index == page ? 22 : 8, height: 8)
            }
        }
        .frame(minHeight: 24)
        .accessibilityElement()
        .accessibilityLabel("Page")
        .accessibilityValue("\(page + 1) of \(count)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: go(page + 1)
            case .decrement: go(page - 1)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("welcome.pageIndicator")
    }
}

// MARK: Art

private struct BrandArt: View {
    let stage: CGRect
    let t: Double

    var body: some View {
        let side = max(80, min(stage.width * 0.5, stage.height * 0.78, 280))
        ZStack {
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.04, green: 0.03, blue: 0.06)))
                context.addFilter(.blur(radius: min(size.width, size.height) * 0.16))
                let blobs: [(Color, Double, Double, Double)] = [
                    (Color(red: 1.0, green: 0.48, blue: 0.1), 0.78, 0.18, 0.0),
                    (Color(red: 0.88, green: 0.14, blue: 0.37), 0.35, 0.42, 1.7),
                    (Color(red: 0.42, green: 0.17, blue: 0.85), 0.18, 0.75, 3.1),
                    (Color(red: 0.1, green: 0.23, blue: 0.62), 0.85, 0.85, 4.4),
                ]
                let radius = max(size.width, size.height) * 0.42
                for (color, x, y, phase) in blobs {
                    let center = CGPoint(x: size.width * (x + 0.08 * sin(t * 0.21 + phase)),
                                         y: size.height * (y + 0.06 * cos(t * 0.17 + phase)))
                    context.fill(Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                                        width: radius * 2, height: radius * 2)),
                                 with: .color(color.opacity(0.85)))
                }
            }
            BrandIconArt(spread: 1 + 0.22 * sin(t * 1.1))
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: side * 0.225, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: side * 0.225, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 1))
                .shadow(color: .black.opacity(0.45), radius: side * 0.12, y: side * 0.06)
                .position(x: stage.midX, y: stage.midY + 6 * sin(t * 0.8))
        }
    }
}

private struct LayersArt: View {
    let stage: CGRect
    let t: Double

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)),
                         with: .radialGradient(Gradient(colors: [Color(red: 0.08, green: 0.1, blue: 0.2), .black]),
                                               center: CGPoint(x: stage.midX, y: stage.midY),
                                               startRadius: 0, endRadius: max(size.width, size.height) * 0.7))
            let width = min(stage.width * 0.9, stage.height * 1.3)
            let gap = width * 0.17 * (1 + 0.16 * sin(t * 0.9))
            let centers = (0..<3).map { CGPoint(x: stage.midX, y: stage.midY + CGFloat(1 - $0) * gap) }
            let beamColors = [Color.white, Color(red: 1, green: 0.88, blue: 0.4), BrandColors.layers[0].top]
            // Light enters from the top. Each layer absorbs one color, so the beam color changes below it.
            var beamTop = CGPoint(x: stage.midX, y: 0)
            for (step, color) in beamColors.enumerated() {
                let end = centers[2 - step]
                var beam = Path()
                beam.move(to: beamTop)
                beam.addLine(to: end)
                var glow = context
                glow.addFilter(.blur(radius: width * 0.025))
                glow.stroke(beam, with: .color(color.opacity(0.8)), lineWidth: width * 0.03)
                context.stroke(beam, with: .color(color), lineWidth: max(1.5, width * 0.006))
                beamTop = end
            }
            for (layer, center) in zip(BrandColors.layers, centers) {
                let plate = BrandColors.plate(center: center, width: width)
                context.fill(plate, with: .linearGradient(Gradient(colors: [layer.top.opacity(0.62), layer.bottom.opacity(0.5)]),
                                                         startPoint: CGPoint(x: center.x, y: center.y - width * 0.3),
                                                         endPoint: CGPoint(x: center.x, y: center.y + width * 0.3)))
                context.stroke(BrandColors.grid(center: center, width: width, lines: 7),
                               with: .color(.white.opacity(0.16)), lineWidth: 0.75)
                context.stroke(plate, with: .color(layer.top), lineWidth: 1.5)
            }
            // Photons travel down and stop at the layer that records their color.
            for (index, layer) in BrandColors.layers.enumerated() {
                let progress = (t * 0.35 + Double(index) / 3).truncatingRemainder(dividingBy: 1)
                let target = centers[index]
                let y = progress * target.y
                let dot = Path(ellipseIn: CGRect(x: target.x - 5, y: y - 5, width: 10, height: 10))
                var glow = context
                glow.addFilter(.blur(radius: 6))
                glow.fill(dot, with: .color(layer.top))
                context.fill(dot, with: .color(.white.opacity(0.9)))
            }
        }
    }
}

private struct FilmArt: View {
    let size: CGSize
    let stage: CGRect
    let t: Double

    var body: some View {
        let split = size.width * (0.5 + 0.26 * sin(t * 0.6))
        ZStack(alignment: .topLeading) {
            Landscape(stage: stage)
                .saturation(0.22)
                .contrast(0.7)
                .brightness(0.04)
            Landscape(stage: stage)
                .saturation(1.12)
                .overlay(Grain(seed: Int(t * 12)))
                .mask(alignment: .trailing) { Rectangle().frame(width: max(0, size.width - split)) }
            Rectangle()
                .fill(.white)
                .frame(width: 2)
                .shadow(color: .black.opacity(0.4), radius: 3)
                .offset(x: split - 1)
            HStack(spacing: 10) {
                badge("RAW")
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(.white))
                badge("FILM")
            }
            .fixedSize()
            .position(x: split, y: stage.midY)
        }
        .frame(width: size.width, height: size.height)
    }

    private func badge(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 11, weight: .heavy, design: .rounded))
            .tracking(1.2)
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(.black.opacity(0.45)))
    }
}

private struct Landscape: View {
    let stage: CGRect

    var body: some View {
        Canvas { context, size in
            let horizon = stage.minY + stage.height * 0.78
            context.fill(Path(CGRect(origin: .zero, size: size)),
                         with: .linearGradient(Gradient(colors: [Color(red: 0.1, green: 0.16, blue: 0.42),
                                                                 Color(red: 0.62, green: 0.32, blue: 0.5),
                                                                 Color(red: 0.98, green: 0.6, blue: 0.33)]),
                                               startPoint: .zero, endPoint: CGPoint(x: 0, y: horizon)))
            let sunRadius = min(size.width, stage.height) * 0.13
            let sun = CGPoint(x: size.width * 0.66, y: horizon - stage.height * 0.3)
            var glow = context
            glow.addFilter(.blur(radius: sunRadius))
            glow.fill(Path(ellipseIn: CGRect(x: sun.x - sunRadius * 1.6, y: sun.y - sunRadius * 1.6,
                                              width: sunRadius * 3.2, height: sunRadius * 3.2)),
                      with: .color(Color(red: 1, green: 0.72, blue: 0.4).opacity(0.8)))
            context.fill(Path(ellipseIn: CGRect(x: sun.x - sunRadius, y: sun.y - sunRadius,
                                                 width: sunRadius * 2, height: sunRadius * 2)),
                         with: .color(Color(red: 1, green: 0.9, blue: 0.7)))
            let ridges: [(Color, CGFloat, CGFloat, Double)] = [
                (Color(red: 0.62, green: 0.3, blue: 0.42), -0.16, 0.07, 0.4),
                (Color(red: 0.33, green: 0.18, blue: 0.36), -0.05, 0.09, 2.1),
                (Color(red: 0.12, green: 0.09, blue: 0.2), 0.08, 0.06, 4.0),
            ]
            for (color, base, amplitude, phase) in ridges {
                var ridge = Path()
                ridge.move(to: CGPoint(x: 0, y: size.height))
                for step in 0...48 {
                    let x = size.width * CGFloat(step) / 48
                    let u = Double(x / max(size.width, 1)) * 6.3
                    let wave = sin(u * 1.3 + phase) + 0.45 * sin(u * 3.1 + phase * 1.7)
                    ridge.addLine(to: CGPoint(x: x, y: horizon + stage.height * (base - amplitude * CGFloat(wave))))
                }
                ridge.addLine(to: CGPoint(x: size.width, y: size.height))
                ridge.closeSubpath()
                context.fill(ridge, with: .color(color))
            }
        }
    }
}

private struct Grain: View {
    let seed: Int

    var body: some View {
        Canvas { context, size in
            var state = UInt64(truncatingIfNeeded: seed) &* 6364136223846793005 &+ 1442695040888963407
            func next() -> CGFloat {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return CGFloat(state >> 33) / CGFloat(UInt32.max >> 1)
            }
            let count = Int(size.width * size.height / 260)
            for _ in 0..<count {
                let rect = CGRect(x: next() * size.width, y: next() * size.height, width: 1.5, height: 1.5)
                context.fill(Path(rect), with: .color(next() > 0.5 ? .white.opacity(0.14) : .black.opacity(0.18)))
            }
        }
        .allowsHitTesting(false)
    }
}

private struct LibraryArt: View {
    let t: Double

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
            let gap: CGFloat = 3
            let columns = max(3, Int((size.width / 170).rounded()))
            let tile = (size.width - gap * CGFloat(columns - 1)) / CGFloat(columns)
            let pitch = tile + gap
            let scrolled = t * 12
            let rowShift = Int(scrolled / pitch)
            let offset = CGFloat(scrolled.truncatingRemainder(dividingBy: pitch))
            let rows = Int(size.height / pitch) + 2
            for row in 0..<rows {
                for column in 0..<columns {
                    let rect = CGRect(x: CGFloat(column) * pitch, y: CGFloat(row) * pitch - offset, width: tile, height: tile)
                    drawTile(index: (row + rowShift) * columns + column, in: rect, context: context)
                }
            }
        }
    }

    private func drawTile(index: Int, in rect: CGRect, context: GraphicsContext) {
        var tileContext = context
        tileContext.clip(to: Path(rect))
        let hue = (Double(index) * 0.618034).truncatingRemainder(dividingBy: 1)
        let sky = Color(hue: hue, saturation: 0.5, brightness: 0.9)
        let ground = Color(hue: (hue + 0.09).truncatingRemainder(dividingBy: 1), saturation: 0.75, brightness: 0.55)
        tileContext.fill(Path(rect), with: .linearGradient(Gradient(colors: [sky, sky.opacity(0.6)]),
                                                          startPoint: CGPoint(x: rect.midX, y: rect.minY),
                                                          endPoint: CGPoint(x: rect.midX, y: rect.maxY)))
        let w = rect.width
        var shape = Path()
        switch index % 4 {
        case 0: // Dune
            shape.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            shape.addLine(to: CGPoint(x: rect.minX, y: rect.minY + w * 0.7))
            shape.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + w * 0.55),
                               control: CGPoint(x: rect.minX + w * 0.55, y: rect.minY + w * 0.2))
            shape.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        case 1: // Sun over water
            tileContext.fill(Path(ellipseIn: CGRect(x: rect.minX + w * 0.32, y: rect.minY + w * 0.22, width: w * 0.36, height: w * 0.36)),
                             with: .color(.white.opacity(0.85)))
            shape.addRect(CGRect(x: rect.minX, y: rect.minY + w * 0.6, width: w, height: w * 0.4))
        case 2: // Peak
            shape.move(to: CGPoint(x: rect.minX - w * 0.1, y: rect.maxY))
            shape.addLine(to: CGPoint(x: rect.minX + w * 0.42, y: rect.minY + w * 0.3))
            shape.addLine(to: CGPoint(x: rect.maxX + w * 0.1, y: rect.maxY))
        default: // Arch
            shape.addRect(CGRect(x: rect.minX, y: rect.minY + w * 0.45, width: w, height: w * 0.55))
            tileContext.fill(Path(ellipseIn: CGRect(x: rect.minX + w * 0.25, y: rect.minY + w * 0.5, width: w * 0.5, height: w * 0.5)),
                             with: .color(sky))
        }
        tileContext.fill(shape, with: .color(ground))
        if index % 3 == 0 {
            let badge = CGRect(x: rect.minX + 8, y: rect.minY + 8, width: 34, height: 18)
            tileContext.fill(Path(roundedRect: badge, cornerRadius: 5), with: .color(.black.opacity(0.55)))
            tileContext.draw(Text(index % 2 == 0 ? "X3F" : "DNG").font(.system(size: 10, weight: .bold)).foregroundColor(.white),
                             at: CGPoint(x: badge.midX, y: badge.midY))
        }
    }
}

// MARK: Brand
// The app icon is rendered from this section. Keep it free of iOS-only API.

enum BrandColors {
    struct Layer { let top: Color; let bottom: Color }

    /// Bottom to top, as in a Foveon sensor: red, green, blue.
    static let layers = [
        Layer(top: Color(red: 1.0, green: 0.37, blue: 0.34), bottom: Color(red: 0.75, green: 0.09, blue: 0.27)),
        Layer(top: Color(red: 0.27, green: 0.88, blue: 0.63), bottom: Color(red: 0.05, green: 0.56, blue: 0.39)),
        Layer(top: Color(red: 0.35, green: 0.72, blue: 1.0), bottom: Color(red: 0.16, green: 0.31, blue: 0.88)),
    ]

    private static func isometric(center: CGPoint, width: CGFloat) -> (CGFloat, CGAffineTransform) {
        let side = width / 2.squareRoot()
        let transform = CGAffineTransform(rotationAngle: .pi / 4)
            .concatenating(CGAffineTransform(scaleX: 1, y: 0.56))
            .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
        return (side, transform)
    }

    /// A rounded square plate in isometric view. `width` is the plate width on screen.
    static func plate(center: CGPoint, width: CGFloat) -> Path {
        let (side, transform) = isometric(center: center, width: width)
        return Path(roundedRect: CGRect(x: -side / 2, y: -side / 2, width: side, height: side),
                    cornerRadius: side * 0.14, style: .continuous).applying(transform)
    }

    /// Photosite grid lines on a plate.
    static func grid(center: CGPoint, width: CGFloat, lines: Int) -> Path {
        let (side, transform) = isometric(center: center, width: width)
        var path = Path()
        let inset = side * 0.08
        for line in 1..<lines {
            let p = -side / 2 + side * CGFloat(line) / CGFloat(lines)
            path.move(to: CGPoint(x: p, y: -side / 2 + inset))
            path.addLine(to: CGPoint(x: p, y: side / 2 - inset))
            path.move(to: CGPoint(x: -side / 2 + inset, y: p))
            path.addLine(to: CGPoint(x: side / 2 - inset, y: p))
        }
        return path.applying(transform)
    }
}

/// Square brand art: three stacked sensor layers on a dark field. The app icon uses this art.
struct BrandIconArt: View {
    var spread: CGFloat = 1

    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            context.fill(Path(CGRect(origin: .zero, size: size)),
                         with: .radialGradient(Gradient(colors: [Color(red: 0.17, green: 0.15, blue: 0.27),
                                                                 Color(red: 0.04, green: 0.04, blue: 0.07)]),
                                               center: CGPoint(x: center.x, y: center.y - s * 0.1),
                                               startRadius: 0, endRadius: s * 0.75))
            var glow = context
            glow.addFilter(.blur(radius: s * 0.12))
            glow.fill(Path(ellipseIn: CGRect(x: center.x - s * 0.3, y: center.y - s * 0.22, width: s * 0.6, height: s * 0.44)),
                      with: .color(Color(red: 0.45, green: 0.35, blue: 1).opacity(0.45)))
            let width = s * 0.66
            let gap = s * 0.135 * spread
            for (index, layer) in BrandColors.layers.enumerated() {
                let plateCenter = CGPoint(x: center.x, y: center.y + CGFloat(1 - index) * gap + s * 0.02)
                let plate = BrandColors.plate(center: plateCenter, width: width)
                var shadowed = context
                shadowed.addFilter(.shadow(color: .black.opacity(0.5), radius: s * 0.03, y: s * 0.02))
                shadowed.fill(plate, with: .linearGradient(Gradient(colors: [layer.top, layer.bottom]),
                                                          startPoint: CGPoint(x: plateCenter.x, y: plateCenter.y - width * 0.28),
                                                          endPoint: CGPoint(x: plateCenter.x, y: plateCenter.y + width * 0.28)))
                context.fill(plate, with: .linearGradient(Gradient(colors: [.white.opacity(0.32), .white.opacity(0)]),
                                                         startPoint: CGPoint(x: plateCenter.x, y: plateCenter.y - width * 0.28),
                                                         endPoint: CGPoint(x: plateCenter.x, y: plateCenter.y)))
                context.stroke(plate, with: .color(.white.opacity(0.45)), lineWidth: max(1, s * 0.006))
            }
        }
    }
}
// MARK: End brand

#Preview("Welcome") {
    WelcomeView(onFinish: { _ in })
}
