import SwiftUI

/// "Add from a link": paste the link to a book's page (Goodreads, Amazon,
/// an author's site, an ARC sign-up form, an Instagram post), see what the
/// page says, correct it, then add it. Only that one page and its cover
/// picture are asked for, and nothing is added until she taps Add.
struct AddFromLinkView: View {
    @EnvironmentObject private var tracker: TrackerStore
    @Environment(\.dismiss) private var dismiss

    /// Called with the entry added or filled in, to open it.
    let onAdded: (UUID) -> Void

    private enum Step {
        case waiting, looking, done
    }

    @State private var text: String
    @State private var step = Step.waiting
    @State private var lookup: Task<Void, Never>?
    /// What the text field said when it was looked up.
    @State private var lookedUp = ""
    @State private var found: LinkLookup.Result?
    @State private var cover: PreviewPicture?
    /// Set when what she pasted has no link in it.
    @State private var notALink = false

    @State private var title = ""
    @State private var author = ""
    @State private var useCover = true
    @State private var useRelease = true
    @State private var useHashtags = true
    @State private var useDescription = true
    @State private var useSeries = true
    /// With an ARC of the same title already here: fill that one in rather
    /// than add a second.
    @State private var fillIn = true
    /// Set once Add is tapped, so the closing sheet does not turn to
    /// "already in your ARCs" for the ARC it just added.
    @State private var added = false
    @FocusState private var focused: Field?

    private enum Field { case link, title }

    init(initialLink: String = "", onAdded: @escaping (UUID) -> Void) {
        _text = State(initialValue: initialLink)
        self.onAdded = onAdded
    }

    var body: some View {
        NavigationStack {
            ThemedForm {
                linkSection
                if step == .done, let found {
                    if nothingFound(found) {
                        nothingSection(found)
                    } else if let problem = found.problem {
                        Section {
                            Label(problem, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.secondary)
                        }
                    }
                    bookSection(found)
                    // Next to the title it is about, where it can't be missed.
                    alreadyHereSection
                    alsoFoundSection(found)
                }
            }
            .formStyle(.grouped)
            // Starting to scroll puts the keyboard away; the form gives no other
            // way. (A Done bar above the keys was tried: with it the form stopped
            // scrolling long fields clear of the keyboard.)
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("Add from a link")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        lookup?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { add() }
                        .disabled(step != .done || trimmedTitle.isEmpty || added)
                }
            }
            .task {
                // Opened with a link already (`-ArcsLink` while testing).
                if step == .waiting, !text.isEmpty { lookUp() }
            }
            .onDisappear { lookup?.cancel() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 560)
        #endif
    }

    // MARK: - Sections

    private var linkSection: some View {
        Section {
            if text.isEmpty, step == .waiting {
                Text("Copy the link to the book's page: Goodreads, Amazon, the author's site, an ARC sign-up form or an Instagram post. Then paste it here. You'll see what was found before anything is added.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if text.isEmpty {
                PasteButton(payloadType: String.self) { strings in
                    text = strings.joined(separator: " ")
                    lookUp()
                }
            }
            TextField("Or paste or type the link", text: $text)
                .font(.callout)
                .focused($focused, equals: .link)
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .submitLabel(.search)
                .onSubmit { lookUp() }
                .onChange(of: text) { _, _ in notALink = false }
            if notALink {
                Text("There's no link in that. Copy the link from the page's share button and paste it again.")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            if step == .looking {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Looking at the page")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { stop() }
                        .buttonStyle(.borderless)
                }
            } else if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text != lookedUp || step == .waiting {
                Button {
                    lookUp()
                } label: {
                    Label(step == .done ? "Look up again" : "Look up", systemImage: "magnifyingglass")
                }
            }
        } header: {
            Text("Link")
        }
    }

    /// The page gave nothing: say so plainly, keep the link, let her type.
    private func nothingSection(_ found: LinkLookup.Result) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label(found.problem ?? "This page didn't share any details", systemImage: "eye.slash")
                    .font(.subheadline.weight(.semibold))
                Text(nothingExplanation(found))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
    }

    private func nothingExplanation(_ found: LinkLookup.Result) -> String {
        let site = found.label
        let signedIn = ["Instagram", "Facebook", "TikTok", "Threads", "X"].contains(site)
            ? "\(site) only shows its pages to people who are signed in. " : ""
        return signedIn + "The link is still saved with the ARC. Type the title below."
    }

    private func bookSection(_ found: LinkLookup.Result) -> some View {
        Section {
            HStack(alignment: .top, spacing: 14) {
                coverView
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Title", text: $title, axis: .vertical)
                        .font(.title3.weight(.semibold))
                        .focused($focused, equals: .title)
                    TextField("Author", text: $author)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Book")
        } footer: {
            Text("Saved with the link as “\(found.label)”. Change anything that isn't right.")
        }
    }

    @ViewBuilder
    private var coverView: some View {
        if let cover, useCover {
            Image(decorative: cover.image, scale: 1)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 64, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 6.4))
                .accessibilityHidden(true)
        } else {
            CoverThumb(entry: ArcEntry(title: title), width: 64)
        }
    }

    /// Everything else found, each with a switch to leave it out.
    @ViewBuilder
    private func alsoFoundSection(_ found: LinkLookup.Result) -> some View {
        let details = found.details
        if cover != nil || !details.release.isEmpty || !details.hashtags.isEmpty
            || !details.description.isEmpty || !details.series.isEmpty {
            Section {
                if cover != nil {
                    Toggle("Use the picture as the cover", isOn: $useCover.animation())
                }
                if let release = details.release.display {
                    Toggle(isOn: $useRelease) {
                        FoundRow(title: "Release date", value: release, lines: 1)
                    }
                }
                if !details.series.isEmpty {
                    Toggle(isOn: $useSeries) {
                        FoundRow(title: "Series, in the notes", value: details.series, lines: 1)
                    }
                }
                if !details.hashtags.isEmpty {
                    Toggle(isOn: $useHashtags) {
                        FoundRow(title: "Hashtags", value: details.hashtags.joined(separator: " "), lines: 3)
                    }
                }
                if !details.description.isEmpty {
                    Toggle(isOn: $useDescription) {
                        FoundRow(title: "Description, in the notes", value: details.description, lines: 4)
                    }
                }
            } header: {
                Text("Also found")
            } footer: {
                Text("Turn off anything you don't want added.")
            }
        }
    }

    /// The ARC with the same title, if there is one.
    private var existing: ArcEntry? {
        let key = ArcEntry.matchKey(trimmedTitle)
        guard !key.isEmpty, !added else { return nil }
        return tracker.data.entries.first { ArcEntry.matchKey($0.title) == key }
    }

    @ViewBuilder
    private var alreadyHereSection: some View {
        if let existing {
            Section {
                Toggle(isOn: $fillIn) {
                    FoundRow(title: "Fill in the one already here", value: fillInSummary(existing), lines: 3)
                }
            } header: {
                Text("“\(existing.title)” is already in your ARCs")
            }
        }
    }

    private func fillInSummary(_ existing: ArcEntry) -> String {
        guard fillIn else { return "A second ARC with the same title is added." }
        var changes = NoteImport.merge(book(), into: existing).changes
        if willAddCover(to: existing) { changes.insert("cover", at: 0) }
        guard !changes.isEmpty else { return "It already has everything found here." }
        return "Adds its \(ListFormatter.localizedString(byJoining: changes)). Nothing you wrote is changed."
    }

    // MARK: - Looking up

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func nothingFound(_ found: LinkLookup.Result) -> Bool {
        found.details.title.isEmpty && found.details.description.isEmpty && cover == nil
    }

    private func lookUp() {
        guard let link = LinkLookup.link(in: text) else {
            notALink = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return
        }
        lookup?.cancel()
        lookedUp = text
        notALink = false
        focused = nil
        step = .looking
        lookup = Task {
            guard let result = try? await LinkLookup.lookUp(link), !Task.isCancelled else { return }
            let picture = await Task.detached(priority: .userInitiated) {
                result.picture.flatMap { TrackerPictures.preview($0, size: 400) }.map(PreviewPicture.init)
            }.value
            guard !Task.isCancelled else { return }
            show(result, picture: picture)
        }
    }

    /// Stops looking: the link is kept, and she can type the rest.
    private func stop() {
        lookup?.cancel()
        lookup = nil
        guard let link = LinkLookup.link(in: lookedUp) else {
            step = .waiting
            return
        }
        var result = LinkLookup.Result(link: link, page: link)
        result.problem = "Stopped looking"
        show(result, picture: nil)
    }

    private func show(_ result: LinkLookup.Result, picture: PreviewPicture?) {
        withAnimation(.easeOut(duration: 0.2)) {
            found = result
            cover = picture
            // A title she typed is kept when the page has none.
            if !result.details.title.isEmpty { title = result.details.title }
            if !result.details.author.isEmpty { author = result.details.author }
            useCover = true
            useRelease = true
            useHashtags = true
            useDescription = true
            useSeries = true
            fillIn = true
            step = .done
        }
        lookup = nil
        if result.details.title.isEmpty, trimmedTitle.isEmpty { focused = .title }
    }

    // MARK: - Adding

    /// The ARC as it will be added, from what is on the screen.
    private func book() -> ArcEntry {
        var book = ArcEntry(title: trimmedTitle, author: author.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let found else { return book }
        let details = found.details
        book.links = [ArcLink(label: found.label, url: found.link.absoluteString)]
        if useRelease { book.release = details.release }
        if useHashtags { book.hashtags = details.hashtags }
        var notes: [String] = []
        if useSeries, !details.series.isEmpty { notes.append("Series: \(details.series)") }
        if useDescription, !details.description.isEmpty { notes.append(details.description) }
        book.notes = notes.joined(separator: "\n\n")
        return book
    }

    /// A cover is only ever added to an ARC without pictures, never over one.
    private func willAddCover(to existing: ArcEntry?) -> Bool {
        guard useCover, found?.picture != nil else { return false }
        guard fillIn, let existing else { return true }
        return existing.pictures.isEmpty
    }

    private func add() {
        let target = fillIn ? existing : nil
        let addCover = willAddCover(to: target)
        let book = book()
        added = true
        let id = tracker.addFromLink(book, fillingIn: target?.id)
        if addCover, let picture = found?.picture {
            // Stored after the sheet closes; the entry shows it when ready.
            let tracker = tracker
            Task { _ = await tracker.addPicture(picture, to: id, asCover: true) }
        }
        dismiss()
        onAdded(id)
    }
}

/// One thing found, with its value under it.
private struct FoundRow: View {
    let title: String
    let value: String
    let lines: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(lines)
        }
    }
}

/// A decoded picture is never changed after it is made, so handing it
/// across threads is safe.
private struct PreviewPicture: @unchecked Sendable {
    let image: CGImage
}
