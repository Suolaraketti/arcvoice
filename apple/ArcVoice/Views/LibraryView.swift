import Combine
import SwiftUI
import UniformTypeIdentifiers

/// The books, and the way into the reader.
///
/// It does not observe the player, which changes for every sentence read:
/// the list would be rebuilt each time, closing a swipe or a long press
/// under her finger (see the note at the top of `ReaderView`). Of the
/// player it follows only which book is open.
struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var tracker: TrackerStore
    @EnvironmentObject private var nav: TrackerNavigation

    @State private var showingImporter = false
    /// The book in the player, marked in the list.
    @State private var currentBookID: UUID?

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Library")
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            showingImporter = true
                        } label: {
                            Label("Add book", systemImage: "plus")
                        }
                    }
                }
                .navigationDestination(item: $model.openBook) { _ in
                    ReaderView()
                        // The reader keeps the whole screen, as before there were tabs.
                        #if os(iOS)
                        .toolbar(.hidden, for: .tabBar)
                        #endif
                }
                .safeAreaInset(edge: .bottom) {
                    VStack(spacing: 8) {
                        VoiceStatusBanner()
                        NowReadingBar()
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }
        }
        .fileImporter(
            isPresented: $showingImporter,
            // Any file: what it is is decided from its contents.
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { await model.importBook(from: url) }
            case .failure(let error):
                model.importError = error.localizedDescription
            }
        }
        // Dragging a book onto the window adds it. This is the natural way on a Mac.
        .dropDestination(for: URL.self) { urls, _ in
            let books = urls.filter(\.isFileURL)
            guard !books.isEmpty else { return false }
            Task {
                for url in books { await model.importBook(from: url) }
            }
            return true
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 560)
        #endif
        .overlay {
            if model.isImporting {
                ImportingOverlay()
            }
        }
        .onReceive(model.player.$book.map { $0?.id }.removeDuplicates()) { currentBookID = $0 }
        .alert(
            "Couldn't add that book",
            isPresented: Binding(
                get: { model.importError != nil },
                set: { if !$0 { model.importError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.importError ?? "")
        }
    }

    @ViewBuilder
    private var content: some View {
        if library.books.isEmpty {
            ContentUnavailableView {
                Label("No books yet", systemImage: "books.vertical")
            } description: {
                Text("Add a PDF or EPUB from Files or iCloud Drive, or share one to ArcVoice from another app.")
            } actions: {
                Button("Add a book") { showingImporter = true }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            List {
                ForEach(library.sortedBooks) { book in
                    let arc = tracker.data.entry(forBook: book)
                    VStack(alignment: .leading, spacing: 2) {
                        Button {
                            model.open(book)
                        } label: {
                            BookRow(book: book, isCurrent: currentBookID == book.id)
                        }
                        .buttonStyle(.plain)
                        if let arc {
                            // Its own button under the book: the ARC's
                            // status and what it owes next, leading to its
                            // page.
                            Button {
                                showArc(arc, for: book)
                            } label: {
                                ArcLine(arc: arc)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("ARC page, \(arc.stage.label)")
                            .padding(.bottom, 6)
                        }
                    }
                    .swipeActions(edge: .leading) {
                        Button {
                            if let arc { showArc(arc, for: book) } else { trackAsArc(book) }
                        } label: {
                            Label(arc == nil ? "Track as ARC" : "ARC page", systemImage: "checklist")
                        }
                        .tint(.blue)
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            model.delete(book)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    // Right click on a Mac, long press on an iPhone.
                    .contextMenu {
                        if let arc {
                            Button {
                                showArc(arc, for: book)
                            } label: {
                                Label("ARC page", systemImage: "checklist")
                            }
                        } else {
                            Button {
                                trackAsArc(book)
                            } label: {
                                Label("Track as an ARC", systemImage: "checklist")
                            }
                        }
                        Button(role: .destructive) {
                            model.delete(book)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
    }
}

extension LibraryView {
    /// Opens the book's ARC page. An ARC found by its title only is linked
    /// to the book now, so the two stay together if either is renamed.
    fileprivate func showArc(_ arc: ArcEntry, for book: Book) {
        TrackerLinks.show(arc, for: book, tracker: tracker, nav: nav)
    }

    fileprivate func trackAsArc(_ book: Book) {
        TrackerLinks.track(book, tracker: tracker, nav: nav)
    }
}

/// Going from a library book to its ARC page, shared by the library and
/// the reader.
@MainActor
enum TrackerLinks {
    static func show(_ arc: ArcEntry, for book: Book, tracker: TrackerStore, nav: TrackerNavigation) {
        if arc.linkedBookID != book.id {
            tracker.binding(for: arc.id)?.wrappedValue.linkedBookID = book.id
        }
        nav.showArc(arc.id)
    }

    /// Starts tracking a library book as an ARC and opens its new page.
    static func track(_ book: Book, tracker: TrackerStore, nav: TrackerNavigation) {
        var entry = tracker.addEntry(title: book.title)
        entry.linkedBookID = book.id
        tracker.binding(for: entry.id)?.wrappedValue = entry
        nav.showArc(entry.id)
    }
}

/// A library book's ARC in one line: status, what is due, and the arrow
/// to its page.
private struct ArcLine: View {
    let arc: ArcEntry

    var body: some View {
        HStack(spacing: 8) {
            StageBadge(stage: arc.stage)
            if let due = arc.nextDue() {
                Text(DueText.phrase(for: due, entry: arc))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DueText.urgency(for: due))
                    .lineLimit(1)
            } else {
                Text("ARC page")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

private struct BookRow: View {
    let book: Book
    let isCurrent: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(book.title)
                    .font(.headline)
                    .lineLimit(2)
                Spacer()
                if isCurrent {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Current book")
                }
            }
            ProgressView(value: book.progress)
            Text("\(Int((book.progress * 100).rounded()))% read, \(book.pageCount) pages")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

/// Shows the one-time voice download, and any failure with a retry.
private struct VoiceStatusBanner: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        switch model.voiceState {
        case .loading(let progress, let message):
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.footnote.weight(.medium))
                ProgressView(value: min(1, max(0, progress)))
                Text("The voice downloads once, about 350 MB. After that it works offline.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 6) {
                Text("The voice couldn't load")
                    .font(.footnote.weight(.medium))
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                Button("Try again") {
                    Task { await model.prepareVoice() }
                }
                .font(.footnote)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        case .notLoaded, .ready:
            EmptyView()
        }
    }
}

/// A small player strip so the book can be paused or reopened from the
/// library, and from the ARC tabs.
///
/// Of the player it follows only the book and whether it is playing, so
/// reading on does not rebuild it or the screen it sits on. With no book
/// open it takes no room.
struct NowReadingBar: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.showLibrary) private var showLibrary
    /// Keeps its own distance from the screen's edges, for a screen where
    /// it is the only thing at the bottom.
    var inset = false

    @State private var book: Book?
    @State private var playing = false

    var body: some View {
        ZStack {
            // Something to hang the following on while there is no bar.
            Color.clear.frame(width: 0, height: 0)
            if let book {
                if inset {
                    bar(book)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                } else {
                    bar(book)
                }
            }
        }
        .onReceive(model.player.$book) { book = $0 }
        .onReceive(model.player.$state.map { $0 == .playing }.removeDuplicates()) { playing = $0 }
    }

    private func bar(_ book: Book) -> some View {
        HStack(spacing: 12) {
            Button {
                model.open(book)
                showLibrary()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(book.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(playing ? "Reading now" : "Paused")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                Task { await model.togglePlayback() }
            } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(playing ? "Pause" : "Play")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct ImportingOverlay: View {
    var body: some View {
        ZStack {
            Color.black.opacity(0.25).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                Text("Reading the book")
                    .font(.subheadline)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
    }
}
