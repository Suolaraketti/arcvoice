import SwiftUI

/// The app's tabs: the library for reading (the one it opens on), the ARC
/// tracker, and street teams and influencer programs.
struct RootView: View {
    @EnvironmentObject private var model: AppModel

    enum Page: String, Hashable {
        case library, arcs, teams
    }

    @StateObject private var nav = TrackerNavigation(page: RootView.startPage)

    var body: some View {
        TabView(selection: $nav.page) {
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
            if book != nil { nav.page = .library }
        }
        // For the same book opened again, when openBook does not change.
        .environment(\.showLibrary, ShowLibraryAction { nav.page = .library })
        .environmentObject(nav)
        .tint(Theme.berry)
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

// MARK: - Getting from one thing to what belongs with it

/// A screen of the tracker that others lead to: a book's ARC page, the
/// author's street team, an influencer program.
enum TrackerDestination: Hashable {
    case arc(UUID)
    case team(UUID)
    case program(UUID)
}

/// Which tab is showing and what is open in the ARCs and Teams tabs, kept
/// in one place so the library and the reader can lead to an ARC's page.
@MainActor
final class TrackerNavigation: ObservableObject {
    @Published var page: RootView.Page
    @Published var arcPath: [TrackerDestination] = []
    @Published var teamPath: [TrackerDestination] = []

    init(page: RootView.Page) {
        self.page = page
    }

    /// Shows an ARC's page, from the library or the reader.
    func showArc(_ id: UUID) {
        arcPath = [.arc(id)]
        page = .arcs
    }

    /// Opens a screen on top of the one showing. One already open
    /// underneath is gone back to instead, so an ARC and its team opened
    /// from each other do not pile up.
    func push(_ destination: TrackerDestination, in path: ReferenceWritableKeyPath<TrackerNavigation, [TrackerDestination]>) {
        if let index = self[keyPath: path].firstIndex(of: destination) {
            self[keyPath: path].removeSubrange((index + 1)...)
        } else {
            self[keyPath: path].append(destination)
        }
    }

    /// Closes screens of things that were deleted, in either tab.
    func prune(keeping data: TrackerFile) {
        func exists(_ destination: TrackerDestination) -> Bool {
            switch destination {
            case .arc(let id): return data.entries.contains { $0.id == id }
            case .team(let id): return data.teams.contains { $0.id == id }
            case .program(let id): return data.programs.contains { $0.id == id }
            }
        }
        for path in [\TrackerNavigation.arcPath, \TrackerNavigation.teamPath] {
            // Everything from the first missing screen on.
            if let index = self[keyPath: path].firstIndex(where: { !exists($0) }) {
                self[keyPath: path].removeSubrange(index...)
            }
        }
    }
}

/// Opens a tracker screen on top of the one showing, in the same tab, so
/// Back returns to where she came from: a team opened from an ARC goes back
/// to that ARC.
struct PushTrackerAction {
    var run: (TrackerDestination) -> Void = { _ in }

    func callAsFunction(_ destination: TrackerDestination) { run(destination) }
}

extension EnvironmentValues {
    @Entry var pushTracker = PushTrackerAction()
}

/// The screen for a destination, the same in both tabs.
struct TrackerDestinationView: View {
    let destination: TrackerDestination

    var body: some View {
        // Its own identity each, so one replaced by another starts at the
        // top instead of where the last one was scrolled to.
        switch destination {
        case .arc(let id): ArcDetailView(entryID: id).id(id)
        case .team(let id): TeamDetailView(teamID: id).id(id)
        case .program(let id): ProgramDetailView(programID: id).id(id)
        }
    }
}

/// A row that leads to another tracker screen, with the arrow such rows
/// have.
struct TrackerLinkRow<Content: View>: View {
    @Environment(\.pushTracker) private var push
    let destination: TrackerDestination
    @ViewBuilder var content: Content

    var body: some View {
        Button {
            push(destination)
        } label: {
            HStack(spacing: 8) {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
