import SwiftUI
import UniformTypeIdentifiers

enum LibraryKind: String, CaseIterable, Identifiable {
    case all, sigma, dng, cameraRAW, photo
    var id: Self { self }

    var title: String {
        switch self {
        case .all: "All Images"
        case .sigma: "Sigma X3F and X3I"
        case .dng: "DNG"
        case .cameraRAW: "Other Camera RAW"
        case .photo: "Photos and Rasters"
        }
    }

    var symbol: String {
        switch self {
        case .all: "photo.on.rectangle.angled"
        case .sigma: "camera.aperture"
        case .dng: "doc.richtext"
        case .cameraRAW: "camera"
        case .photo: "photo"
        }
    }

    func matches(_ asset: ImportedAsset) -> Bool {
        let source = URL(fileURLWithPath: asset.sourceName)
        switch self {
        case .all: return true
        case .sigma: return asset.isSigmaRAW
        case .dng: return asset.isDNG
        case .cameraRAW: return ImageSourceTypes.decoderPrefix(for: source) == "apple-camera-raw-v1"
        case .photo: return ImageSourceTypes.decoderPrefix(for: source) == "apple-imageio-v1"
        }
    }
}

enum LibrarySort: String, CaseIterable, Identifiable {
    case newest = "Newest First", oldest = "Oldest First", name = "Filename"
    var id: Self { self }
}

struct LibraryQuery: Equatable {
    var kind = LibraryKind.all
    var sort = LibrarySort.newest
    var search = ""

    func apply(_ assets: [ImportedAsset], where include: (ImportedAsset) -> Bool = { _ in true }) -> [ImportedAsset] {
        let text = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = assets.filter { kind.matches($0) && (text.isEmpty || $0.name.localizedCaseInsensitiveContains(text)) && include($0) }
        switch sort {
        case .newest: return matched.sorted { $0.importedAt > $1.importedAt }
        case .oldest: return matched.sorted { $0.importedAt < $1.importedAt }
        case .name: return matched.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }
}

/// Selection actions use only images that are both chosen and visible, so hidden images are never exported.
enum LibrarySelection {
    static func allChosen(_ chosen: Set<UUID>, visible: [ImportedAsset]) -> Bool {
        !visible.isEmpty && visible.allSatisfy { chosen.contains($0.id) }
    }

    static func toggleAll(_ chosen: Set<UUID>, visible: [ImportedAsset]) -> Set<UUID> {
        let ids = Set(visible.map(\.id))
        return allChosen(chosen, visible: visible) ? chosen.subtracting(ids) : chosen.union(ids)
    }

    /// Chosen and visible images in library order.
    static func targets(_ chosen: Set<UUID>, visible: [ImportedAsset], library: [ImportedAsset]) -> [ImportedAsset] {
        let ids = Set(visible.map(\.id))
        return library.filter { chosen.contains($0.id) && ids.contains($0.id) }
    }
}

private enum LibrarySection: Hashable { case library, photos }
private enum SidebarItem: Hashable { case kind(LibraryKind), photos }
enum LibraryRoute: Hashable { case editor }

private struct BatchRequest: Identifiable {
    let id = UUID()
    let assets: [ImportedAsset]
}

struct LibraryView: View {
    @ObservedObject var model: AppModel
    @StateObject private var culling = LibraryCulling()
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var path: [LibraryRoute] = []
    @State private var editorUsesSidebar: Bool?
    @State private var section = LibrarySection.library
    @State private var columns = NavigationSplitViewVisibility.automatic
    @State private var query = LibraryQuery()
    @State private var cullingFilter = CullingFilter.all
    @State private var importingFiles = false
    @State private var importsFolder = false
    @State private var showingLicenses = false
    @State private var selecting = false
    @State private var chosen = Set<UUID>()
    @State private var batch: BatchRequest?
    @State private var dropTargeted = false
    /// The candidate for removal. RemoveImportConfirmation asks for confirmation and removes it.
    @State private var removing: ImportedAsset?

    init(model: AppModel, startInPhotos: Bool = false) {
        self.model = model
        _section = State(initialValue: startInPhotos ? .photos : .library)
    }

    /// Work that must not lose its selected image or start a second import.
    private var locked: Bool { model.adjustment != nil || model.isExporting || model.isBenchmarking || model.isTransferringRecipe }
    private var importLocked: Bool { locked || model.isImporting }

    var body: some View {
        Group {
            if editorUsesSidebar ?? (sizeClass == .regular) {
                NavigationSplitView(columnVisibility: $columns) {
                    sidebar
                } detail: {
                    NavigationStack(path: $path) {
                        Group { if section == .photos { photos } else { grid } }
                            .navigationDestination(for: LibraryRoute.self) { _ in editor }
                    }
                }
            } else {
                TabView(selection: $section) {
                    NavigationStack(path: $path) {
                        grid.navigationDestination(for: LibraryRoute.self) { _ in editor }
                    }
                    .tabItem { Label("Library", systemImage: "square.grid.2x2") }
                    .tag(LibrarySection.library)
                    NavigationStack { photos }
                        .tabItem { Label("Photos", systemImage: "photo.on.rectangle") }
                        .tag(LibrarySection.photos)
                }
            }
        }
        .task(id: model.assets.map(\.id)) { await culling.load(model.assets, library: model.library) }
        .onChange(of: model.selectedID, initial: true) { _, id in
            if id != nil, model.selectedAsset != nil {
                section = .library
                if path.isEmpty { path = [.editor] }
            } else if !path.isEmpty {
                path = []
            }
        }
        .onChange(of: path) { _, path in
            // Replacing the navigation stack on a size-class change would reset the open inspector's draft.
            editorUsesSidebar = path.isEmpty ? nil : editorUsesSidebar ?? (sizeClass == .regular)
            // Only a real pop reaches this with a selection; filmstrip changes keep the route.
            if path.isEmpty, model.selectedID != nil { model.select(nil) }
            columns = path.isEmpty ? .automatic : .detailOnly
        }
        .onChange(of: model.assets) { _, assets in chosen.formIntersection(assets.map(\.id)) }
        .fileImporter(isPresented: $importingFiles,
                      allowedContentTypes: importsFolder ? [.folder] : ImageSourceTypes.allowedContentTypes,
                      allowsMultipleSelection: !importsFolder) { result in
            switch result {
            case .success(let urls):
                if importsFolder, let folder = urls.first { model.importFolder(folder) }
                else if !importsFolder, !urls.isEmpty { model.importFiles(urls) }
            case .failure(let error as CocoaError) where error.code == .userCancelled: break
            case .failure(let error): model.message = error.localizedDescription
            }
        }
        .sheet(isPresented: $showingLicenses) { LicensesView() }
        .sheet(item: $batch) { BatchExportSheet(model: model, assets: $0.assets) }
        .modifier(RemoveImportConfirmation(model: model, asset: $removing))
    }

    // MARK: Navigation

    private var sidebar: some View {
        List(selection: Binding<SidebarItem?>(
            get: { section == .photos ? .photos : .kind(query.kind) },
            set: { item in
                switch item {
                case .photos: section = .photos
                case .kind(let kind): section = .library; query.kind = kind
                case nil: return
                }
                if !path.isEmpty { path = [] }
            })) {
            Section("Library") {
                ForEach(LibraryKind.allCases) { kind in
                    Label(kind.title, systemImage: kind.symbol)
                        .badge(model.assets.filter(kind.matches).count)
                        .tag(SidebarItem.kind(kind))
                }
            }
            Section("Import") {
                Label("Photos", systemImage: "photo.on.rectangle").tag(SidebarItem.photos)
                importButton
                folderButton
            }
        }
        .navigationTitle("X3Fuse")
        .disabled(locked)
    }

    private var photos: some View {
        PhotoLibraryView(model: model, openFiles: { if !importLocked { importsFolder = false; importingFiles = true } })
            .safeAreaInset(edge: .bottom) { importStatus }
    }

    private var editor: some View {
        EditorView(model: model)
            .navigationBarBackButtonHidden(locked)
            .toolbar(.hidden, for: .tabBar)
    }

    private var importButton: some View {
        Button { importsFolder = false; importingFiles = true } label: { Label("Import from Files", systemImage: "doc.badge.plus") }
            .disabled(importLocked)
            .accessibilityIdentifier("library.importFiles")
    }

    /// A whole folder, such as DCIM on an SD card or an external drive.
    private var folderButton: some View {
        Button { importsFolder = true; importingFiles = true } label: { Label("Import Folder", systemImage: "folder.badge.plus") }
            .disabled(importLocked)
            .accessibilityIdentifier("library.importFolder")
    }

    // MARK: Grid

    private var visible: [ImportedAsset] {
        query.apply(model.assets) { cullingFilter.matches(culling.mark(for: $0)) }
    }

    private var grid: some View {
        let assets = visible
        let regular = sizeClass == .regular
        return ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: regular || typeSize.isAccessibilitySize ? 144 : 76), spacing: 3)],
                      spacing: 8) {
                ForEach(assets) { tile($0) }
            }
            .padding(.horizontal, regular ? 12 : 3)
            if !assets.isEmpty {
                Text(assets.count == 1 ? "1 image" : "\(assets.count) images")
                    .font(.footnote).foregroundStyle(.secondary).padding()
            }
        }
        .overlay { emptyState(visibleCount: assets.count) }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3)
                    .overlay(alignment: .top) {
                        Label(importLocked ? "Wait for the current task to finish" : "Drop to copy originals into the library",
                              systemImage: "square.and.arrow.down")
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule()).padding(.top, 12)
                    }
                    .padding(4).allowsHitTesting(false)
            }
        }
        .onDrop(of: [.item], isTargeted: $dropTargeted) { DroppedFiles.importDrop($0, model: model) }
        .onChange(of: assets.map(\.id)) { _, ids in chosen.formIntersection(ids) }
        .searchable(text: $query.search, prompt: "Filenames")
        .navigationTitle(selecting ? selectionTitle(assets) : "Library")
        .toolbar { gridToolbar(assets) }
        .safeAreaInset(edge: .bottom) { importStatus }
    }

    private func selectionTitle(_ assets: [ImportedAsset]) -> String {
        let count = LibrarySelection.targets(chosen, visible: assets, library: model.assets).count
        return count == 0 ? "Select Images" : "\(count) Selected"
    }

    @ViewBuilder
    private var importStatus: some View {
        if model.isImporting {
            HStack(spacing: 10) {
                ProgressView()
                Text(model.importProgress.isEmpty ? "Importing…" : model.importProgress)
                    .font(.subheadline).lineLimit(2)
                    .accessibilityIdentifier("library.importProgress")
                Button("Cancel", role: .cancel) { model.cancelImport() }
                    .accessibilityLabel("Cancel import")
                    .accessibilityIdentifier("library.cancelImport")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .padding(.bottom, 8)
        }
    }

    @ViewBuilder
    private func emptyState(visibleCount: Int) -> some View {
        if model.assets.isEmpty {
            ContentUnavailableView {
                Label("No Images Yet", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("Import X3F, X3I, DNG, camera RAW, or photo files from Files, an SD card, or Photos. Originals are copied and kept unchanged.")
            } actions: {
                importButton.buttonStyle(.borderedProminent)
                folderButton
                Button { section = .photos } label: { Label("Browse Photos", systemImage: "photo.on.rectangle") }
                    .disabled(importLocked)
            }
        } else if visibleCount == 0 {
            if !query.search.isEmpty {
                ContentUnavailableView.search(text: query.search)
            } else {
                ContentUnavailableView {
                    Label("No Matching Images", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("No images match the current type, flag, or rating filters.")
                } actions: {
                    Button("Clear Filters") { query.kind = .all; cullingFilter = .all }
                }
            }
        }
    }

    @ToolbarContentBuilder
    private func gridToolbar(_ assets: [ImportedAsset]) -> some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .topBarLeading) {
                Button(LibrarySelection.allChosen(chosen, visible: assets) ? "Deselect All" : "Select All") {
                    chosen = LibrarySelection.toggleAll(chosen, visible: assets)
                }
                .disabled(assets.isEmpty)
                .accessibilityIdentifier("library.selectAll")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") { selecting = false; chosen = [] }.accessibilityIdentifier("library.select")
            }
            ToolbarItem(placement: .bottomBar) {
                let targets = LibrarySelection.targets(chosen, visible: assets, library: model.assets)
                Button {
                    batch = BatchRequest(assets: targets)
                } label: { Label("Export \(targets.count)", systemImage: "square.and.arrow.up") }
                    .labelStyle(.titleAndIcon)
                    .disabled(targets.isEmpty || !model.canStartBatchExport)
                    .accessibilityIdentifier("library.exportSelected")
            }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    importButton
                    folderButton
                } label: { Label("Import", systemImage: "plus") }
                    .disabled(importLocked)
                    .accessibilityIdentifier("library.import")
                CullingFilterMenu(filter: $cullingFilter)
                Menu {
                    Picker("Sort", selection: $query.sort) {
                        ForEach(LibrarySort.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if sizeClass != .regular {
                        Picker("Show", selection: $query.kind) {
                            ForEach(LibraryKind.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                        }
                    }
                    Section {
                        Button { selecting = true } label: { Label("Select Images", systemImage: "checkmark.circle") }
                            .disabled(model.assets.isEmpty)
                        Button { batch = BatchRequest(assets: model.assets) } label: {
                            Label("Export All…", systemImage: "square.and.arrow.up.on.square")
                        }.disabled(model.assets.isEmpty || !model.canStartBatchExport)
                    }
                    Button { showingLicenses = true } label: { Label("Licenses", systemImage: "info.circle") }
                } label: { Label("More", systemImage: "ellipsis.circle") }
                    .accessibilityIdentifier("library.more")
            }
        }
    }

    private func tile(_ asset: ImportedAsset) -> some View {
        let mark = culling.mark(for: asset)
        let isChosen = chosen.contains(asset.id)
        let format = URL(fileURLWithPath: asset.sourceName).pathExtension.uppercased()
        let badges = ThumbnailBadges(asset: asset, editedIDs: model.editedAssetIDs)
        return Button {
            if selecting {
                if isChosen { chosen.remove(asset.id) } else { chosen.insert(asset.id) }
            } else {
                model.select(asset.id)
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                AssetThumbnail(asset: asset, root: model.library.root)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay(alignment: .topLeading) { badges }
                    .overlay(alignment: .bottomLeading) {
                        if mark.flag != .unflagged || mark.stars > 0 {
                            HStack(spacing: 3) {
                                if mark.flag != .unflagged { Image(systemName: mark.flag.symbol) }
                                if mark.stars > 0 { Text("\(mark.stars)"); Image(systemName: "star.fill") }
                            }
                            .font(.caption2).padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.ultraThinMaterial, in: Capsule()).padding(5)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if selecting {
                            Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                                .font(.title3).symbolRenderingMode(.palette)
                                .foregroundStyle(.white, isChosen ? Color.accentColor : .black.opacity(0.3))
                                .padding(5)
                        }
                    }
                    .opacity(selecting && !isChosen ? 0.75 : 1)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                Text(asset.name).font(.caption2).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!selecting && (model.isImporting || locked))
        .contextMenu {
            if !selecting {
                Button { model.select(asset.id) } label: { Label("Edit", systemImage: "slider.horizontal.3") }
                    .disabled(model.isImporting || locked)
            }
            CullingMenu(asset: asset, culling: culling, library: model.library)
            Button(role: .destructive) { removing = asset } label: {
                Label("Remove Imported Copy…", systemImage: "trash")
            }
            .disabled(!model.canRemoveImport(asset) || culling.writing.contains(asset.id))
            .accessibilityIdentifier("library.removeImport")
        }
        .accessibilityLabel(asset.name)
        .accessibilityValue([format, badges.spoken.isEmpty ? nil : badges.spoken, mark.flag == .unflagged ? nil : mark.flag.title,
                             mark.stars > 0 ? "\(mark.stars) stars" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier("library.asset.\(asset.name)")
    }
}
