import Photos
import SwiftUI

struct ExportActions: View {
    let url: URL
    @State private var saving = false
    @State private var saved = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ShareLink(item: url) { Label("Share exported file", systemImage: "square.and.arrow.up") }
                .accessibilityIdentifier("export.share")
            if ["jpg", "jpeg", "tif", "tiff", "dng"].contains(url.pathExtension.lowercased()) {
                Button {
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                            guard status == .authorized || status == .limited else {
                                throw EditStorageError("Photos access was not granted. Your exported file is still available to share or save in Files.")
                            }
                            try await PHPhotoLibrary.shared().performChanges {
                                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
                            }
                            saved = true
                        } catch { problem = error.localizedDescription }
                    }
                } label: {
                    Label(saved ? "Saved to Photos" : "Save to Photos", systemImage: saved ? "checkmark.circle.fill" : "photo.badge.plus")
                }
                .disabled(saving || saved)
                .accessibilityIdentifier("export.saveToPhotos")
            }
        }
        .id(url)
        .onChange(of: url) { _, _ in saved = false; problem = nil }
        .alert("Could not save to Photos", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: { Text(problem ?? "") }
    }
}
