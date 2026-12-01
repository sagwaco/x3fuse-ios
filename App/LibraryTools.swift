import SwiftUI

enum CullingFlag: String, Codable, CaseIterable {
    case unflagged, pick, reject

    var title: String { switch self { case .unflagged: "Unflagged"; case .pick: "Pick"; case .reject: "Reject" } }
    var symbol: String { switch self { case .unflagged: "flag.slash"; case .pick: "flag.fill"; case .reject: "xmark.circle" } }
}

struct CullingMark: Codable, Equatable {
    private(set) var version = 1
    var flag = CullingFlag.unflagged
    var stars = 0
}

extension AssetLibrary {
    private func cullingURL(_ asset: ImportedAsset) -> URL {
        store.root.appendingPathComponent(asset.id.uuidString).appendingPathComponent("culling.json")
    }

    func loadCulling(_ asset: ImportedAsset) throws -> CullingMark {
        guard let data = try AssetStore.readIfPresent(cullingURL(asset)) else { return CullingMark() }
        let mark = try JSONDecoder().decode(CullingMark.self, from: data)
        guard mark.version == 1, (0...5).contains(mark.stars) else {
            throw EditStorageError("Unsupported flag or rating data. It was kept unchanged.")
        }
        return mark
    }

    func cullingSnapshot(_ assets: [ImportedAsset]) -> (marks: [UUID: CullingMark], errors: [UUID: String]) {
        var marks: [UUID: CullingMark] = [:], errors: [UUID: String] = [:]
        for asset in assets {
            guard !Task.isCancelled else { break }
            do { marks[asset.id] = try loadCulling(asset) }
            catch { errors[asset.id] = error.localizedDescription }
        }
        return (marks, errors)
    }

    func setCulling(_ asset: ImportedAsset, flag: CullingFlag? = nil, stars: Int? = nil) throws -> CullingMark {
        var mark = try loadCulling(asset)
        if let flag { mark.flag = flag }
        if let stars {
            guard (0...5).contains(stars) else { throw EditStorageError("Choose a rating from 0 to 5.") }
            mark.stars = stars
        }
        try JSONEncoder().encode(mark).write(to: cullingURL(asset), options: .atomic)
        return mark
    }
}

@MainActor
final class LibraryCulling: ObservableObject {
    @Published private(set) var marks: [UUID: CullingMark] = [:]
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var writing: Set<UUID> = []

    func mark(for asset: ImportedAsset) -> CullingMark { marks[asset.id] ?? CullingMark() }

    func load(_ assets: [ImportedAsset], library: AssetLibrary) async {
        let missing = assets.filter { marks[$0.id] == nil }
        guard !missing.isEmpty else { return }
        let snapshot = await library.cullingSnapshot(missing)
        guard !Task.isCancelled else { return }
        marks.merge(snapshot.marks) { existing, _ in existing }
        errors = errors.filter { snapshot.marks[$0.key] == nil }.merging(snapshot.errors) { _, new in new }
    }

    func set(_ asset: ImportedAsset, flag: CullingFlag? = nil, stars: Int? = nil, library: AssetLibrary) async {
        guard writing.insert(asset.id).inserted else { return }
        defer { writing.remove(asset.id) }
        do {
            marks[asset.id] = try await library.setCulling(asset, flag: flag, stars: stars)
            errors[asset.id] = nil
        } catch { errors[asset.id] = error.localizedDescription }
    }
}

struct CullingFilter: Equatable {
    enum Comparison: String, CaseIterable { case atLeast = "At least", exactly = "Exactly", atMost = "At most" }
    var flags: Set<CullingFlag> = []
    var comparison = Comparison.atLeast
    var stars = 0
    static let all = CullingFilter()

    func matches(_ mark: CullingMark) -> Bool {
        guard flags.isEmpty || flags.contains(mark.flag) else { return false }
        switch comparison {
        case .atLeast: return mark.stars >= stars
        case .exactly: return mark.stars == stars
        case .atMost: return mark.stars <= stars
        }
    }
}

struct CullingFilterMenu: View {
    @Binding var filter: CullingFilter

    var body: some View {
        Menu {
            Section("Show flags") {
                ForEach(CullingFlag.allCases, id: \.self) { flag in
                    Toggle(flag.title, isOn: Binding(get: { filter.flags.contains(flag) }, set: { selected in
                        if selected { filter.flags.insert(flag) } else { filter.flags.remove(flag) }
                    }))
                }
            }
            Section("Star rating") {
                Picker("Match", selection: $filter.comparison) {
                    ForEach(CullingFilter.Comparison.allCases, id: \.self) { Text($0.rawValue) }
                }
                Picker("Stars", selection: $filter.stars) {
                    ForEach(0...5, id: \.self) { Text($0 == 1 ? "1 star" : "\($0) stars") }
                }
            }
            Button("Clear filters") { filter = .all }.disabled(filter == .all)
        } label: {
            Label("Filter", systemImage: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityLabel(filter == .all ? "Filter library" : "Filter library, filters active")
    }
}

struct CullingMenu: View {
    let asset: ImportedAsset
    @ObservedObject var culling: LibraryCulling
    let library: AssetLibrary

    var body: some View {
        let mark = culling.mark(for: asset)
        Menu {
            if let error = culling.errors[asset.id] { Text(error) }
            if culling.marks[asset.id] != nil {
                Picker("Flag", selection: Binding(get: { mark.flag }, set: { flag in
                    Task { await culling.set(asset, flag: flag, library: library) }
                })) {
                    ForEach(CullingFlag.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol) }
                }
                Picker("Rating", selection: Binding(get: { mark.stars }, set: { stars in
                    Task { await culling.set(asset, stars: stars, library: library) }
                })) {
                    ForEach(0...5, id: \.self) { Text($0 == 0 ? "Unrated" : ($0 == 1 ? "1 star" : "\($0) stars")) }
                }
            } else if culling.errors[asset.id] != nil {
                Button("Reload flag and rating") { Task { await culling.load([asset], library: library) } }
            } else { Text("Loading…") }
        } label: {
            Label("Flag and rate", systemImage: culling.errors[asset.id] == nil ? "flag" : "exclamationmark.triangle")
        }
        .disabled(culling.writing.contains(asset.id))
        .accessibilityValue(culling.errors[asset.id] ?? "\(mark.flag.title), \(mark.stars) stars")
    }
}
