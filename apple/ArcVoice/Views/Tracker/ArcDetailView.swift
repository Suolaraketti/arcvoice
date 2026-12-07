import PhotosUI
import SwiftUI

/// One ARC, all of it editable in place: status, dates, the book in the
/// library, promo steps, what to post, the review, pictures and links.
struct ArcDetailView: View {
    @EnvironmentObject private var tracker: TrackerStore
    let entryID: UUID

    var body: some View {
        if let entry = tracker.binding(for: entryID) {
            ArcEditor(entry: entry)
        } else {
            ContentUnavailableView("This ARC was deleted", systemImage: "trash")
        }
    }
}

private struct ArcEditor: View {
    @EnvironmentObject private var tracker: TrackerStore
    @Environment(\.dismiss) private var dismiss
    @Binding var entry: ArcEntry

    @State private var tropesText = ""
    @State private var hashtagsText = ""
    @State private var copied: String?
    @State private var confirmingDelete = false
    @FocusState private var editingTitle: Bool

    var body: some View {
        Form {
            header
            ReadingSection(entry: $entry, copied: $copied)
            TeamsAndPostsSection(entry: entry)
            datesSection
            promoSection
            postingSection
            ReviewSection(entry: $entry, copied: $copied)
            PicturesSection(entry: $entry)
            LinksSection(title: "Links", links: $entry.links) {
                CoverFromLinkButton(entry: $entry)
            }
            notesSection
            Section {
                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("Delete this ARC", systemImage: "trash")
                        .foregroundStyle(.red)
                }
                // On the button, so the question appears beside it.
                .confirmationDialog("Delete “\(entry.title.isEmpty ? "this ARC" : entry.title)”?",
                                    isPresented: $confirmingDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        let id = entry.id
                        dismiss()
                        tracker.delete(id)
                    }
                } message: {
                    Text("Its notes, review draft and pictures are deleted too. The book in your library stays.")
                }
            }
        }
        .formStyle(.grouped)
        // Starting to scroll puts the keyboard away; the form gives no other
        // way. (A Done bar above the keys was tried: with it the form stopped
        // scrolling long fields clear of the keyboard.)
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle(entry.title.isEmpty ? "New ARC" : entry.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ShareLink(item: entry.caption) {
                    Label("Share caption", systemImage: "square.and.arrow.up")
                }
            }
        }
        .copiedNote($copied)
        .onAppear {
            tropesText = entry.tropes.joined(separator: "\n")
            hashtagsText = entry.hashtagLine
            if entry.title.isEmpty { editingTitle = true }
        }
        .onDisappear {
            // A new ARC left without a word in it was not meant.
            // The author alone does not count: "Add an ARC by…" on a team's
            // page fills it in.
            let untouched = entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && entry.pictures.isEmpty && entry.notes.isEmpty
                && entry.reviewDraft.isEmpty && entry.tropes.isEmpty && entry.release.isEmpty
                && entry.linkedBookID == nil && entry.links.isEmpty && entry.reviewBy == nil
            if untouched { tracker.delete(entry.id) }
        }
    }

    // MARK: - Sections

    private var header: some View {
        Section {
            HStack(alignment: .top, spacing: 14) {
                CoverThumb(entry: entry, width: 64)
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Title", text: $entry.title, axis: .vertical)
                        .font(.title3.weight(.semibold))
                        .focused($editingTitle)
                    TextField("Author", text: $entry.author)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
            Picker("Status", selection: $entry.stage.animation()) {
                ForEach(ArcStage.allCases) { stage in
                    Text(stage.shortLabel).tag(stage)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if let due = entry.nextDue() {
                Label(DueText.phrase(for: due, entry: entry), systemImage: "clock")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(DueText.urgency(for: due) == .secondary ? Color.primary : DueText.urgency(for: due))
            }
        }
    }

    private var datesSection: some View {
        Section("Dates") {
            ReleaseDateRow(release: $entry.release)
            if let reviewBy = entry.reviewBy {
                HStack {
                    DatePicker("Review by", selection: Binding(
                        get: { reviewBy },
                        set: { entry.reviewBy = Calendar.current.startOfDay(for: $0) }),
                        displayedComponents: .date)
                    Button {
                        entry.reviewBy = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("No review-by date")
                }
            } else {
                Button {
                    let twoWeeks = Calendar.current.date(byAdding: .day, value: 14, to: Date()) ?? Date()
                    entry.reviewBy = Calendar.current.startOfDay(for: entry.release.date ?? twoWeeks)
                } label: {
                    Label("Add a review-by date", systemImage: "calendar.badge.plus")
                }
            }
        }
    }

    private var promoSection: some View {
        Section {
            ForEach($entry.promo) { $task in
                PromoRow(task: $task) {
                    entry.promo.removeAll { $0.id == task.id }
                }
            }
            .onDelete { entry.promo.remove(atOffsets: $0) }
            .onMove { entry.promo.move(fromOffsets: $0, toOffset: $1) }
            Button {
                entry.promo.append(PromoTask(title: ""))
            } label: {
                Label("Add a step", systemImage: "plus")
            }
        } header: {
            HStack {
                Text("Promo")
                Spacer()
                if !entry.promo.isEmpty {
                    Text("\(entry.promo.count - entry.openPromoCount) of \(entry.promo.count) done")
                }
            }
        }
    }

    private var postingSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Tropes, one per line")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("🔥 Slow burn", text: $tropesText, axis: .vertical)
                    .lineLimit(3...20)
                    .onChange(of: tropesText) { _, text in
                        entry.tropes = text.split(separator: "\n")
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                    }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Hashtags")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HashtagField(text: $hashtagsText)
                    .onChange(of: hashtagsText) { _, text in
                        entry.hashtags = ArcEntry.hashtags(in: text)
                    }
            }
            Button {
                Clipboard.copy(entry.hashtagLine)
                copied = "Hashtags copied"
            } label: {
                Label("Copy hashtags", systemImage: "number")
            }
            .disabled(entry.hashtags.isEmpty)
            Button {
                Clipboard.copy(entry.caption)
                copied = "Caption copied"
            } label: {
                Label("Copy caption", systemImage: "text.quote")
            }
            ShareLink(item: entry.caption) {
                Label("Share caption", systemImage: "square.and.arrow.up")
            }
        } header: {
            Text("For posting")
        } footer: {
            Text("The caption is the title, release date, author, cover artist, tropes and hashtags, laid out like your notes.")
        }
    }

    private var notesSection: some View {
        Section("Notes") {
            TextField("Cover artist", text: $entry.coverArtist)
            TextField("Anything to remember", text: $entry.notes, axis: .vertical)
                .lineLimit(3...12)
        }
    }
}

/// The release date: a day when it is known, her words ("TBD", "Summer of
/// 2027") when it is not.
private struct ReleaseDateRow: View {
    @Binding var release: LooseDate

    var body: some View {
        if let date = release.date {
            HStack {
                DatePicker("Releases", selection: Binding(
                    get: { date },
                    set: { release = LooseDate(date: Calendar.current.startOfDay(for: $0), text: "") }),
                    displayedComponents: .date)
                Menu {
                    Button("Not a set day yet") {
                        release = LooseDate(date: nil, text: release.text.isEmpty ? "TBD" : release.text)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Release date options")
            }
        } else {
            HStack {
                Text("Releases")
                TextField("TBD, Summer 2027", text: $release.text)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(.secondary)
                Button {
                    let start = LooseDate.approximateDay(in: release.text) ?? Date()
                    release = LooseDate(date: Calendar.current.startOfDay(for: start), text: "")
                } label: {
                    Image(systemName: "calendar")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Pick a day")
            }
        }
    }
}

/// One promo step: done or not, what it is, and its day if it has one.
private struct PromoRow: View {
    @Binding var task: PromoTask
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { task.done.toggle() }
            } label: {
                Image(systemName: task.done ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(task.done ? Color.green : Color.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(task.done ? "Done" : "Not done")
            VStack(alignment: .leading, spacing: 2) {
                TextField("What to do", text: $task.title)
                    .foregroundStyle(task.done ? .secondary : .primary)
                if let date = task.date {
                    DatePicker("Planned for", selection: Binding(
                        get: { date },
                        set: { task.date = Calendar.current.startOfDay(for: $0) }),
                        displayedComponents: .date)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Menu {
                if task.date == nil {
                    Button {
                        task.date = Calendar.current.startOfDay(for: Date())
                    } label: {
                        Label("Plan it for a day", systemImage: "calendar.badge.plus")
                    }
                } else {
                    Button {
                        task.date = nil
                    } label: {
                        Label("No set day", systemImage: "calendar.badge.minus")
                    }
                }
                Button(role: .destructive, action: onDelete) {
                    Label("Delete step", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Step options")
        }
    }
}

/// The book in the reading library this ARC is: read it from here, or
/// link it.
private struct ReadingSection: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.showLibrary) private var showLibrary
    @EnvironmentObject private var library: LibraryStore
    @Binding var entry: ArcEntry
    @Binding var copied: String?

    var body: some View {
        Section("In your library") {
            if let id = entry.linkedBookID, let book = library.books.first(where: { $0.id == id }) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(book.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        ProgressView(value: book.progress)
                        Text("\(Int((book.progress * 100).rounded()))% read")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        model.open(book)
                        showLibrary()
                    } label: {
                        Label("Read", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.vertical, 2)
                bookPicker(label: "Link a different book")
                Button("Unlink the book", role: .destructive) {
                    entry.linkedBookID = nil
                }
            } else if library.books.isEmpty {
                Text("Add the ARC's file in Library to listen to it, then link it here.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                if let suggestion = TrackerStore.suggestedBook(for: entry, in: library.books) {
                    Button {
                        entry.linkedBookID = suggestion.id
                    } label: {
                        Label("Link “\(suggestion.title)”", systemImage: "link")
                    }
                }
                bookPicker(label: "Choose a book from your library")
            }
        }
    }

    private func bookPicker(label: String) -> some View {
        Menu {
            ForEach(library.sortedBooks) { book in
                Button(book.title) { entry.linkedBookID = book.id }
            }
        } label: {
            Label(label, systemImage: "books.vertical")
        }
    }
}

/// The author's street team and the posts planned for this book, each a
/// tap away. Found by the author's name; nothing has to be linked by hand.
private struct TeamsAndPostsSection: View {
    @EnvironmentObject private var tracker: TrackerStore
    @Environment(\.pushTracker) private var push
    let entry: ArcEntry

    var body: some View {
        let teams = tracker.data.teams(for: entry)
        let posts = tracker.data.posts(for: entry)
        let author = entry.author.trimmingCharacters(in: .whitespaces)
        if !teams.isEmpty || !posts.isEmpty || !author.isEmpty {
            Section {
                ForEach(teams) { team in
                    TrackerLinkRow(destination: .team(team.id)) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(team.name.isEmpty ? "Street team" : team.name)
                                Text("Street team")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "person.3")
                        }
                    }
                }
                ForEach(posts, id: \.post.id) { item in
                    TrackerLinkRow(destination: .program(item.program.id)) {
                        PlannedPostLine(program: item.program, post: item.post)
                    }
                }
                if teams.isEmpty, !author.isEmpty {
                    Button {
                        let team = StreetTeam(name: "\(author)\u{2019}s street team", author: author)
                        tracker.data.teams.append(team)
                        push(.team(team.id))
                    } label: {
                        Label("Add \(author)\u{2019}s street team", systemImage: "person.3")
                    }
                }
            } header: {
                Text(posts.isEmpty ? "Street team" : "Street team and posts")
            } footer: {
                if !posts.isEmpty {
                    Text("Posts in your influencer programs that name \(author.isEmpty ? "this book" : author) show here.")
                }
            }
        }
    }
}

/// A post planned in a program, on the ARC's page: what, when, and where.
private struct PlannedPostLine: View {
    let program: InfluencerProgram
    let post: ScheduledPost

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(post.label.isEmpty ? "Post" : post.label), \(day)")
                    .foregroundStyle(post.done ? .secondary : .primary)
                Text(post.done ? "Posted \u{00B7} \(programName)" : programName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: post.done ? "checkmark.circle.fill" : "calendar")
                .foregroundStyle(post.done ? Color.green : Color.accentColor)
        }
    }

    private var programName: String {
        program.name.isEmpty ? "Influencer program" : program.name
    }

    /// "Dec 14", with the year when it is not this one.
    private var day: String {
        Calendar.current.isDate(post.date, equalTo: Date(), toGranularity: .year)
            ? post.date.formatted(.dateTime.month(.abbreviated).day())
            : post.date.formatted(.dateTime.month(.abbreviated).day().year())
    }
}

/// The review draft, with the linked book's bookmarked quotes a tap away.
private struct ReviewSection: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @Binding var entry: ArcEntry

    /// Which book is open, read when the quotes are fetched. Not observed:
    /// the player changes for every sentence read, which would rebuild the
    /// review's text field as she types (see the note in `ReaderView`).
    private var player: ReaderPlayer { model.player }
    @Binding var copied: String?

    @State private var bookmarks: [Bookmark] = []

    private var linkedBook: Book? {
        entry.linkedBookID.flatMap { id in library.books.first { $0.id == id } }
    }

    var body: some View {
        Section("Review") {
            TextField("Your review", text: $entry.reviewDraft, axis: .vertical)
                .lineLimit(5...30)
            if !bookmarks.isEmpty {
                Button {
                    addQuotes()
                } label: {
                    Label(bookmarks.count == 1 ? "Add your bookmarked quote" : "Add your \(bookmarks.count) bookmarked quotes",
                          systemImage: "bookmark")
                }
            }
            Button {
                Clipboard.copy(entry.reviewDraft)
                copied = "Review copied"
            } label: {
                Label("Copy review", systemImage: "doc.on.doc")
            }
            .disabled(entry.reviewDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        // Read once when the screen opens or the link changes: a small file.
        .task(id: entry.linkedBookID) {
            guard let book = linkedBook else {
                bookmarks = []
                return
            }
            bookmarks = player.book?.id == book.id ? model.bookmarks : library.bookmarks(for: book)
        }
    }

    private func addQuotes() {
        let quotes: String
        if let book = linkedBook, player.book?.id == book.id {
            // The open book knows chapters and pages.
            quotes = model.bookmarksText(bookmarks)
        } else {
            quotes = bookmarks.map { mark in
                let opensWithQuote = mark.quote.hasPrefix("\u{201C}") || mark.quote.hasPrefix("\"")
                var lines = [opensWithQuote ? mark.quote : "\u{201C}\(mark.quote)\u{201D}"]
                let note = mark.note.trimmingCharacters(in: .whitespacesAndNewlines)
                if !note.isEmpty { lines.append("Note: \(note)") }
                return lines.joined(separator: "\n")
            }.joined(separator: "\n\n")
        }
        let draft = entry.reviewDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.reviewDraft = draft.isEmpty ? quotes : draft + "\n\n" + quotes
        copied = "Quotes added"
    }
}

/// The cover and other pictures: added from Photos, kept as downsized
/// copies in the app.
private struct PicturesSection: View {
    @EnvironmentObject private var tracker: TrackerStore
    @Binding var entry: ArcEntry

    @State private var picked: [PhotosPickerItem] = []
    @State private var adding = false
    @State private var failed = false
    @State private var viewing: ArcPicture?

    var body: some View {
        Section {
            if !entry.pictures.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10)], spacing: 10) {
                    ForEach(entry.pictures) { picture in
                        Button {
                            viewing = picture
                        } label: {
                            StoredPicture(url: tracker.thumbnailURL(picture.id))
                                .frame(height: 112)
                                .frame(maxWidth: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .topLeading) {
                                    if entry.cover?.id == picture.id {
                                        Text("Cover")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(.regularMaterial, in: Capsule())
                                            .padding(5)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            }
            PhotosPicker(selection: $picked, maxSelectionCount: 10, matching: .images) {
                if adding {
                    HStack {
                        ProgressView()
                        Text("Adding pictures")
                    }
                } else {
                    Label(entry.pictures.isEmpty ? "Add the cover or other pictures" : "Add pictures",
                          systemImage: "photo.badge.plus")
                }
            }
            .disabled(adding)
        } header: {
            Text("Pictures")
        } footer: {
            if failed {
                Text("A picture could not be added. Try another, or save it to Photos first.")
                    .foregroundStyle(.red)
            } else if entry.pictures.count > 1 {
                Text("Tap a picture to save it, share it or make it the cover.")
            }
        }
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            add(items)
        }
        .sheet(item: $viewing) { picture in
            PictureViewer(entry: $entry, picture: picture)
        }
    }

    private func add(_ items: [PhotosPickerItem]) {
        adding = true
        failed = false
        let id = entry.id
        Task {
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self),
                   await tracker.addPicture(data, to: id) {
                    continue
                }
                failed = true
            }
            picked = []
            adding = false
        }
    }
}

/// For an ARC with no pictures yet: the picture on one of its linked pages
/// (a Goodreads or Amazon cover, usually) as its cover, in one tap.
private struct CoverFromLinkButton: View {
    @EnvironmentObject private var tracker: TrackerStore
    @Binding var entry: ArcEntry

    @State private var working: Task<Void, Never>?
    @State private var problem: String?

    /// Links to web pages, the ones that can have a picture.
    private var pages: [(link: ArcLink, url: URL)] {
        entry.links.compactMap { link in
            guard let url = link.openable, url.scheme == "https" || url.scheme == "http" else { return nil }
            return (link, url)
        }
    }

    var body: some View {
        if entry.pictures.isEmpty, !pages.isEmpty {
            // One row that stays while its contents change. As a Group, the
            // button leaving for the progress line counted as disappearing
            // and stopped the lookup it had just started.
            VStack(alignment: .leading, spacing: 8) {
                if working != nil {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Getting the picture")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Stop") { stop() }
                            .buttonStyle(.borderless)
                    }
                } else if pages.count == 1 {
                    Button {
                        use(pages[0].url)
                    } label: {
                        Label("Use this page's picture as the cover", systemImage: "photo")
                    }
                } else {
                    Menu {
                        ForEach(pages, id: \.link.id) { page in
                            Button(page.link.label.isEmpty ? ArcLink.label(for: page.link.url) : page.link.label) {
                                use(page.url)
                            }
                        }
                    } label: {
                        Label("Use a page's picture as the cover", systemImage: "photo")
                    }
                }
                if let problem {
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .onChange(of: entry.links) { _, _ in problem = nil }
            .onDisappear { stop() }
        }
    }

    private func use(_ url: URL) {
        problem = nil
        let id = entry.id
        working = Task {
            defer { if !Task.isCancelled { working = nil } }
            // Throws only when stopped.
            guard let found = try? await LinkLookup.picture(forPageAt: url), !Task.isCancelled else { return }
            if let picture = found.picture, await tracker.addPicture(picture, to: id, asCover: true) { return }
            problem = found.problem ?? "That picture couldn't be used."
        }
    }

    private func stop() {
        working?.cancel()
        working = nil
    }
}

/// One picture, large, with what can be done with it.
private struct PictureViewer: View {
    @EnvironmentObject private var tracker: TrackerStore
    @Environment(\.dismiss) private var dismiss
    @Binding var entry: ArcEntry
    let picture: ArcPicture

    var body: some View {
        NavigationStack {
            StoredPicture(url: tracker.pictureURL(picture.id), contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
                .navigationTitle(entry.cover?.id == picture.id ? "Cover" : "Picture")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        ShareLink(item: tracker.pictureURL(picture.id)) {
                            Label("Save or share", systemImage: "square.and.arrow.up")
                        }
                        Menu {
                            if entry.cover?.id != picture.id {
                                Button {
                                    entry.coverPictureID = picture.id
                                } label: {
                                    Label("Use as cover", systemImage: "book.closed")
                                }
                            }
                            Button(role: .destructive) {
                                let id = picture.id
                                dismiss()
                                tracker.removePicture(id, from: entry.id)
                            } label: {
                                Label("Delete picture", systemImage: "trash")
                            }
                        } label: {
                            Label("More", systemImage: "ellipsis.circle")
                        }
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }
}
