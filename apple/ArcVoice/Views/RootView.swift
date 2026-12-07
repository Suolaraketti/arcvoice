import SwiftUI

/// The app's tabs: the library for reading (the one it opens on), the ARC
/// tracker, and street teams and influencer programs.
struct RootView: View {
    @EnvironmentObject private var model: AppModel

    enum Page: String, Hashable {
        case library, arcs, teams
    }

    @State private var page: Page = RootView.startPage

    var body: some View {
        TabView(selection: $page) {
            Tab("Library", systemImage: "books.vertical", value: Page.library) {
                LibraryView()
            }
            Tab("ARCs", systemImage: "checklist", value: Page.arcs) {
                ArcListView()
            }
            Tab("Teams", systemImage: "person.3", value: Page.teams) {
                TeamsView()
            }
        }
        // Opening a book from anywhere (an ARC's Read button, the
        // now-reading bar, a file sent to the app) shows it in the library,
        // where the reader lives.
        .onChange(of: model.openBook) { _, book in
            if book != nil { page = .library }
        }
        // For the same book opened again, when openBook does not change.
        .environment(\.showLibrary, ShowLibraryAction { page = .library })
    }

    private static var startPage: Page {
        #if DEBUG
        // `-ArcsTab arcs` opens on the ARCs tab, for checking it in the simulator.
        if let name = UserDefaults.standard.string(forKey: "ArcsTab"), let page = Page(rawValue: name) {
            return page
        }
        #endif
        return .library
    }
}

/// Switches to the Library tab, where the reader is.
struct ShowLibraryAction: Equatable {
    var run: () -> Void = {}

    func callAsFunction() { run() }

    /// It always does the same thing, so views reading it never need
    /// redrawing because it was set again.
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension EnvironmentValues {
    @Entry var showLibrary = ShowLibraryAction()
}
