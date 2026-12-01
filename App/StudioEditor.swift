import SwiftUI
import UniformTypeIdentifiers

private enum StudioTool: String, CaseIterable {
    case light = "Light", color = "Color", film = "Film", raw = "RAW", frame = "Frame", detail = "Detail"
    var symbol: String {
        switch self {
        case .light: "sun.max"
        case .color: "paintpalette"
        case .film: "film.stack"
        case .raw: "square.3.layers.3d"
        case .frame: "crop.rotate"
        case .detail: "circle.lefthalf.filled"
        }
    }
}

private enum StudioSheet: String, Identifiable {
    case info, exportOptions, compare
    var id: Self { self }
}

struct EditorView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var tool = StudioTool.light
    @State private var sheet: StudioSheet?
    @State private var importingSidecar = false
    @State private var pendingSidecar: URL?
    @State private var sidecarAssetID: UUID?
    @AccessibilityFocusState private var returnFocus: AdjustmentSession.Kind?
    @State private var neutralPoint = CGPoint(x: 0.5, y: 0.5)
    @State private var showingHistogram = false
    @State private var scope = StudioScope.histogram
    @State private var confirmingReset = false
    @State private var discardAssetID: UUID?

    private var sigma: Bool { model.selectedAsset?.isSigmaRAW == true }
    private var tools: [StudioTool] { StudioTool.allCases.filter { $0 != .raw || sigma } }
    private func title(for entry: StudioTool) -> String {
        guard entry == .raw, let asset = model.selectedAsset else { return entry.rawValue }
        return (asset.sourceName as NSString).pathExtension.uppercased()
    }
    private var exportLimited: Bool { model.imageInfo?.canExportFullResolution == false }
    private var busy: Bool { model.isExporting || model.isBenchmarking || model.isTransferringRecipe || model.isApplyingLook || model.isImporting }
    private var editsLocked: Bool { busy || model.adjustment != nil || model.isCropping || model.selectionLoading || model.currentEdits == nil || model.selectedSaveError != nil }
    private var canOpenCrop: Bool { !editsLocked && sheet == nil && !importingSidecar && pendingSidecar == nil && model.canStartBatchExport }
    private let surface = Color(white: 0.095)

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 720 || (proxy.size.height < 460 && proxy.size.width >= 585)
            // Preserve the inspector's draft and scroll position across rotation.
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                VStack(spacing: 0) {
                    canvas
                    if wide && proxy.size.height >= 470 && model.assets.count > 1 { filmstrip.frame(height: 60) }
                }
                Rectangle().fill(.separator).frame(width: wide ? 1 : nil, height: wide ? nil : 1)
                inspector.frame(width: wide ? min(365, max(296, proxy.size.width * 0.35)) : nil,
                                height: wide ? nil : proxy.size.height * (typeSize.isAccessibilitySize ? 0.57 : 0.44))
            }
        }
        .background(.black)
        .onChange(of: scope) { showingHistogram = true }
        .onChange(of: model.adjustment?.kind) { old, new in
            if new == .neutral { neutralPoint = CGPoint(x: 0.5, y: 0.5) }
            if new == nil, model.canBeginAdjustment { returnFocus = old }
        }
        .onChange(of: sigma) { _, supportsRAWTools in
            if !supportsRAWTools && tool == .raw { tool = .film }
        }
        .preferredColorScheme(.dark)
        .navigationTitle(model.selectedAsset?.name ?? "Darkroom")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { model.undoEdit() } label: { Label("Undo edit", systemImage: "arrow.uturn.backward") }
                    .disabled(editsLocked || !model.canUndo).accessibilityIdentifier("editor.undo")
                Button { model.redoEdit() } label: { Label("Redo edit", systemImage: "arrow.uturn.forward") }
                    .disabled(editsLocked || !model.canRedo).accessibilityIdentifier("editor.redo")
                Button(action: openCrop) { Label("Crop", systemImage: "crop") }
                    .disabled(!canOpenCrop).accessibilityIdentifier("editor.cropShortcut")
                actionsMenu.disabled(model.isCropping || model.adjustment != nil)
            }
        }
        .fullScreenCover(item: $model.cropSession) { session in
            CropEditor(model: model, session: session)
        }
        .sheet(item: $sheet) { panel in
            switch panel {
            case .info: imageInfo
            case .compare: CompareView(model: model)
            case .exportOptions:
                if let asset = model.selectedAsset { BatchExportSheet(model: model, assets: [asset]) }
            }
        }
        .fileImporter(isPresented: $importingSidecar, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): pendingSidecar = urls.first
            case .failure(let error as CocoaError) where error.code == .userCancelled: break
            case .failure(let error): model.message = error.localizedDescription
            }
        }
        .confirmationDialog("Replace current edits?", isPresented: Binding(get: { pendingSidecar != nil }, set: { if !$0 { pendingSidecar = nil } })) {
            Button("Replace edits", role: .destructive) {
                if let url = pendingSidecar, sidecarAssetID == model.selectedID, !editsLocked, sigma { model.importSidecar(url) }
                pendingSidecar = nil
            }
            Button("Cancel", role: .cancel) { pendingSidecar = nil }
        } message: {
            Text("Apply the desktop sidecar after validating it against this RAW image. Both original files stay unchanged.")
        }
        .confirmationDialog("Reset this image to its original settings?", isPresented: $confirmingReset, titleVisibility: .visible) {
            Button("Reset edits", role: .destructive) { if !editsLocked { model.resetEdits() } }
        }
    }

    private var sampling: Bool { model.adjustment?.kind == .neutral }
    private var displayedFrame: PixelFrame? { model.adjustmentPreview?.frame ?? model.frame }

    private var canvas: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                Color.black
                if sampling {
                    if let frame = model.adjustmentPreview?.frame {
                        NeutralSampleCanvas(frame: frame, point: $neutralPoint)
                    } else if model.isRendering {
                        ProgressView("Preparing neutral sample…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if let frame = displayedFrame, let id = model.selectedID {
                    PixelView(frame: frame, sourceID: id)
                        .accessibilityLabel(model.adjustmentPreview == nil ? "Edited image preview" : "Unsaved draft preview")
                        .accessibilityIdentifier("editor.preview")
                    if showingHistogram {
                        StudioHistogram(frame: frame, mode: scope).id(frame.id)
                            .frame(width: scope == .histogram ? 132 : 160, height: scope == .histogram ? 62 : 100)
                            .padding(10).allowsHitTesting(false)
                    }
                } else {
                    VStack(spacing: 10) {
                        if model.selectionLoading || model.isRendering || model.isBenchmarking { ProgressView() }
                        else { Image(systemName: "photo").font(.title2) }
                        Text(model.selectionLoading ? "Opening image…" : model.isRendering ? "Rendering preview…" : "Preview unavailable")
                            .font(.footnote)
                        if model.canRecoverCopy && model.selectedSaveError == nil {
                            Button("Edit a New Copy") { model.recoverAsNewCopy() }
                                .buttonStyle(.bordered).disabled(busy || model.selectionLoading)
                                .accessibilityHint("Keeps this asset and its saved recipe unchanged.")
                                .accessibilityIdentifier("editor.recoverCopy")
                        }
                    }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if model.adjustment == nil, model.selectedAsset?.sourceName.lowercased().hasSuffix(".x3i") == true,
                   model.settings.fields["x3iSource"] == .string("merge") {
                    Button("Use middle exposure") { model.changeSettings { $0.fields["x3iSource"] = .string("middle_exposure") } }
                        .buttonStyle(.bordered).background(.regularMaterial, in: .capsule).padding(8)
                        .disabled(editsLocked).accessibilityIdentifier("editor.useMiddleExposure")
                }
            }.clipped()
            HStack(spacing: 8) {
                if busy || model.isRendering { ProgressView().controlSize(.mini) }
                Text(model.adjustmentStatus ?? model.status).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .lineLimit(2).accessibilityIdentifier("editor.status")
                Spacer(minLength: 0)
                if !sampling, showingHistogram, displayedFrame != nil {
                    StudioScopePicker(mode: $scope).labelsHidden().controlSize(.small)
                }
                if model.frame == nil && !model.selectionLoading && !model.isRendering && model.selectedSaveError == nil {
                    Button("Reload", action: reload).disabled(busy).accessibilityIdentifier("editor.retry")
                }
                Button { showingHistogram.toggle() } label: {
                    Image(systemName: "chart.bar.xaxis").frame(minWidth: 44, minHeight: 44)
                }
                .foregroundStyle(showingHistogram ? Color.accentColor : .secondary)
                .accessibilityLabel(scope == .histogram ? "Histogram" : "Image scope").accessibilityValue(showingHistogram ? "Shown" : "Hidden")
                .accessibilityIdentifier("editor.histogramToggle").disabled(sampling || displayedFrame == nil)
            }.padding(.leading, 14).padding(.trailing, 5).background(Color(white: 0.055))
        }
    }

    private var filmstrip: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 5) {
                    ForEach(model.assets) { asset in
                        let selected = asset.id == model.selectedID
                        let badges = ThumbnailBadges(asset: asset, editedIDs: model.editedAssetIDs)
                        Button { model.select(asset.id) } label: {
                            AssetThumbnail(asset: asset, root: model.library.root).frame(width: 64, height: 48).clipped()
                                .overlay(alignment: .topLeading) { badges }
                                .clipShape(.rect(cornerRadius: 5))
                                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3) }
                        }
                        .buttonStyle(.plain).id(asset.id).accessibilityLabel(asset.name).accessibilityValue(badges.spoken)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("editor.thumbnail.\(asset.id)")
                    }
                }.padding(.horizontal, 10).padding(.vertical, 6)
            }
            .scrollIndicators(.hidden).background(surface).accessibilityIdentifier("editor.filmstrip")
            .disabled(busy || model.adjustment != nil || model.isCropping || model.selectionLoading)
            .onChange(of: model.selectedID, initial: true) { _, id in if let id { reader.scrollTo(id, anchor: .center) } }
        }
    }

    @ViewBuilder private var inspector: some View {
        if let message = model.selectedSaveError {
            VStack(alignment: .leading, spacing: 0) {
                Label("Edits not saved", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.headline).padding(.horizontal).padding(.vertical, 10)
                    .accessibilityIdentifier("editor.unsavedBanner")
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(message).font(.footnote)
                        Button("Retry Save") { model.retrySave() }.buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("editor.retrySave")
                        Button("Keep Edits in a New Copy") { model.recoverAsNewCopy() }.buttonStyle(.bordered)
                            .accessibilityIdentifier("editor.keepEditsCopy")
                        Button("Discard Unsaved Edits", role: .destructive) { discardAssetID = model.selectedID }
                            .accessibilityIdentifier("editor.discardUnsaved")
                            .confirmationDialog("Discard unsaved edits?", isPresented: Binding(get: { discardAssetID != nil }, set: { if !$0 { discardAssetID = nil } }), titleVisibility: .visible, presenting: discardAssetID) { id in
                                Button("Discard Unsaved Edits", role: .destructive) {
                                    if id == model.selectedID, model.selectedSaveError != nil { model.discardUnsavedEdits() }
                                }
                            } message: { _ in Text("The unsaved version will be discarded. Your original image and the recipe on disk stay unchanged.") }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding().disabled(busy || model.selectionLoading)
                }
            }.background(surface)
        } else {
            // Return to the same tool and scroll position after Apply or Cancel.
            toolsInspector
                .opacity(model.adjustment == nil ? 1 : 0)
                .allowsHitTesting(model.adjustment == nil)
                .accessibilityHidden(model.adjustment != nil)
                .overlay {
                    if let session = model.adjustment {
                        adjustmentPanel(session).id(session.id).background(surface)
                    }
                }
                .background(surface)
        }
    }

    @ViewBuilder private func adjustmentPanel(_ session: AdjustmentSession) -> some View {
        switch session.kind {
        case .curves: CurveEditor(model: model, session: session)
        case .hsl: HSLEditor(model: model, session: session)
        case .grading: GradingEditor(model: model, session: session)
        case .film:
            if let catalog = model.imageInfo?.catalog { FilmEditor(model: model, session: session, catalog: catalog) }
        case .neutral: WhiteBalancePicker(model: model, session: session, point: $neutralPoint)
        }
    }

    private var toolsInspector: some View {
        VStack(spacing: 0) {
            if typeSize.isAccessibilitySize {
                Picker("Adjustment tools", selection: $tool) {
                    ForEach(tools, id: \.self) { Text(title(for: $0)).tag($0) }
                }.pickerStyle(.menu).accessibilityIdentifier("editor.tools")
            } else {
                HStack(spacing: 2) {
                    ForEach(tools, id: \.self) { entry in
                        Button { tool = entry } label: {
                            VStack(spacing: 4) {
                                Image(systemName: entry.symbol).font(.body.weight(.medium))
                                Text(title(for: entry)).font(.caption2.weight(.semibold)).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .foregroundStyle(entry == tool ? Color.accentColor : .secondary)
                            .background(entry == tool ? Color.accentColor.opacity(0.13) : .clear, in: .rect(cornerRadius: 8))
                        }.buttonStyle(.plain).accessibilityLabel(title(for: entry))
                            .accessibilityAddTraits(entry == tool ? .isSelected : [])
                            .accessibilityIdentifier("editor.tool.\(entry.rawValue.lowercased())")
                    }
                }.padding(6)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    if let url = model.exportURL {
                        ExportActions(url: url)
                    }
                    if let info = model.imageInfo, info.isProxy {
                        Text("Reduced preview of \(info.width) × \(info.height) original")
                            .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("editor.previewSource")
                    }
                    if exportLimited {
                        Text("Above the 24 MP full-resolution export limit. You can still save edits and export a preview JPEG.")
                            .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("editor.exportLimit")
                    }
                    Group {
                        switch tool {
                        case .light: lightControls
                        case .color: colorControls
                        case .film: FilmStudioPanel(model: model, returnFocus: $returnFocus).id(model.selectedID)
                        case .raw: if sigma { SigmaStudioPanel(model: model, returnFocus: $returnFocus).id(model.selectedID) }
                        case .frame: geometryControls
                        case .detail: DetailControls(model: model).id(model.selectedID).accessibilityIdentifier("editor.detail")
                        }
                    }.disabled(editsLocked)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(15)
            }.id(tool).accessibilityIdentifier("editor.inspector")
        }.background(surface)
    }

    @ViewBuilder private var lightControls: some View {
        action("Tone curves", symbol: "point.topleft.down.to.point.bottomright.curvepath", id: "curves") { model.beginAdjustment(.curves) }
            .disabled(!model.canBeginAdjustment).accessibilityFocused($returnFocus, equals: .curves)
        if let film = model.settings.film {
            let ev = film["evFilm"]?.number ?? 0
            control("Film exposure", value: Binding(get: { ev }, set: { value in model.changeSettings { $0.film?["evFilm"] = .number(value) } }),
                    range: -3...3, step: 0.05, display: String(format: "%+.2f EV", ev), id: "editor.exposure")
        } else {
            field("Exposure", key: "exposure", range: -5...5, step: 0.05, format: "%+.2f EV")
        }
        ForEach([("Contrast", "contrast"), ("Highlights", "highlights"), ("Shadows", "shadows"), ("Whites", "whites"), ("Blacks", "blacks")], id: \.1) { title, key in
            field(title, key: key)
        }
    }

    @ViewBuilder private var colorControls: some View {
        action("HSL color mixer", symbol: "slider.horizontal.3", id: "hsl") { model.beginAdjustment(.hsl) }
            .disabled(!model.canBeginAdjustment).accessibilityFocused($returnFocus, equals: .hsl)
        action("Color grading", symbol: "circle.hexagongrid", id: "grading") { model.beginAdjustment(.grading) }
            .disabled(!model.canBeginAdjustment).accessibilityFocused($returnFocus, equals: .grading)
        if model.selectedAsset?.isRAW == true, let info = model.imageInfo {
            if model.settings.fields["rawColor"]?.object == nil { whiteBalanceControls(info) }
            else { Text("Full spectrum uses layer gains. Turn it off in the RAW tool to use white balance presets.").font(.footnote).foregroundStyle(.secondary) }
        }
        field("Saturation", key: "saturation")
        field("Vibrance", key: "vibrance")
    }

    private static let whiteBalances: [(name: String, kelvin: Double?)] = [
        ("As Shot", nil), ("Daylight", 5500), ("Cloudy", 6500), ("Shade", 7500), ("Tungsten", 2850), ("Flash", 6000)
    ]

    @ViewBuilder private func whiteBalanceControls(_ info: ImageInfo) -> some View {
        let settings = model.settings
        let preset = Self.whiteBalances.first { !settings.hasWhiteBalanceGains && settings.tint == 0 && settings.temperature == $0.kelvin }
        let name = preset?.name ?? "Custom"
        LabeledContent("White balance") {
            Menu {
                ForEach(Self.whiteBalances, id: \.name) { item in
                    Button { setWhiteBalance(item.kelvin, tint: 0) } label: {
                        if item.name == name { Label(item.name, systemImage: "checkmark") } else { Text(item.name) }
                    }
                }
            } label: {
                HStack { Text(name); Image(systemName: "chevron.up.chevron.down").imageScale(.small) }.frame(minHeight: 44)
            }
            .accessibilityLabel("White balance preset").accessibilityValue(name).accessibilityIdentifier("editor.whiteBalance")
        }
        if settings.hasWhiteBalanceGains {
            Text("This recipe uses channel gains. Choose a preset or As Shot to adjust temperature and tint.")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            let temperatures: ClosedRange<Double> = sigma ? 500...50000 : AppleRAW.WhiteBalance.temperatureRange
            let tints: ClosedRange<Double> = sigma ? -2000...2000 : AppleRAW.WhiteBalance.tintRange
            let temperature = settings.temperature ?? model.asShotTemperature
            let tint = settings.temperature == nil && settings.tint == 0 ? info.asShotTint : settings.tint
            if temperatures.contains(temperature), tints.contains(tint) {
                control("Temperature", value: Binding(get: { temperature }, set: { setWhiteBalance($0, tint: tint) }),
                        range: temperatures, step: 50, display: "\(Int(temperature.rounded())) K", id: "editor.temperature")
                control("Tint", value: Binding(get: { tint }, set: { setWhiteBalance(temperature, tint: $0) }),
                        range: tints, step: 1, display: String(format: "%+.0f", tint), id: "editor.tint")
            } else {
                Text("The camera neutral is outside the manual range. Choose a preset to start a custom balance.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func setWhiteBalance(_ temperature: Double?, tint: Double) {
        guard model.settings.temperature != temperature || model.settings.tint != tint || model.settings.hasWhiteBalanceGains else { return }
        model.changeSettings {
            $0.temperature = temperature
            $0.tint = tint
            $0.fields["whiteBalanceGains"] = .null
        }
    }

    private func openCrop() {
        if canOpenCrop { model.beginCrop() }
    }

    @ViewBuilder private var geometryControls: some View {
        action("Crop workspace", symbol: "crop", id: "crop", openCrop).disabled(!canOpenCrop)
        HStack {
            Button { model.rotate(3) } label: { Label("Left", systemImage: "rotate.left") }
                .accessibilityLabel("Rotate left").accessibilityIdentifier("editor.rotateLeft")
            Button { model.rotate(1) } label: { Label("Right", systemImage: "rotate.right") }
                .accessibilityLabel("Rotate right").accessibilityIdentifier("editor.rotateRight")
        }.buttonStyle(.bordered)
        field("Straighten", key: "straighten", range: -45...45, step: 0.1, format: "%+.1f°")
        field("Vertical perspective", key: "pitch", range: -40...40, step: 0.1, format: "%+.1f°")
        field("Horizontal perspective", key: "yaw", range: -40...40, step: 0.1, format: "%+.1f°")
        if let info = model.imageInfo, model.settings["pitch"] != 0 || model.settings["yaw"] != 0 {
            action("Fit crop to perspective", symbol: "arrow.down.right.and.arrow.up.left", id: "fitCrop") {
                model.changeSettings { recipe in
                    recipe.fields["crop"] = CropRect(recipe: recipe).fitted(pitch: recipe["pitch"], yaw: recipe["yaw"], image: CGSize(width: info.width, height: info.height)).json
                }
            }
        }
    }

    private var actionsMenu: some View {
        Menu {
            Section {
                Button("Image info", systemImage: "info.circle") { sheet = .info }
                    .accessibilityIdentifier("editor.info")
                Button("Compare with original", systemImage: "rectangle.split.2x1") { sheet = .compare }
                    .disabled(editsLocked || model.imageInfo == nil || model.isCropping).accessibilityIdentifier("editor.compare")
            }
            Section("Rendered image") {
                Button("JPEG") { model.export(.jpeg) }.disabled(editsLocked || exportLimited)
                Button("16-bit TIFF (sRGB)") { model.export(.tiff) }.disabled(editsLocked || exportLimited)
                if !sigma, exportLimited, model.imageInfo?.isProxy == true {
                    Button("Preview JPEG (up to 1536 px)") { model.exportPreviewJPEG() }
                        .disabled(editsLocked).accessibilityIdentifier("editor.exportPreview")
                }
            }
            Button("Export options…", systemImage: "slider.horizontal.3") { sheet = .exportOptions }
                .disabled(editsLocked || (!sigma && exportLimited) || !model.canStartBatchExport).accessibilityIdentifier("editor.exportOptions")
            if sigma {
                Section("Original RAW") {
                    let x3i = model.selectedAsset?.sourceName.lowercased().hasSuffix(".x3i") == true
                    Button(x3i ? "Original DNG (middle exposure)" : "Original DNG") { model.export(.dng) }.disabled(editsLocked)
                    Text("DNG does not bake edits. Core EXIF metadata only.")
                }
                Section("Desktop edits") {
                    Button("Import sidecar…") { sidecarAssetID = model.selectedID; importingSidecar = true }.disabled(editsLocked)
                    Button("Export sidecar") { model.exportSidecar() }.disabled(editsLocked)
                }
            }
            Section {
                AdjustmentClipboardCommands(model: model).disabled(editsLocked)
                Button("Reload", systemImage: "arrow.clockwise", action: reload).disabled(busy || model.selectionLoading || model.selectedSaveError != nil)
                Button("Reset edits", systemImage: "arrow.counterclockwise", role: .destructive) { confirmingReset = true }.disabled(editsLocked)
            }
        } label: { Label("Export and recipes", systemImage: "square.and.arrow.up") }
        .accessibilityLabel("Export and recipes")
    }

    private func reload() {
        if model.currentEdits == nil { model.select(model.selectedID) } else { model.requestPreview() }
    }

    private var imageInfo: some View {
        NavigationStack {
            List {
                if let asset = model.selectedAsset {
                    Section("Original") {
                        LabeledContent("Name", value: asset.name)
                        LabeledContent("File type", value: URL(fileURLWithPath: asset.sourceName).pathExtension.uppercased())
                        LabeledContent("Imported", value: asset.importedAt.formatted(date: .abbreviated, time: .shortened))
                        if let info = model.imageInfo {
                            LabeledContent("Dimensions", value: "\(info.width) × \(info.height)")
                            if info.isProxy { Text("Editing a reduced preview. Your original remains unchanged.") }
                        }
                    }
                    CaptureMetadataSection(asset: asset, root: model.library.root)
                    if let info = model.imageInfo {
                        Section("Rendering") {
                            let ext = URL(fileURLWithPath: asset.sourceName).pathExtension.lowercased()
                            LabeledContent("Decoder", value: sigma ? "Calibrated Sigma RAW" : asset.isRAW ? "Apple RAW" : "Apple Image I/O")
                            if asset.isRAW { LabeledContent("As-shot temperature", value: "\(Int(info.asShotTemperature)) K") }
                            if ext == "x3i" {
                                LabeledContent("Exposure source", value: model.settings.fields["x3iSource"] == .string("merge") ? "Merged exposures" : "Middle exposure")
                            }
                            if let frame = model.frame { LabeledContent("Edited preview", value: "\(frame.width) × \(frame.height)") }
                        }
                    }
                }
            }
            .navigationTitle("Image info").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sheet = nil } } }
        }
    }

    private func action(_ title: String, symbol: String, id: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
            }.padding(.horizontal, 12).frame(minHeight: 44)
                .background(Color.white.opacity(0.065), in: .rect(cornerRadius: 9))
        }.buttonStyle(.plain).accessibilityIdentifier("editor.\(id)")
    }

    private func field(_ title: String, key: String, range: ClosedRange<Double> = -100...100, step: Double = 1, format: String = "%+.0f") -> some View {
        control(title, value: Binding(get: { model.settings[key] }, set: { value in model.changeSettings { $0[key] = value } }),
                range: range, step: step, display: String(format: format, model.settings[key]), id: "editor.\(key)")
    }

    private func control(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double, display: String, id: String? = nil) -> some View {
        VStack(spacing: 2) {
            HStack { Text(title); Spacer(); Text(display).font(.footnote.monospacedDigit()).foregroundStyle(.secondary) }
            Slider(value: value, in: range, step: step, onEditingChanged: model.groupSliderEdits)
                .accessibilityLabel(title).accessibilityValue(display).accessibilityIdentifier(id ?? title)
        }
    }
}
