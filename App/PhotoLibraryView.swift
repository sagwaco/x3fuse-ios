import PhotosUI
import SwiftUI

struct PhotoLibraryView: View {
    @ObservedObject var model: AppModel
    let openFiles: () -> Void
    @StateObject private var library = PhotoBrowser()
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            switch library.access {
            case .authorized, .limited: browser
            case .notDetermined:
                accessMessage("Browse your photos", "Choose which photos this app can see, or import from Files without sharing your library.") {
                    Button("Choose Photos Access") { Task { await library.requestAccess() } }
                        .accessibilityIdentifier("photos.authorize")
                }
            case .denied:
                accessMessage("Photos access is off", "Allow selected or full access in Settings to browse your photos here.") {
                    Button("Open Settings") { openURL(URL(string: UIApplication.openSettingsURLString)!) }
                }
            default:
                accessMessage("Photos access is restricted", "This device does not allow access to the photo library. You can still import originals from Files.") { EmptyView() }
            }
        }
        .onAppear { library.start() }
        .onDisappear { library.stop() }
        .onChange(of: phase) { _, phase in if phase == .active { library.refresh() } }
    }

    private var filesButton: some View {
        Button(action: openFiles) { Label("Import from Files", systemImage: "folder") }
            .disabled(importDisabled || library.resolving != nil)
    }

    private var importDisabled: Bool {
        model.isImporting || model.isExporting || model.isBenchmarking || model.isTransferringRecipe
    }

    private func accessMessage<Actions: View>(_ title: String, _ description: String, @ViewBuilder actions: () -> Actions) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: "photo.on.rectangle.angled")
        } description: {
            Text(description)
        } actions: {
            VStack(spacing: 12) {
                actions().buttonStyle(.borderedProminent)
                filesButton.buttonStyle(.bordered)
            }
        }
    }

    private var browser: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading) {
                    Picker("Album", selection: Binding(get: { library.album }, set: library.chooseAlbum)) {
                        ForEach(library.albums) { Text($0.title).tag($0.id) }
                    }
                    .pickerStyle(.menu).buttonStyle(.plain).font(.headline)
                    .accessibilityIdentifier("photos.albums")
                    if let result = library.photos { Text("\(result.count) photos").font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                Button(library.selection == nil ? "Select" : "Cancel") { library.toggleSelectionMode() }
                    .disabled(importDisabled || (library.selection == nil && (library.photos?.count ?? 0) == 0))
                    .accessibilityIdentifier("photos.select")
                filesButton.labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
            }.padding(.horizontal).padding(.vertical, 4)
            if library.access == .limited {
                HStack {
                    Label("Limited Photos access", systemImage: "lock").font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    LimitedLibraryButton().fixedSize()
                }.padding(.horizontal)
            }
            if let result = library.photos {
                if result.count == 0 {
                    ContentUnavailableView("No photos to show", systemImage: "photo", description: Text(library.access == .limited ? "Choose another album, use Manage to share more photos, or import from Files." : "Choose another album, add photos in Photos, or import from Files."))
                } else {
                    let copies = savedPhotoCopies(in: model.assets)
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 76, maximum: 144), spacing: 2)], spacing: 2) {
                            ForEach(0..<result.count, id: \.self) { index in
                                let asset = result.object(at: index)
                                let edited = copies[asset.localIdentifier].map { model.editedAssetIDs.contains($0.id) } ?? false
                                PhotoTile(asset: asset, index: index, locallyEdited: edited,
                                          selection: library.selection.map { $0.contains(asset.localIdentifier) }) {
                                    if library.selection != nil { library.toggle(asset.localIdentifier) }
                                    else { model.importPhotos([asset]) }
                                }.id(asset.localIdentifier)
                            }
                        }
                    }.disabled(importDisabled || library.resolving != nil)
                }
            } else {
                Spacer(); ProgressView("Loading photos…"); Spacer()
            }
            if let selection = library.selection {
                HStack {
                    Text("\(selection.count) selected").font(.subheadline)
                    Spacer()
                    if library.resolving != nil { ProgressView("Checking selection…") }
                    else {
                        Button("Import Selected") { library.importSelection(using: model) }
                            .buttonStyle(.borderedProminent).disabled(selection.isEmpty || importDisabled)
                            .accessibilityIdentifier("photos.importSelected")
                    }
                }.padding(.horizontal).padding(.vertical, 6).background(.bar)
            }
        }
    }
}

private enum PhotoAlbum: Hashable {
    case all, favorites, user(String)

    struct Row: Identifiable {
        let id: PhotoAlbum
        let title: String
        static let defaults = [Row(id: .all, title: "All Photos"), Row(id: .favorites, title: "Favorites")]
    }

    private func fetch(identifiers: [String]? = nil) -> PHFetchResult<PHAsset>? {
        let options = PHFetchOptions()
        options.wantsIncrementalChangeDetails = false
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var predicates = [NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)]
        if self == .favorites { predicates.append(NSPredicate(format: "favorite == YES")) }
        if let identifiers { predicates.append(NSPredicate(format: "localIdentifier IN %@", identifiers)) }
        options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        if case .user(let id) = self {
            guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
            return PHAsset.fetchAssets(in: collection, options: options)
        }
        return PHAsset.fetchAssets(with: options)
    }

    func snapshot() async -> ([Row], PHFetchResult<PHAsset>?) {
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        var rows = Row.defaults
        albums.enumerateObjects { album, _, _ in
            rows.append(Row(id: .user(album.localIdentifier), title: album.localizedTitle ?? "Untitled Album"))
        }
        return (rows, rows.contains(where: { $0.id == self }) ? fetch() : nil)
    }

    func resolve(_ identifiers: [String]) async -> [PHAsset]? {
        guard let match = fetch(identifiers: identifiers) else { return nil }
        return photosInSelectionOrder(identifiers, fetched: match.objects(at: IndexSet(integersIn: 0..<match.count)), id: \.localIdentifier)
    }
}

// PhotoKit doesn't promise to return a filtered query in tap order. A missing
// identifier means access or membership changed; never substitute its old grid index.
func photosInSelectionOrder<Photo>(_ identifiers: [String], fetched: [Photo], id: KeyPath<Photo, String>) -> [Photo]? {
    let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0[keyPath: id], $0) })
    let ordered = identifiers.compactMap { byID[$0] }
    return ordered.count == identifiers.count ? ordered : nil
}

@MainActor
private final class PhotoBrowser: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published private(set) var photos: PHFetchResult<PHAsset>?
    @Published private(set) var albums = PhotoAlbum.Row.defaults
    @Published private(set) var album = PhotoAlbum.all
    @Published private(set) var selection: [String]?
    @Published private(set) var resolving: Task<Void, Never>?
    private var visible = false
    private var observing = false
    private var load: Task<Void, Never>?

    func start() { visible = true; refresh() }

    func stop() {
        visible = false
        load?.cancel()
        photos = nil
        albums = PhotoAlbum.Row.defaults
        album = .all
        endSelection()
        observe(false)
    }

    func requestAccess() async {
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        refresh()
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in self?.refresh() }
    }

    func refresh() {
        guard visible else { return }
        load?.cancel()
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if access != status {
            photos = nil
            albums = PhotoAlbum.Row.defaults
            album = .all
            endSelection()
            access = status
        }
        let allowed = status == .authorized || status == .limited
        observe(allowed)
        guard allowed else { return }
        load = Task {
            guard !Task.isCancelled else { return }
            let (rows, result) = await album.snapshot()
            guard !Task.isCancelled else { return }
            albums = rows
            if let result { photos = result }
            else { chooseAlbum(.all) }
        }
    }

    func chooseAlbum(_ next: PhotoAlbum) {
        guard next != album else { return }
        endSelection()
        photos = nil
        album = next
        refresh()
    }

    private func endSelection() {
        resolving?.cancel()
        resolving = nil
        selection = nil
    }

    func toggleSelectionMode() {
        if selection == nil { selection = [] }
        else { endSelection() }
    }

    func toggle(_ id: String) {
        guard resolving == nil else { return }
        if let index = selection?.firstIndex(of: id) { selection?.remove(at: index) }
        else { selection?.append(id) }
    }

    func importSelection(using model: AppModel) {
        guard let ids = selection, !ids.isEmpty, resolving == nil else { return }
        resolving = Task {
            let assets = await album.resolve(ids)
            guard !Task.isCancelled else { return }
            resolving = nil
            guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == access,
                  let assets else {
                selection = []
                refresh()
                model.message = "The album or your Photos access changed. Review your selection and try again. Nothing was imported."
                return
            }
            guard model.canWorkInForeground, !model.isImporting, !model.isExporting,
                  !model.isTransferringRecipe, !model.isBenchmarking else { return }
            endSelection()
            model.importPhotos(assets)
        }
    }

    private func observe(_ enabled: Bool) {
        guard enabled != observing else { return }
        observing = enabled
        if enabled { PHPhotoLibrary.shared().register(self) }
        else { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }
}

// Use this view's controller so the picker opens in the right iPad window.
private struct LimitedLibraryButton: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        let host = UIViewController()
        let button = UIButton(type: .system)
        button.configuration = .plain()
        button.configuration?.title = "Manage"
        button.accessibilityLabel = "Manage selected photos"
        button.accessibilityIdentifier = "photos.manage"
        button.addAction(UIAction { [weak host] _ in
            guard let host else { return }
            PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: host)
        }, for: .touchUpInside)
        host.view = button
        return host
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: UIViewController, context: Context) -> CGSize? {
        let size = uiViewController.view.intrinsicContentSize
        return CGSize(width: size.width, height: max(size.height, 44))
    }
}

private actor PhotoBadgeReader {
    static let shared = PhotoBadgeReader()

    func read(_ asset: PHAsset) -> (raw: Bool, adjusted: Bool) {
        guard !Task.isCancelled else { return (false, false) }
        // Resource descriptors only. Reading a badge must never download an iCloud original.
        let raw = PHAssetResource.assetResources(for: asset).contains { PhotoOriginal($0).isRawOriginal }
        if #available(iOS 18, *) {
            return (raw, asset.adjustmentsState == .userAdjusted)
        }
        return (raw, asset.hasAdjustments)
    }
}

private struct PhotoTile: View {
    let asset: PHAsset
    let index: Int
    let locallyEdited: Bool
    let selection: Bool?
    let activate: () -> Void
    @State private var metadata = (raw: false, adjusted: false)
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?
    @State private var inCloud = false
    @State private var request: PHImageRequestID?
    @State private var token: UUID?

    var body: some View {
        Button(action: activate) {
            thumbnail
                .overlay(alignment: .topLeading) { ThumbnailBadges(raw: metadata.raw, edited: locallyEdited || metadata.adjusted) }
                .overlay(alignment: .bottomTrailing) {
                    if let selection {
                        Image(systemName: selection ? "checkmark.circle.fill" : "circle")
                            .symbolRenderingMode(.palette).foregroundStyle(.white, Color.accentColor)
                            .background(.black.opacity(0.45), in: Circle()).padding(5).accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(asset.creationDate.map { "Photo from \($0.formatted())" } ?? "Photo \(index + 1)")
        .accessibilityValue([metadata.raw ? "RAW" : nil, locallyEdited ? "Edited in X3Fuse" : nil,
                             metadata.adjusted ? "Edited in Photos" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(selection == nil ? "Imports the original for editing" : "Toggles selection")
        .accessibilityAddTraits(selection == true ? .isSelected : [])
        .accessibilityIdentifier("photos.asset.\(index)")
        .task(id: asset.modificationDate) {
            let result = await PhotoBadgeReader.shared.read(asset)
            if !Task.isCancelled { metadata = result }
        }
    }

    private var thumbnail: some View {
        Rectangle().fill(.quaternary).aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else { Image(systemName: inCloud ? "icloud.and.arrow.down" : "photo").foregroundStyle(.secondary) }
            }.clipped().contentShape(Rectangle())
            .onAppear { load() }
            .onChange(of: asset.modificationDate) { _, _ in load() }
            .onDisappear { cancel() }
    }

    private func load() {
        cancel()
        let current = UUID()
        token = current
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .fastFormat
        options.resizeMode = .fast
        let size = CGSize(width: 144 * scale, height: 144 * scale)
        request = PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFill, options: options) { value, info in
            let remote = info?[PHImageResultIsInCloudKey] as? Bool == true
            Task { @MainActor in
                guard token == current else { return }
                image = value
                inCloud = remote
            }
        }
    }

    private func cancel() {
        token = nil
        if let request { PHImageManager.default().cancelImageRequest(request) }
        request = nil
        image = nil
        inCloud = false
    }
}
