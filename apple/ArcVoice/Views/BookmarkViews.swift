import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The open book's bookmarks: each quote with its note and where it is.
/// Tapping one goes there. Swipe, or press and hold, to add a note, copy
/// the quote or delete it.
///
/// It follows the bookmarks, not the player: a list rebuilt for every
/// sentence read closes its swipe actions and menus under her finger (see
/// the note at the top of `ReaderView`).
struct BookmarkList: View {
    @EnvironmentObject private var model: AppModel
    /// Only bookmarks whose quote or note has these words are shown.
    let search: String
    /// Called after jumping to a bookmark.
    let onPick: () -> Void

    @State private var editing: Bookmark?

    /// Deliberately not observed; used for jumping only.
    private var player: ReaderPlayer { model.player }

    private var shown: [Bookmark] {
        let words = search.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty else { return model.bookmarks }
        return model.bookmarks.filter {
            $0.quote.localizedCaseInsensitiveContains(words) || $0.note.localizedCaseInsensitiveContains(words)
        }
    }

    var body: some View {
        if model.bookmarks.isEmpty {
            ContentUnavailableView(
                "No bookmarks yet", systemImage: "bookmark",
                description: Text("Tap the bookmark under the play button to keep the line being read. You can add a note, and share them all when you write your review."))
        } else {
            List {
                ForEach(shown) { bookmark in
                    Button {
                        player.seek(to: bookmark.sentenceIndex)
                        onPick()
                    } label: {
                        row(bookmark)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            model.delete(bookmark)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        Button {
                            editing = bookmark
                        } label: {
                            Label("Edit", systemImage: "square.and.pencil")
                        }
                        .tint(.orange)
                    }
                    .contextMenu {
                        Button {
                            editing = bookmark
                        } label: {
                            Label("Edit quote and note", systemImage: "square.and.pencil")
                        }
                        Button {
                            Clipboard.copy(model.bookmarksText([bookmark]))
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                        Button(role: .destructive) {
                            model.delete(bookmark)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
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
            .sheet(item: $editing) { bookmark in
                BookmarkEditor(bookmark: bookmark)
                    .environmentObject(model)
                    .environmentObject(player)
            }
        }
    }

    private func row(_ bookmark: Bookmark) -> some View {
        let place = model.place(of: bookmark)
        return VStack(alignment: .leading, spacing: 6) {
            Text(bookmark.quote)
                .font(.body)
                .lineLimit(5)
            if !bookmark.note.isEmpty {
                Label(bookmark.note, systemImage: "square.and.pencil")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            Text([place.chapter, "Page \(place.page)"].compactMap { $0 }.joined(separator: " \u{00B7} "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// One bookmark: how much of the passage the quote takes in, and her note.
///
/// By the time she reaches for the phone the reader has often moved on a
/// sentence, and the line worth keeping is rarely exactly one sentence. So
/// the quote is shown in its passage, and tapping the lines around it
/// stretches or shortens it.
///
/// Nothing it shows changes as the book reads on, so it does not observe
/// the player: rebuilt for every sentence, the note's text field and the
/// share button were disturbed while she used them.
struct BookmarkEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Bookmark
    @FocusState private var writingNote: Bool

    /// The open book's sentences and pages, which stay the same while the
    /// editor is open. Deliberately not observed.
    private var player: ReaderPlayer { model.player }

    init(bookmark: Bookmark) {
        _draft = State(initialValue: bookmark)
    }

    /// The quote and two sentences either side of it.
    private var passage: Range<Int> {
        let count = player.sentences.count
        return max(0, draft.sentenceIndex - 2)..<min(count, draft.sentenceIndex + draft.sentenceCount + 2)
    }

    var body: some View {
        NavigationStack {
            ThemedForm {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(passage), id: \.self) { index in
                            Button {
                                withAnimation(.easeInOut(duration: 0.15)) { tapped(index) }
                            } label: {
                                line(index)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Quote")
                } footer: {
                    Text("Tap a line to add it to the quote. Tap the first or last line to take it off.")
                }

                Section("Note") {
                    TextField("Why you kept it", text: $draft.note, axis: .vertical)
                        .lineLimit(2...8)
                        .focused($writingNote)
                }

                Section {
                    Button {
                        save()
                        player.seek(to: draft.sentenceIndex)
                        dismiss()
                    } label: {
                        Label("Read from here", systemImage: "play")
                    }
                    Button {
                        save()
                        Clipboard.copy(text)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    ShareLink(item: text) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    Button(role: .destructive) {
                        model.delete(draft)
                        dismiss()
                    } label: {
                        Label("Delete bookmark", systemImage: "trash")
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(placeTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            // Swiping the sheet away keeps the changes too.
            .onDisappear { save() }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }

    private func line(_ index: Int) -> some View {
        let chosen = draft.sentences.contains(index)
        return HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(chosen ? Color.accentColor : .clear)
                .frame(width: 3)
            Text(player.sentences[index])
                .font(.body)
                .foregroundStyle(chosen ? .primary : .tertiary)
                .multilineTextAlignment(.leading)
                // A form would cut each sentence off at one line.
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// A line outside the quote stretches the quote to it. The quote's first
    /// or last line comes off, down to one line.
    private func tapped(_ index: Int) {
        let quote = draft.sentences
        if index < quote.lowerBound {
            guard quote.upperBound - index <= Bookmark.longestQuote else { return }
            draft.sentenceCount = quote.upperBound - index
            draft.sentenceIndex = index
        } else if index >= quote.upperBound {
            guard index + 1 - quote.lowerBound <= Bookmark.longestQuote else { return }
            draft.sentenceCount = index + 1 - quote.lowerBound
        } else if quote.count > 1, index == quote.lowerBound {
            draft.sentenceIndex += 1
            draft.sentenceCount -= 1
        } else if quote.count > 1, index == quote.upperBound - 1 {
            draft.sentenceCount -= 1
        }
    }

    private var placeTitle: String {
        "Page \(player.pagination.page(of: draft.sentenceIndex))"
    }

    /// The bookmark as it will be shared, with the quote as it is now.
    private var text: String {
        var current = draft
        current.quote = Bookmark.quote(draft.sentences, in: player.sentences)
        let place = model.place(of: current)
        return current.text(chapter: place.chapter, page: place.page)
    }

    private func save() {
        draft.note = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        model.update(draft)
    }
}

enum Clipboard {
    static func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
