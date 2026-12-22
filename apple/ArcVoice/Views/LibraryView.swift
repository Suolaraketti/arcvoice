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
                        NaturalVoiceCard()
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
            EmptyShelf { showingImporter = true }
                .onPaper()
        } else {
            let books = library.sortedBooks
            List {
                // The book she was last in, ready to carry on with.
                if let first = books.first {
                    row(first, featured: true)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 10, trailing: 16))
                }
                if books.count > 1 {
                    Section {
                        ForEach(books.dropFirst()) { book in
                            row(book, featured: false)
                                .listRowSeparatorTint(Theme.line)
                        }
                    } header: {
                        Text("Your shelf")
                            .font(Theme.title(.title3))
                            .foregroundStyle(Theme.ink)
                            .textCase(nil)
                            .padding(.top, 6)
                    }
                }
            }
            .listStyle(.plain)
            .onPaper()
        }
    }

    /// A book with everything that can be done to it: open it, go to its
    /// ARC page, swipe or long press for the rest.
    private func row(_ book: Book, featured: Bool) -> some View {
        let arc = tracker.data.entry(forBook: book)
        return VStack(alignment: .leading, spacing: featured ? 12 : 4) {
            Button {
                model.open(book)
            } label: {
                if featured {
                    FeaturedBook(book: book, arc: arc, isCurrent: currentBookID == book.id)
                } else {
                    BookRow(book: book, arc: arc, isCurrent: currentBookID == book.id)
                }
            }
            .buttonStyle(.plain)
            if featured {
                HStack(spacing: 12) {
                    Button {
                        listen(to: book)
                    } label: {
                        Label(book.progress > 0 ? "Resume" : "Listen", systemImage: "play.fill")
                            .imageScale(.small)
                    }
                    .buttonStyle(BerryPillStyle())
                    if let arc {
                        arcButton(arc, for: book)
                    }
                    Spacer(minLength: 0)
                }
            } else if let arc {
                // Its own button under the book: the ARC's status and what
                // it owes next, leading to its page.
                arcButton(arc, for: book)
                    .padding(.leading, 58)
                    .padding(.bottom, 4)
            }
        }
        .padding(featured ? 16 : 0)
        .background {
            if featured { Color.clear.card() }
        }
        .listRowBackground(Color.clear)
        .swipeActions(edge: .leading) {
            Button {
                if let arc { showArc(arc, for: book) } else { trackAsArc(book) }
            } label: {
                Label(arc == nil ? "Track as ARC" : "ARC page", systemImage: "checklist")
            }
            .tint(Theme.berry)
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

    private func arcButton(_ arc: ArcEntry, for book: Book) -> some View {
        Button {
            showArc(arc, for: book)
        } label: {
            ArcLine(arc: arc)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("ARC page, \(arc.stage.label)")
    }

    /// Opens the book and starts reading it aloud from where she left off.
    private func listen(to book: Book) {
        model.open(book)
        guard model.player.book?.id == book.id, model.player.state != .playing else { return }
        Task { await model.resume() }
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
                    .foregroundStyle(Theme.inkSoft)
                    .lineLimit(1)
                    .fixedSize()
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

/// "43% read · 8 pages", or "8 pages" for a book not started.
private func readingSummary(_ book: Book) -> String {
    let pages = book.pageCount == 1 ? "1 page" : "\(book.pageCount) pages"
    let percent = Int((book.progress * 100).rounded())
    if book.progress >= 0.995 { return "Finished \u{00B7} \(pages)" }
    return percent > 0 ? "\(percent)% read \u{00B7} \(pages)" : pages
}

/// A library book's cover: the ARC's cover picture when it has one,
/// otherwise a cloth cover made for the title.
private struct LibraryCover: View {
    @EnvironmentObject private var tracker: TrackerStore
    let book: Book
    let arc: ArcEntry?
    let width: CGFloat

    var body: some View {
        if let cover = arc?.cover {
            BookCover(title: book.title, width: width) {
                StoredPicture(url: tracker.thumbnailURL(cover.id))
            }
        } else {
            BookCover(title: book.title, width: width)
        }
    }
}

/// The book at the top of the library: the one to carry on with.
private struct FeaturedBook: View {
    let book: Book
    let arc: ArcEntry?
    let isCurrent: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            LibraryCover(book: book, arc: arc, width: 92)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(book.progress > 0 ? "Continue reading" : "Up next")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.berry)
                    if isCurrent {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption2)
                            .foregroundStyle(Theme.berry)
                            .accessibilityLabel("Current book")
                    }
                }
                Text(book.title)
                    .font(Theme.title(.title2))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                ReadingProgressBar(value: book.progress)
                Text(readingSummary(book))
                    .font(.footnote)
                    .foregroundStyle(Theme.inkSoft)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity, minHeight: 138, alignment: .topLeading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct BookRow: View {
    let book: Book
    let arc: ArcEntry?
    let isCurrent: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            LibraryCover(book: book, arc: arc, width: 44)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(book.title)
                        .font(Theme.title(.headline))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    if isCurrent {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.footnote)
                            .foregroundStyle(Theme.berry)
                            .accessibilityLabel("Current book")
                    }
                }
                ReadingProgressBar(value: book.progress, height: 4)
                Text(readingSummary(book))
                    .font(.caption)
                    .foregroundStyle(Theme.inkSoft)
                    .monospacedDigit()
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }
}

/// The library before the first book.
private struct EmptyShelf: View {
    let add: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            HStack(alignment: .bottom, spacing: -14) {
                BookCover(title: "Persuasion", width: 62).rotationEffect(.degrees(-7))
                BookCover(title: "Emma", width: 74).zIndex(1)
                BookCover(title: "Jane Eyre", width: 62).rotationEffect(.degrees(7))
            }
            .padding(.bottom, 6)
            Text("Your shelf is waiting")
                .font(Theme.title(.title2))
                .foregroundStyle(Theme.ink)
            Text("Add a PDF or EPUB from Files or iCloud Drive, or share one to ArcVoice from another app.")
                .font(.subheadline)
                .foregroundStyle(Theme.inkSoft)
                .multilineTextAlignment(.center)
            Button(action: add) {
                Label("Add a book", systemImage: "plus")
            }
            .buttonStyle(BerryPillStyle())
        }
        .padding(32)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                Text("The voice downloads once, about 70 MB. After that it works offline.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .tint(Theme.berry)
            .card(radius: Theme.controlRadius + 4)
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
            .padding(14)
            .card(radius: Theme.controlRadius + 4)
        case .notLoaded, .ready:
            EmptyView()
        }
    }
}

/// Offers the natural voice on devices that can run it, and follows its
/// download and the speed test that decides whether it is used here.
private struct NaturalVoiceCard: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("rosewaterOfferClosed") private var offerClosed = false
    /// The result is shown once, until she closes it.
    @AppStorage("rosewaterResultSeen") private var resultSeen = false

    var body: some View {
        switch model.naturalVoice {
        case .offered where NaturalVoice.needsUpdate && model.voiceState == .ready:
            card(
                title: "Rosewater has a fix",
                text: "It starts more reliably now. The update is \(NaturalVoice.leftToDownload), and Rosewater is tested again afterwards. Keep ArcVoice open. Until then, Juniper reads."
            ) {
                Button("Update") { Task { await model.getNaturalVoice() } }
                    .buttonStyle(BerryPillStyle())
            }
        case .offered where !offerClosed && model.voiceState == .ready:
            card(
                title: NaturalVoice.engine == .neural ? "Meet Rosewater, a more natural voice" : "A more natural voice is available",
                text: "The most lifelike voice ArcVoice has. It is a \(NaturalVoice.downloadSize) download, best on Wi-Fi with ArcVoice left open, and it is tested on this device before it is used. Juniper and the other voices stay.\(NaturalVoice.engine == .neural ? " Rosewater is a modified version of LFM3-Audio-2B by Liquid AI." : "")"
            ) {
                Button("Download") { Task { await model.getNaturalVoice() } }
                    .buttonStyle(BerryPillStyle())
                Button("Not now") { offerClosed = true }
                    .font(.footnote)
                    .foregroundStyle(Theme.inkSoft)
            }
        case .downloading(let progress):
            card(title: "Downloading \(NaturalVoice.name)", text: "Keep ArcVoice open until it finishes.") {
                ProgressView(value: min(1, max(0, progress)))
                    .tint(Theme.berry)
            }
        case .measuring:
            card(title: "Testing \(NaturalVoice.name) on this device", text: "This can take a couple of minutes the first time. Keep ArcVoice open.") {
                ProgressView()
            }
        case .ready(let speed) where !resultSeen:
            card(
                title: "\(NaturalVoice.nameAtStart) is ready",
                text: NaturalVoice.engine == .neural
                    ? "It makes \(Self.times(speed)) as much speech as it speaks on this device, so it can keep reading with the phone locked. If it ever falls behind, the book carries on in Juniper. After an update, its first start can take a minute. Change voices from the reader's settings."
                    : "It makes \(Self.times(speed)) as much speech as it speaks on this device. It only makes new audio while ArcVoice is open on screen, and saves ahead as it goes. If the saved audio runs out while ArcVoice is off screen, the book carries on in Juniper. Change voices from the reader's settings."
            ) {
                Button("OK") { resultSeen = true }
                    .buttonStyle(BerryPillStyle())
            }
        case .tooSlow(let speed) where !resultSeen:
            card(
                title: "\(NaturalVoice.nameAtStart) is too slow on this device",
                text: "It made only \(Self.times(speed)) as much speech as it speaks here, which is not enough to read without stuttering. ArcVoice stays on the voice you had. You can remove the download from the reader's settings."
            ) {
                Button("OK") { resultSeen = true }
                    .buttonStyle(BerryPillStyle())
            }
        case .failed(let reason):
            card(title: "\(NaturalVoice.nameAtStart) couldn't be set up", text: reason) {
                Button("Try again") { Task { await model.getNaturalVoice() } }
                    .font(.footnote)
            }
        default:
            EmptyView()
        }
    }

    /// "2.4 times".
    private static func times(_ speed: Double) -> String {
        String(format: "%.1f times", speed)
    }

    private func card(title: String, text: String, @ViewBuilder actions: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.ink)
            Text(text)
                .font(.caption)
                .foregroundStyle(Theme.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) { actions() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card(radius: Theme.controlRadius + 4)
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
                HStack(spacing: 12) {
                    BookCover(title: book.title, width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.title)
                            .font(Theme.title(.subheadline))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        Text(playing ? "Reading now" : "Paused")
                            .font(.caption)
                            .foregroundStyle(playing ? Theme.berry : Theme.inkSoft)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            PlayButton(playing: playing, size: 40) {
                Task { await model.togglePlayback() }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, 9)
        .card(radius: Theme.controlRadius + 6)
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
            .card()
        }
    }
}
