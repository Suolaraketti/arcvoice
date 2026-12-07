import SwiftUI

@main
struct ArcVoiceApp: App {
    @StateObject private var model = AppModel.shared
    /// The ARC tracker. Its own store and folder, apart from the library.
    @StateObject private var tracker = TrackerStore()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if os(iOS)
        BackgroundPreparation.register()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.library)
                .environmentObject(model.player)
                .environmentObject(tracker)
                // A PDF or EPUB sent here from Files, Mail or Safari with "Open in".
                .onOpenURL { url in
                    Task { await model.importBook(from: url) }
                }
                // Start loading the voice right away so it is ready by the
                // time she has picked a book.
                .task { await model.prepareVoice() }
                // The position is only written every few seconds while
                // reading on; make sure it is on disk before the app can go.
                .onChange(of: scenePhase) { _, phase in
                    if phase != .active {
                        model.library.flushPosition()
                        tracker.flush()
                    }
                    #if os(iOS)
                    if phase == .background, model.preparesAhead { BackgroundPreparation.schedule() }
                    #endif
                }
        }
    }
}
