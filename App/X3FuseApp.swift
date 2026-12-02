import SwiftUI

@main
struct X3FuseApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .task { await model.start() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { model.enterBackground() }
                    else { model.setActive(phase == .active) }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in model.setActive(false) }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in model.setActive(true) }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in model.memoryWarning() }
        }
    }
}

private struct ContentView: View {
    @ObservedObject var model: AppModel
    @AppStorage("didFinishWelcome") private var didFinishWelcome = false
    @State private var startInPhotos = false
    @State private var replay = ProcessInfo.processInfo.arguments.contains("--show-welcome")
    private let bypass = ["--skip-welcome", "--benchmark"].contains(where: ProcessInfo.processInfo.arguments.contains)

    var body: some View {
        Group {
            if !bypass && (replay || !didFinishWelcome) {
                WelcomeView { photosGranted in
                    startInPhotos = photosGranted
                    didFinishWelcome = true
                    replay = false
                }
            } else {
                LibraryView(model: model, startInPhotos: startInPhotos)
            }
        }
        .safeAreaInset(edge: .bottom) { ExportJobBanner(batch: model.batchExport, model: model) }
        .preferredColorScheme(.dark)
        .onOpenURL { url in
            guard url.isFileURL else { return }
            model.openDocument(url)
        }
        .alert("X3Fuse", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("OK") { model.message = nil }
        } message: { Text(model.message ?? "") }
    }
}

struct LicensesView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("X3Fuse Native is licensed under GPL-3.0. It uses the shared X3Fuse image engine and the following third-party work.")
                    ForEach(["NOTICE", "GPL-3.0", "SPEKTRAFILM_LICENSE", "COLOUR_LICENSE", "NUMPY_LICENSE"], id: \.self) { name in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(name).font(.headline)
                            Text(licenseText(name)).font(.caption).textSelection(.enabled)
                        }
                    }
                }.padding()
            }
            .navigationTitle("Licenses")
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func licenseText(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: name == "NOTICE" ? nil : "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "License file unavailable." }
        return text
    }
}
