import SwiftUI
import UIKit

/// Builds the recipe for the "Original" side of a comparison.
enum CompareRecipe {
    /// Fields that set framing or the source frames. The original uses the current values, so both sides align.
    /// All other fields, including denoise and DNG demosaic, keep the validated source defaults.
    static let framing: [String: JSONValue] = [
        "crop": .null, "rotation": .integer(0), "straighten": .number(0),
        "pitch": .number(0), "yaw": .number(0), "x3iSource": .string("middle_exposure"),
    ]

    static func original(defaults: EditSettings, current: EditSettings) -> EditSettings {
        var original = defaults
        var fields = original.fields
        let edited = current.fields
        // The renderer does not write some defaults, so a missing field means its neutral value.
        for (key, neutral) in framing { fields[key] = edited[key] ?? neutral }
        original.fields = fields
        return original
    }
}

/// Divider math in view points. The fraction is the part of the image width that shows the original.
enum CompareSplit {
    static let step = 0.1

    static func fittedRect(image: CGSize, in container: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0, container.width > 0, container.height > 0 else { return .zero }
        let scale = min(container.width / image.width, container.height / image.height)
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    static func fraction(atX x: CGFloat, in rect: CGRect) -> Double {
        guard rect.width > 0 else { return 0.5 }
        return min(max(Double((x - rect.minX) / rect.width), 0), 1)
    }

    static func adjusted(_ fraction: Double, increment: Bool) -> Double {
        min(max(((fraction + (increment ? step : -step)) / step).rounded() * step, 0), 1)
    }

    /// Both previews must have the same shape, or the divider would compare different parts of the image.
    static func aligned(_ a: PixelFrame, _ b: PixelFrame) -> Bool {
        guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return false }
        return abs(Double(a.width) / Double(a.height) - Double(b.width) / Double(b.height)) < 0.01
    }
}

struct CompareView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var images: (original: CGImage, edited: CGImage)?
    @State private var failure: String?
    @State private var rendering = false
    @State private var paused = false
    @State private var generation: UInt64 = 0
    @State private var fraction = 0.5

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let images {
                    comparison(images)
                } else if let failure {
                    ContentUnavailableView {
                        Label("Comparison Unavailable", systemImage: "exclamationmark.triangle")
                    } description: { Text(failure) } actions: {
                        Button("Try Again") { start() }.accessibilityIdentifier("compare.retry")
                    }
                    .foregroundStyle(.white)
                } else {
                    ProgressView("Rendering original and edited previews…").tint(.white).foregroundStyle(.white)
                }
            }
            .navigationTitle("Compare with Original")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("compare.done")
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { start() }
        .onDisappear { stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                // The model pauses the shared worker. Resume only a comparison that did not finish.
                if rendering { stop(); paused = true }
            } else if paused {
                paused = false
                start()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            // The model releases the session and asks for a manual reload, so do not restart the editor preview.
            stop(resumeEditor: false)
            paused = false
            images = nil
            failure = "The comparison was closed to free memory. Try again when fewer apps are open."
        }
    }

    private func comparison(_ images: (original: CGImage, edited: CGImage)) -> some View {
        GeometryReader { proxy in
            let rect = CompareSplit.fittedRect(image: CGSize(width: images.edited.width, height: images.edited.height),
                                               in: proxy.size)
            let dividerX = rect.minX + rect.width * fraction
            ZStack(alignment: .topLeading) {
                Image(decorative: images.edited, scale: 1).resizable()
                    .frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
                Image(decorative: images.original, scale: 1).resizable()
                    .frame(width: rect.width, height: rect.height)
                    .mask(alignment: .leading) { Rectangle().frame(width: rect.width * fraction) }
                    .offset(x: rect.minX, y: rect.minY)
                badge("Original").offset(x: rect.minX + 8, y: rect.minY + 8).opacity(fraction > 0.15 ? 1 : 0)
                badge("Edited").frame(width: rect.width - 16, alignment: .trailing)
                    .offset(x: rect.minX + 8, y: rect.minY + 8).opacity(fraction < 0.85 ? 1 : 0)
                divider(height: rect.height).offset(x: dividerX - 22, y: rect.minY)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { fraction = CompareSplit.fraction(atX: $0.location.x, in: rect) })
        }
        .accessibilityElement(children: .contain)
    }

    private func badge(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule()).accessibilityHidden(true)
    }

    private func divider(height: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(.white).frame(width: 2, height: height).shadow(radius: 2)
            Image(systemName: "chevron.left.chevron.right")
                .font(.footnote.weight(.bold)).foregroundStyle(.black)
                .frame(width: 36, height: 36).background(.white, in: Circle()).shadow(radius: 3)
        }
        .frame(width: 44, height: height)
        .contentShape(Rectangle())
        .accessibilityElement()
        .accessibilityLabel("Comparison divider")
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent original, \(Int(((1 - fraction) * 100).rounded())) percent edited")
        .accessibilityHint("Swipe up to show more of the original. Swipe down to show more of the edit.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: fraction = CompareSplit.adjusted(fraction, increment: true)
            case .decrement: fraction = CompareSplit.adjusted(fraction, increment: false)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("compare.divider")
    }

    // MARK: Rendering

    private func start() {
        guard !rendering else { return }
        guard let asset = model.selectedAsset, let info = model.imageInfo, model.currentEdits != nil, !model.selectionLoading else {
            failure = "Open an image and wait for it to finish loading before comparing."
            return
        }
        generation &+= 1
        let current = generation
        let edited = model.settings
        let original = CompareRecipe.original(defaults: info.defaultRecipe, current: edited)
        images = nil
        failure = nil
        rendering = true
        Task {
            defer { if generation == current { rendering = false } }
            do {
                // Original first, so the shared session ends prepared for the current edit.
                let before = try await model.worker.render(asset: asset, settings: original).frame
                guard generation == current else { return }
                let after = try await model.worker.render(asset: asset, settings: edited).frame
                guard generation == current, model.selectedID == asset.id else { return }
                guard CompareSplit.aligned(before, after) else {
                    failure = "The original and edited previews have different shapes, so they cannot be aligned."
                    return
                }
                guard let a = Self.image(before), let b = Self.image(after) else {
                    failure = "The preview pixels could not be shown."
                    return
                }
                images = (a, b)
            } catch is CancellationError {
                guard generation == current else { return }
                failure = "The comparison was interrupted."
                // The model cancels the worker when the app resigns active. Resume when it is active again.
                if UIApplication.shared.applicationState != .active { paused = true }
            } catch {
                if generation == current { failure = error.localizedDescription }
            }
        }
    }

    /// Ignores late results. If a render is still running, stop it and let the editor render its preview again.
    private func stop(resumeEditor: Bool = true) {
        generation &+= 1
        guard rendering else { return }
        rendering = false
        model.worker.cancel()
        if resumeEditor { model.requestPreview() }
    }

    static func image(_ frame: PixelFrame) -> CGImage? {
        guard frame.width > 0, frame.height > 0, frame.bytesPerRow >= frame.width * 4,
              frame.pixels.count >= frame.bytesPerRow * frame.height,
              let provider = CGDataProvider(data: frame.pixels as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: frame.bytesPerRow, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
