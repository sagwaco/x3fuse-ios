import SwiftUI

struct CropEditor: View {
    private enum Tool: String, CaseIterable { case crop = "Crop", straighten = "Straighten", perspective = "Perspective" }
    private struct PreviewRequest: Equatable {
        var context: CropDraft?
        var output: CropDraft?
        var retry: Int
    }
    private struct Rendered { let geometry: CropDraft; let frame: PixelFrame }

    @ObservedObject var model: AppModel
    let session: CropSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var draft: CropDraft
    @State private var tool = Tool.crop
    @State private var aspect = "Free"
    @State private var precise = false
    @State private var dragStart: CropRect?
    @State private var context: Rendered?
    @State private var output: Rendered?
    @State private var failure: String?
    @State private var retry = 0
    private let presets = ["Free", "Original", "1:1", "4:3", "3:2", "16:9", "3:4", "2:3", "9:16"]
    private let charcoal = Color(white: 0.17), tray = Color(white: 0.105)

    init(model: AppModel, session: CropSession) {
        self.model = model; self.session = session
        _draft = State(initialValue: CropDraft(recipe: session.recipe))
    }

    private var available: Bool {
        session.isCurrent(in: model) && phase == .active && model.canWorkInForeground && model.selectedSaveError == nil
            && !model.isApplyingLook && !model.isImporting && !model.isExporting && !model.isTransferringRecipe && !model.isBenchmarking
    }
    private var request: PreviewRequest? {
        guard available else { return nil }
        return PreviewRequest(context: tool == .crop ? draft.uncropped : nil,
                              output: tool != .crop || draft.straighten != 0 ? draft : nil, retry: retry)
    }
    private var ready: Bool {
        guard let request else { return false }
        return (request.context == nil || request.context == context?.geometry) && (request.output == nil || request.output == output?.geometry)
    }
    private var sourceAspect: Double {
        let ratio = session.imageSize.width / session.imageSize.height
        return draft.rotation.isMultiple(of: 2) ? ratio : 1 / ratio
    }
    private func ratio(_ preset: String) -> Double? {
        if preset == "Original" { return sourceAspect }
        let parts = preset.split(separator: ":").compactMap { Double($0) }
        return parts.count == 2 ? parts[0] / parts[1] : nil
    }

    var body: some View {
        let plan = request
        NavigationStack {
            GeometryReader { geo in
                let wide = geo.size.width >= 720 || (geo.size.width > 520 && geo.size.height < 430)
                let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                let expanded = (precise && tool == .crop) || typeSize.isAccessibilitySize
                layout {
                    canvas.frame(maxWidth: .infinity, maxHeight: .infinity).background(charcoal)
                    controls
                        .frame(width: wide ? min(340, geo.size.width * 0.39) : nil,
                               height: wide ? nil : min(expanded ? 320 : 196, geo.size.height * (expanded ? 0.48 : 0.38)))
                        .background(tray, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .background(charcoal.ignoresSafeArea())
            .navigationTitle("Crop workspace").navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(tray, for: .navigationBar).toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).tint(.primary).accessibilityIdentifier("crop.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { if model.applyCrop(draft, session: session) { dismiss() } }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).foregroundStyle(.black)
                        .disabled(!ready).accessibilityIdentifier("crop.apply")
                }
            }
        }
        .preferredColorScheme(.dark).tint(.accentColor)
        .task(id: plan) { if let plan { await render(plan) } }
        .onChange(of: session.isCurrent(in: model)) { _, current in
            if !current { context = nil; output = nil; dismiss() }
        }
        .onDisappear { model.endCrop(session) }
    }

    private func render(_ plan: PreviewRequest) async {
        failure = nil
        guard !ready else { return }
        do {
            try await Task.sleep(for: .milliseconds(100))
            if let geometry = plan.context, context?.geometry != geometry {
                let frame = try await model.cropPreview(session, draft: geometry)
                guard !Task.isCancelled, request == plan else { return }
                context = Rendered(geometry: geometry, frame: frame)
            }
            if let geometry = plan.output, output?.geometry != geometry {
                let frame = try await model.cropPreview(session, draft: geometry)
                guard !Task.isCancelled, request == plan else { return }
                output = Rendered(geometry: geometry, frame: frame)
            }
        } catch {
            guard !Task.isCancelled, request == plan else { return }
            failure = error is CancellationError ? "Preview interrupted." : error.localizedDescription
        }
    }

    private var canvas: some View {
        GeometryReader { geo in
            let cropMode = tool == .crop
            let rendered = cropMode ? context : output
            ZStack {
                if let rendered {
                    let frame = rendered.frame
                    // Keep each corner's entire 44-point hit target inside the canvas, even at full frame.
                    let scale = min(max(1, geo.size.width - 48) / Double(frame.width), max(1, geo.size.height - 48) / Double(frame.height))
                    let w = Double(frame.width) * scale, h = Double(frame.height) * scale
                    let image = CGRect(x: (geo.size.width - w) / 2, y: (geo.size.height - h) / 2, width: w, height: h)
                    pixels(frame).frame(width: w, height: h)
                    if cropMode, rendered.geometry == draft.uncropped {
                        cropOverlay(in: image)
                    } else if !cropMode {
                        grid(in: image)
                        Rectangle().strokeBorder(.white.opacity(0.75), lineWidth: 1 / displayScale).frame(width: w, height: h)
                    }
                }
                if let error = model.selectedSaveError ?? failure {
                    VStack(spacing: 8) {
                        Text(error).font(.callout).multilineTextAlignment(.center)
                        if model.selectedSaveError == nil { Button("Reload preview") { retry += 1 } }
                    }.padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                } else if !ready {
                    ProgressView("Updating preview…").font(.caption).padding(12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10)).allowsHitTesting(false)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func pixels(_ frame: PixelFrame) -> some View {
        PixelView(frame: frame, sourceID: session.asset.id).allowsHitTesting(false).accessibilityHidden(true)
    }

    private func cropOverlay(in image: CGRect) -> some View {
        let size = image.size, displayed = draft.crop.rotated(draft.rotation)
        let rect = CGRect(x: image.minX + displayed.x * size.width, y: image.minY + displayed.y * size.height,
                          width: displayed.width * size.width, height: displayed.height * size.height)
        return ZStack(alignment: .topLeading) {
            Path { path in
                path.addRect(image); path.addRect(rect)
            }.fill(.black.opacity(0.62), style: FillStyle(eoFill: true)).allowsHitTesting(false)
            // Straightening zooms around the crop, not the full frame. Place the engine's real output inside the handles.
            if draft.straighten != 0 {
                Group {
                    if let output, output.geometry == draft { pixels(output.frame) }
                    else { charcoal }
                }.frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY).allowsHitTesting(false)
            }
            if dragStart != nil { grid(in: rect) }
            Rectangle().fill(.clear).contentShape(Rectangle())
                .overlay(Rectangle().stroke(.white, lineWidth: 1 / displayScale))
                .frame(width: rect.width, height: rect.height)
                .gesture(DragGesture(coordinateSpace: .named("cropImage")).onChanged { value in
                    if dragStart == nil { dragStart = displayed }
                    let moved = (dragStart ?? displayed).moved(dx: value.translation.width / size.width, dy: value.translation.height / size.height)
                    setDisplayed(moved)
                }.onEnded { _ in dragStart = nil })
                .accessibilityLabel("Crop selection").accessibilityHint("Use Precise crop to adjust its position and size.")
                .position(x: rect.midX, y: rect.midY)
            ForEach(0..<4, id: \.self) { corner in
                let left = corner == 0 || corner == 3, top = corner == 0 || corner == 1
                Path { path in
                    path.move(to: CGPoint(x: left ? 39 : 5, y: 22)); path.addLine(to: CGPoint(x: 22, y: 22))
                    path.addLine(to: CGPoint(x: 22, y: top ? 39 : 5))
                }.stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .square))
                    .shadow(radius: 1).frame(width: 44, height: 44).contentShape(Rectangle())
                    .gesture(DragGesture(coordinateSpace: .named("cropImage")).onChanged { value in
                        let start = dragStart ?? displayed
                        if dragStart == nil { dragStart = start }
                        let point = CGPoint(x: start.x + (left ? 0 : start.width) + value.translation.width / size.width,
                                            y: start.y + (top ? 0 : start.height) + value.translation.height / size.height)
                        setDisplayed(start.resized(corner: corner, point: point, ratio: ratio(aspect).map { $0 / sourceAspect }))
                    }.onEnded { _ in dragStart = nil })
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(["Top left crop corner", "Top right crop corner", "Bottom right crop corner", "Bottom left crop corner"][corner])
                    .accessibilityHint("Choose Precise to adjust the position and size with sliders.")
                    .accessibilityAction(named: "Open Precise crop") { precise = true }
                    .accessibilityIdentifier("crop.handle.\(corner)")
                    .position(x: left ? rect.minX : rect.maxX, y: top ? rect.minY : rect.maxY)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).coordinateSpace(name: "cropImage")
    }

    private func grid(in rect: CGRect) -> some View {
        Path { path in
            for fraction in [1.0 / 3, 2.0 / 3] {
                let x = rect.minX + rect.width * fraction, y = rect.minY + rect.height * fraction
                path.move(to: CGPoint(x: x, y: rect.minY)); path.addLine(to: CGPoint(x: x, y: rect.maxY))
                path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
        }.stroke(.white.opacity(0.65), lineWidth: 1 / displayScale).allowsHitTesting(false).accessibilityHidden(true)
    }

    private var controls: some View {
        VStack(spacing: 12) {
            if !typeSize.isAccessibilitySize {
                Picker("Geometry tool", selection: $tool) {
                    ForEach(Tool.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).accessibilityIdentifier("crop.tool")
            }
            ScrollView {
                VStack(spacing: 8) {
                    if typeSize.isAccessibilitySize {
                        VStack(spacing: 0) {
                            ForEach(Tool.allCases, id: \.self) { mode in
                                Button { tool = mode } label: {
                                    HStack {
                                        Text(mode.rawValue).fixedSize(horizontal: false, vertical: true)
                                        Spacer()
                                        if mode == tool { Image(systemName: "checkmark").accessibilityHidden(true) }
                                    }.frame(minHeight: 44).contentShape(Rectangle())
                                }.accessibilityAddTraits(mode == tool ? .isSelected : [])
                            }
                        }.accessibilityElement(children: .contain).accessibilityLabel("Geometry tool").accessibilityIdentifier("crop.tool")
                        Divider()
                    }
                    switch tool {
                    case .crop: cropControls
                    case .straighten:
                        angleSlider("Angle", value: $draft.straighten, limit: 45, id: "straighten")
                        tile("Reset angle", symbol: "arrow.counterclockwise", id: "resetAngle") { draft.straighten = 0 }
                    case .perspective:
                        angleSlider("Pitch", value: $draft.pitch, limit: 40, id: "pitch")
                        angleSlider("Yaw", value: $draft.yaw, limit: 40, id: "yaw")
                        tile("Fit crop", symbol: "crop", id: "fit") {
                            draft.crop = draft.crop.fitted(pitch: draft.pitch, yaw: draft.yaw, image: session.imageSize)
                        }
                        Text("Perspective keeps your crop. Use Fit crop to trim edges outside the corrected image.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.scrollBounceBehavior(.basedOnSize)
        }.padding(14).disabled(!available).accessibilityElement(children: .contain).accessibilityIdentifier("crop.controls")
    }

    @ViewBuilder private var cropControls: some View {
        if precise {
            tile("Back to crop tools", symbol: "chevron.backward", id: "back") { precise = false }
            preciseControls
        } else {
            let row = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
            row {
                tile("Rotate left", symbol: "rotate.left", id: "rotateLeft", iconOnly: !typeSize.isAccessibilitySize) { rotate(-1) }
                tile("Rotate right", symbol: "rotate.right", id: "rotateRight", iconOnly: !typeSize.isAccessibilitySize) { rotate(1) }
                Menu {
                    ForEach(presets, id: \.self) { item in
                        Button {
                            aspect = item
                            if let ratio = ratio(item) { draft.crop = CropRect.ratio(ratio, rotation: draft.rotation, image: session.imageSize).normalized }
                        } label: {
                            if item == aspect { Label(item, systemImage: "checkmark") } else { Text(item) }
                        }
                    }
                } label: { Label(aspect, systemImage: "aspectratio").frame(maxWidth: .infinity, minHeight: 44).background(charcoal, in: RoundedRectangle(cornerRadius: 8)) }
                .accessibilityLabel("Aspect ratio").accessibilityValue(aspect).accessibilityIdentifier("crop.aspect")
            }
            row {
                tile("Full frame", symbol: "viewfinder", id: "full") { draft.crop = .full; aspect = "Original" }
                tile("Precise", symbol: "slider.horizontal.3", id: "precise") { precise = true }
                tile("Reset", symbol: "arrow.counterclockwise", id: "reset") { draft.crop = session.cameraCrop; aspect = "Free" }
                    .accessibilityHint("Restore the camera’s original crop.")
            }
        }
    }

    private func tile(_ title: String, symbol: String, id: String, iconOnly: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) { Image(systemName: symbol); if !iconOnly { Text(title) } }
                .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44)
                .background(charcoal, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).accessibilityLabel(title).accessibilityIdentifier("crop.\(id)")
    }

    private func rotate(_ turns: Int) {
        draft.rotation = (draft.rotation + turns + 4) % 4
        if aspect.contains(":") { aspect = aspect.split(separator: ":").reversed().joined(separator: ":") }
    }
    private func setDisplayed(_ value: CropRect) { draft.crop = value.rotated(4 - draft.rotation).normalized }

    private var preciseControls: some View {
        let rect = draft.crop.rotated(draft.rotation)
        return VStack(spacing: 8) {
            preciseSlider("Horizontal position", value: rect.x, limit: max(0.001, 1 - rect.width)) { setDisplayed(rect.moved(dx: $0 - rect.x, dy: 0)) }
            preciseSlider("Vertical position", value: rect.y, limit: max(0.001, 1 - rect.height)) { setDisplayed(rect.moved(dx: 0, dy: $0 - rect.y)) }
            preciseSlider("Width", value: rect.width, limit: max(CropRect.minimum, 1 - rect.x)) { var r = rect; r.width = max(CropRect.minimum, $0); aspect = "Free"; setDisplayed(r) }
            preciseSlider("Height", value: rect.height, limit: max(CropRect.minimum, 1 - rect.y)) { var r = rect; r.height = max(CropRect.minimum, $0); aspect = "Free"; setDisplayed(r) }
        }
    }
    private func preciseSlider(_ title: String, value: Double, limit: Double, change: @escaping (Double) -> Void) -> some View {
        let amount = Text(value, format: .percent.precision(.fractionLength(1)))
        return VStack(spacing: 0) {
            HStack { Text(title); Spacer(); amount.monospacedDigit() }.font(.caption).accessibilityHidden(true)
            Slider(value: Binding(get: { min(max(value, 0), limit) }, set: change), in: 0...limit)
                .accessibilityLabel(title).accessibilityValue(amount)
        }
    }
    private func angleSlider(_ title: String, value: Binding<Double>, limit: Double, id: String) -> some View {
        VStack(spacing: 0) {
            HStack { Text(title); Spacer(); Text("\(value.wrappedValue, specifier: "%.1f")°").monospacedDigit() }.font(.subheadline)
            Slider(value: value, in: -limit...limit, step: 0.1).accessibilityLabel(title)
                .accessibilityValue("\(value.wrappedValue, specifier: "%.1f") degrees").accessibilityIdentifier("crop.\(id)")
        }
    }
}
