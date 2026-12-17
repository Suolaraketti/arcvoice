import Combine
import SwiftUI

/// The book's contents, opened from the reader: its chapters, and the
/// bookmarks she has made. Both jump to a place in the book, so they share
/// one sheet and one search field.
///
/// Like the reader (see the note at the top of `ReaderView`), nothing here
/// observes the player, which changes for every sentence read: the sheet,
/// its search field and the tab picker would be rebuilt each time. The
/// sheet itself observes nothing; each part follows only what it shows.
struct ContentsSheet: View {

    enum Tab: String, CaseIterable, Identifiable {
        case chapters = "Chapters"
        case bookmarks = "Bookmarks"

        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @State var tab: Tab
    @State private var search = ""

    var body: some View {
        NavigationStack {
            Group {
                switch tab {
                case .chapters: ChapterList(search: search) { dismiss() }
                case .bookmarks: BookmarkList(search: search) { dismiss() }
                }
            }
            .searchable(text: $search, prompt: tab == .chapters ? "Find a chapter" : "Find a bookmark")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Show", selection: $tab) {
                        ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 240)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                if tab == .bookmarks {
                    ToolbarItem(placement: .cancellationAction) {
                        ShareAllBookmarks()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }
}

/// Every quote and note at once, for writing the review. Its own view, so
/// only it follows the bookmarks.
private struct ShareAllBookmarks: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if !model.bookmarks.isEmpty {
            ShareLink(item: model.bookmarksText()) {
                Label("Share all bookmarks", systemImage: "square.and.arrow.up")
            }
        }
    }
}

/// Every chapter of the open book with the page it starts on. The one being
/// read is marked, and tapping one jumps to its start.
///
/// The chapters and their pages stay the same while the book is open, so
/// they are read from the player without observing it. Which chapter is
/// being read is followed on its own and changes the list only when the
/// reading moves into the next chapter, and then only the two rows
/// concerned; the progress bar in the current row follows the sentences by
/// itself.
struct ChapterList: View {
    @EnvironmentObject private var model: AppModel
    /// Only chapters whose title has these words are shown ("27", "epilogue").
    let search: String
    /// Called after jumping to a chapter.
    let onPick: () -> Void

    /// Position in the chapters of the one being read.
    @State private var current: Int?

    /// Deliberately not observed (see above).
    private var player: ReaderPlayer { model.player }

    private var shown: [(index: Int, chapter: Chapter)] {
        let all = player.chapters.enumerated().map { (index: $0.offset, chapter: $0.element) }
        let words = search.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty else { return all }
        return all.filter { $0.chapter.title.localizedCaseInsensitiveContains(words) }
    }

    var body: some View {
        if player.chapters.isEmpty {
            ContentUnavailableView(
                "No chapters", systemImage: "list.bullet",
                description: Text("This book's file doesn't mark where its chapters begin. Tap the page number under the slider to go to any page."))
        } else {
            let chapters = player.chapters
            ScrollViewReader { proxy in
                List {
                    ForEach(shown, id: \.index) { item in
                        Button {
                            player.play(chapter: item.chapter)
                            onPick()
                        } label: {
                            ChapterRow(
                                title: item.chapter.title,
                                page: player.pagination.page(of: item.chapter.start),
                                isCurrent: item.index == current,
                                isPast: item.index < (current ?? 0),
                                start: item.chapter.start,
                                end: item.index + 1 < chapters.count ? chapters[item.index + 1].start : player.sentences.count,
                                player: player
                            )
                            .equatable()
                        }
                        .buttonStyle(.plain)
                        .id(item.index)
                    }
                }
                .listStyle(.plain)
                .onPaper()
                // A search with no match would otherwise leave a blank sheet.
                .overlay {
                    if shown.isEmpty {
                        ContentUnavailableView.search(text: search)
                    }
                }
                .onAppear {
                    if let current = player.currentChapterIndex {
                        proxy.scrollTo(current, anchor: .center)
                    }
                }
            }
            .onReceive(player.$currentIndex.map { Chapter.index(containing: $0, in: chapters) }.removeDuplicates()) {
                current = $0
            }
        }
    }
}

/// One chapter. Rebuilt only when what it shows changes: it becomes or
/// stops being the one read, or the search shows it again.
private struct ChapterRow: View, Equatable {
    let title: String
    let page: Int
    let isCurrent: Bool
    let isPast: Bool
    let start: Int
    let end: Int
    /// For the progress bar. Not compared: it is always the same player.
    let player: ReaderPlayer

    static func == (a: ChapterRow, b: ChapterRow) -> Bool {
        a.title == b.title && a.page == b.page && a.isCurrent == b.isCurrent && a.isPast == b.isPast
            && a.start == b.start && a.end == b.end
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(isCurrent ? .body.weight(.semibold) : .body)
                    .foregroundStyle(isPast ? .secondary : .primary)
                    .lineLimit(2)
                if isCurrent {
                    ChapterProgress(start: start, end: end, player: player)
                }
            }
            Spacer(minLength: 8)
            if isCurrent {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.footnote)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel("Reading now")
            }
            Text("\(page)")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("Page \(page)")
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// How far into the chapter the reading is: the only part of the list that
/// follows every sentence, and it redraws only itself.
private struct ChapterProgress: View {
    let start: Int
    let end: Int
    let player: ReaderPlayer

    @State private var fraction: Double

    init(start: Int, end: Int, player: ReaderPlayer) {
        self.start = start
        self.end = end
        self.player = player
        _fraction = State(initialValue: Self.fraction(of: player.currentIndex, from: start, to: end))
    }

    var body: some View {
        ProgressView(value: fraction)
            .tint(.accentColor)
            .onReceive(player.$currentIndex.map { Self.fraction(of: $0, from: start, to: end) }.removeDuplicates()) {
                fraction = $0
            }
    }

    /// Rounded to a hundredth: finer than that does not show.
    private static func fraction(of index: Int, from start: Int, to end: Int) -> Double {
        let read = Double(index - start) / Double(max(1, end - start))
        return (min(1, max(0, read)) * 100).rounded() / 100
    }
}
