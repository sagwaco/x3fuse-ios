import SwiftUI

/// Film stock, print finish and black and white controls. Stock changes render on the photo canvas.
struct FilmStudioPanel: View {
    @ObservedObject var model: AppModel
    let returnFocus: AccessibilityFocusState<AdjustmentSession.Kind?>.Binding
    @State private var kind = StockKind.all
    @State private var draft: FilmDraft?
    @State private var draftSource: UUID?
    @State private var draftFilm: [String: JSONValue]?

    private enum StockKind: String, CaseIterable { case all = "All", color = "Color", mono = "B&W" }

    private var catalog: FilmCatalog? { model.imageInfo?.catalog }
    private var film: [String: JSONValue]? { model.settings.film }
    private var stock: FilmStock? { catalog?.films.first { $0.index == model.settings.filmStock } }
    private var monoFilm: Bool { film != nil && stock?.monochrome == true }
    private var sigma: Bool { model.selectedAsset?.isSigmaRAW == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioGroup(title: nil) {
                Toggle(isOn: Binding(get: { film != nil }, set: { model.setFilmEnabled($0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Film simulation").font(.subheadline.weight(.semibold))
                        Text(film == nil ? "Off" : stock?.name ?? "On").font(.footnote).foregroundStyle(.secondary)
                    }
                }.accessibilityIdentifier("editor.filmEnabled")
                if let catalog { stocks(catalog) }
                Text((film == nil ? "Tap a stock to turn film on. " : "") + (sigma ? "Film replaces the camera color mode and takes longer to render." : "Film takes longer to render."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let catalog, film != nil { finish(catalog) }
            if monoFilm || (!sigma && film == nil && model.settings.hasMonochromeColorSource) {
                StudioGroup(title: "Black and white") { MonochromeControls(model: model) }
                    .accessibilityElement(children: .contain).accessibilityIdentifier("editor.monochrome")
            }
            StudioRowButton(title: "Advanced film", detail: dirty ? "Apply or cancel Finish first" : "Exposure, paper, grain and halation",
                            symbol: "film.stack", action: { model.beginAdjustment(.film) })
                .accessibilityFocused(returnFocus, equals: .film)
                .disabled(dirty || film == nil || !model.canBeginAdjustment).accessibilityIdentifier("editor.filmAdvanced")
        }
        .onChange(of: film) { draft = nil }
        .onChange(of: model.selectedID) { draft = nil }
    }

    @ViewBuilder private func stocks(_ catalog: FilmCatalog) -> some View {
        let hasMono = catalog.films.contains { $0.monochrome == true }
        let hasColor = catalog.films.contains { $0.monochrome != true }
        let shown = catalog.films.filter { kind == .all || ($0.monochrome == true) == (kind == .mono) }
        Group {
            if hasMono && hasColor {
                Picker("Stock type", selection: $kind) {
                    ForEach(StockKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.studioSegmented().accessibilityIdentifier("film.stockKind")
            }
            StudioStrip(items: shown, selected: film == nil ? nil : stock?.index, id: "editor.filmStock", cards: true) { item in
                let selected = film != nil && item.index == stock?.index
                StudioChip(title: item.name, caption: item.monochrome == true ? "Black and white" : "Color", selected: selected, card: true) {
                    if !selected { model.selectFilm(item.index) }
                }
                .accessibilityHint("Applies this stock to the photo.")
                .accessibilityIdentifier("film.stock.\(item.key)")
            }
        }
    }

    /// Print choices are a draft. Apply renders them once on the canvas.
    private func finish(_ catalog: FilmCatalog) -> some View {
        let current = draft ?? FilmDraft(recipe: model.settings, defaults: catalog.defaultFilm)
        let papers = catalog.papers.filter { ($0.monochrome == true) == monoFilm }
        return StudioGroup(title: "Finish", detail: dirty ? "Not applied" : nil) {
            Picker("Output", selection: Binding(get: { current.flag("negative") }, set: { value in edit(catalog) { $0.set("negative", .bool(value)) } })) {
                Text("Print").tag(false); Text("Film scan").tag(true)
            }.studioSegmented().accessibilityIdentifier("film.quickOutput")
            if !current.flag("negative") && !papers.isEmpty {
                StudioStrip(items: papers, selected: Int(current.number("paper")), id: "film.paperStrip") { paper in
                    let selected = paper.index == Int(current.number("paper"))
                    StudioChip(title: paper.name, selected: selected) {
                        edit(catalog) { $0.set("paper", .integer(Int64(paper.index))) }
                    }.accessibilityIdentifier("film.quickPaper.\(paper.key)")
                }
            }
            Toggle("Grain", isOn: Binding(get: { current.flag("grain") }, set: { value in edit(catalog) { $0.set("grain", .bool(value)) } }))
                .accessibilityIdentifier("film.quickGrain")
            Toggle("Halation", isOn: Binding(get: { current.flag("halation") }, set: { value in edit(catalog) { $0.set("halation", .bool(value)) } }))
                .accessibilityIdentifier("film.quickHalation")
            if dirty {
                HStack {
                    Button("Cancel") { draft = nil }.buttonStyle(.bordered).accessibilityIdentifier("film.quickCancel")
                    Spacer()
                    Button("Apply", action: applyDraft).buttonStyle(.borderedProminent)
                        .disabled(model.selectedSaveError != nil).accessibilityIdentifier("film.quickApply")
                }
                Text("The photo updates when you tap Apply.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var dirty: Bool {
        guard let draft else { return false }
        var recipe = model.settings
        draft.apply(to: &recipe)
        return recipe.film != model.settings.film
    }

    private func edit(_ catalog: FilmCatalog, _ change: (inout FilmDraft) -> Void) {
        if draft == nil { draftFilm = film }
        var next = draft ?? FilmDraft(recipe: model.settings, defaults: catalog.defaultFilm)
        change(&next)
        draft = next
        draftSource = model.selectedID
    }

    private func applyDraft() {
        // Apply only onto the film and image the draft started from.
        guard let draft, draftSource == model.selectedID, draftFilm == film, film != nil else { self.draft = nil; return }
        model.changeSettings { draft.apply(to: &$0) }
        self.draft = nil
    }
}

/// Sigma X3F and X3I controls: camera color modes, X3 Fill Light, neutral white balance, full spectrum and X3I source.
struct SigmaStudioPanel: View {
    @ObservedObject var model: AppModel
    let returnFocus: AccessibilityFocusState<AdjustmentSession.Kind?>.Binding

    private var sigma: Bool { model.selectedAsset?.isSigmaRAW == true }
    private var mix: RawLayerMix? { RawLayerMix(recipe: model.settings) }
    private var asShot: [Double]? { model.imageInfo?.asShotGains }
    private var profiles: [CameraProfile] { model.imageInfo?.cameraProfiles ?? [] }
    private var monoFilm: Bool {
        model.settings.film != nil && model.imageInfo?.catalog.films.first { $0.index == model.settings.filmStock }?.monochrome == true
    }

    var body: some View {
        if sigma {
            VStack(alignment: .leading, spacing: 12) {
                if !profiles.isEmpty { colorMode }
                if model.settings.hasMonochromeColorSource && !monoFilm {
                    StudioGroup(title: "Black and white") { MonochromeControls(model: model) }
                        .accessibilityElement(children: .contain).accessibilityIdentifier("editor.monochrome")
                }
                StudioGroup(title: "X3 Fill Light") {
                    StudioSlider(model: model, title: "Fill Light", value: model.settings["fillLight"], range: -2...2, step: 0.1,
                                 format: "%+.1f", id: "editor.fillLight") { value in model.changeSettings { $0["fillLight"] = value } }
                }
                StudioGroup(title: "White balance", detail: whiteBalanceName) {
                    StudioRowButton(title: "Sample a neutral area", detail: nil, symbol: "eyedropper") {
                        model.beginAdjustment(.neutral)
                    }.disabled(!model.canBeginAdjustment).accessibilityIdentifier("editor.neutralPicker")
                        .accessibilityFocused(returnFocus, equals: .neutral)
                }
                fullSpectrum
                X3ISourceControl(model: model)
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("editor.sigmaRaw")
        } else {
            Text("These tools need a Sigma X3F or X3I original.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var selectedProfile: String? {
        guard model.settings.film == nil, mix == nil else { return nil }
        if model.settings.fields["monochrome"] != nil && model.settings.fields["monochrome"] != .null { return "Monochrome" }
        if case .string(let id) = model.settings.fields["cameraProfile"] { return id }
        return "Standard"
    }

    private var colorModeName: String {
        if model.settings.film != nil { return "Film stock" }
        if mix != nil { return "Full spectrum" }
        if model.settings.fields["monochrome"] != nil && model.settings.fields["monochrome"] != .null { return "Monochrome" }
        return profiles.first { $0.id == selectedProfile }?.name ?? "Imported profile"
    }

    private var colorMode: some View {
        StudioGroup(title: "Color mode", detail: colorModeName, id: "editor.cameraMatching") {
            StudioStrip(items: profiles, selected: selectedProfile, id: "editor.cameraMatchingStrip") { profile in
                StudioChip(title: profile.name, selected: profile.id == selectedProfile) {
                    if profile.id != selectedProfile { model.selectCameraProfile(profile.id) }
                }.accessibilityIdentifier("editor.cameraMatching.\(profile.id)")
            }
            if model.settings.film != nil {
                Text("Film simulation is on and replaces the color mode. Choose a mode to turn film off.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if mix != nil {
                Text("Full spectrum is on. Choose a mode to return to calibrated camera color.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var whiteBalanceName: String {
        if mix != nil { return "Layer gains" }
        if model.settings.hasWhiteBalanceGains { return "Neutral sample" }
        if let kelvin = model.settings.temperature { return "\(Int(kelvin)) K" }
        return "As shot"
    }

    private var fullSpectrum: some View {
        let mode = mix.map { $0.monochrome ? 2 : 1 } ?? 0
        let available = RawLayerMix.starting(model.settings, asShot: asShot, monochrome: false) != nil
        let standard = profiles.first { $0.id == "Standard" } ?? profiles.first
        return StudioGroup(title: "Full spectrum") {
            Picker("Full spectrum", selection: Binding(get: { mode }, set: { next in
                if next == 0 {
                    if let standard { model.selectCameraProfile(standard.id) }
                } else if let start = RawLayerMix.starting(model.settings, asShot: asShot, monochrome: next == 2) {
                    model.changeSettings { start.activate(in: &$0) }
                }
            })) {
                Text("Off").tag(0); Text("Color IR").tag(1); Text("Mono IR").tag(2)
            }.studioSegmented().disabled(mode == 0 ? !available : standard == nil).accessibilityIdentifier("editor.fullSpectrum")
            if let mix {
                Text("Full spectrum bypasses calibrated camera color. Tune layer gains and the channel mix for your filter. Off returns to the \(standard?.name ?? "Standard") color mode.")
                    .font(.footnote).foregroundStyle(.secondary)
                FullSpectrumControls(model: model, mix: mix)
            } else {
                Text((model.settings.temperature != nil || model.settings.tint != 0) && !model.settings.hasWhiteBalanceGains
                     ? "For converted full spectrum cameras. Infrared starts with the camera’s as-shot layer gains. Your calibrated white balance is kept for camera matching."
                     : "For converted full spectrum cameras. Infrared starts with the camera’s as-shot layer gains.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Shared studio styling

extension View {
    /// Segmented on regular text sizes. A menu on accessibility sizes, where segments truncate.
    func studioSegmented() -> some View { modifier(StudioSegmented()) }
}

private struct StudioSegmented: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize
    func body(content: Content) -> some View {
        if typeSize.isAccessibilitySize { content.pickerStyle(.menu) } else { content.pickerStyle(.segmented) }
    }
}

/// A rounded group with a title row, as in the Photos editor panels.
struct StudioGroup<Content: View>: View {
    let title: String?
    var detail: String? = nil
    var id: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.subheadline.weight(.semibold))
                    Spacer(minLength: 8)
                    if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
                }
                .accessibilityElement(children: .ignore).accessibilityAddTraits(.isHeader)
                .accessibilityLabel(title).accessibilityValue(detail ?? "")
                .accessibilityIdentifier(id ?? "")
            }
            content
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.055), in: .rect(cornerRadius: 14))
    }
}

/// A horizontal strip of chips that keeps the selected chip in view.
struct StudioStrip<Item: Identifiable, Chip: View>: View {
    let items: [Item]
    let selected: Item.ID?
    let id: String
    /// Cards get a width that leaves part of the next card in view.
    var cards = false
    @ViewBuilder let chip: (Item) -> Chip
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(items) { item in
                        if cards {
                            chip(item).frame(maxHeight: .infinity).id(item.id)
                                .containerRelativeFrame(.horizontal) { width, _ in width / (typeSize.isAccessibilitySize ? 1.25 : 2.4) - 8 }
                        } else {
                            chip(item).frame(maxHeight: .infinity).id(item.id)
                        }
                    }
                }.fixedSize(horizontal: false, vertical: true).padding(.vertical, 1)
            }
            .scrollIndicators(.visible).scrollIndicatorsFlash(onAppear: true)
            .accessibilityIdentifier(id)
            .onAppear { if let selected { reader.scrollTo(selected, anchor: .center) } }
            .onChange(of: selected) { _, id in if let id { withAnimation(reduceMotion ? nil : .default) { reader.scrollTo(id, anchor: .center) } } }
        }
    }
}

struct StudioChip: View {
    let title: String
    var caption: String? = nil
    let selected: Bool
    var card = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                if card {
                    Image(systemName: selected ? "checkmark.circle.fill" : "film").font(.footnote)
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                }
                Text(title).font(.footnote.weight(.semibold)).lineLimit(card ? 3 : 2).multilineTextAlignment(.leading)
                if let caption { Text(caption).font(.caption2).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .frame(maxWidth: card ? .infinity : nil, minHeight: 44, maxHeight: .infinity, alignment: .topLeading)
            .background(selected ? Color.accentColor.opacity(0.28) : Color.white.opacity(0.07), in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 1.5) }
            .contentShape(.rect(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine).accessibilityLabel(caption.map { "\(title), \($0)" } ?? title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

struct StudioRowButton: View {
    let title: String
    let detail: String?
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Image(systemName: symbol).frame(minWidth: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 44)
            .background(Color.white.opacity(0.065), in: .rect(cornerRadius: 10))
            .contentShape(.rect(cornerRadius: 10))
        }.buttonStyle(.plain)
    }
}
