import SwiftUI

/// "Add from your notes": paste the ARC list kept in Notes, see what was
/// found, then add it. Nothing changes until she taps Add, and importing
/// the same list again only fills in what is new.
struct ImportNotesView: View {
    @EnvironmentObject private var tracker: TrackerStore
    @Environment(\.dismiss) private var dismiss

    @State private var text: String
    @State private var found = NoteImport()
    @State private var plans: [NoteImport.BookPlan] = []
    /// Books she unticked, by title, so a re-read of the text keeps them off.
    @State private var leftOut: Set<String> = []
    @State private var finished: NoteImport.Summary?
    /// Teams and programs that were here when the text was read.
    @State private var teamsHere: Set<String> = []
    @State private var programsHere: Set<String> = []

    init(initialText: String) {
        _text = State(initialValue: initialText)
    }

    var body: some View {
        NavigationStack {
            ThemedForm {
                pasteSection
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if found.isEmpty {
                        Section {
                            Text("No books found yet. Each book needs its title on one line with “Releases” or “Author” on the next, like in your notes.")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        booksSection
                        teamsSection
                        programsSection
                        pagesSection
                    }
                    skippedSection
                }
            }
            .formStyle(.grouped)
            // Starting to scroll puts the keyboard away; the form gives no other
            // way. (A Done bar above the keys was tried: with it the form stopped
            // scrolling long fields clear of the keyboard.)
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("Add from your notes")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { add() }
                        .disabled(nothingToAdd)
                }
            }
            .onChange(of: text, initial: true) { _, newText in
                read(newText)
            }
            .alert(finished?.isNothing == true ? "Nothing new" : "Added", isPresented: Binding(
                get: { finished != nil },
                set: { if !$0 { finished = nil; dismiss() } })) {
                Button("OK") {}
            } message: {
                Text(finished.map(describe) ?? "")
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 600)
        #endif
    }

    // MARK: - Sections

    private var pasteSection: some View {
        Section {
            if text.isEmpty {
                Text("In Notes, select your whole ARC list and copy it. Then paste it here. You'll see what was found before anything is added.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                PasteButton(payloadType: String.self) { strings in
                    text = strings.joined(separator: "\n")
                }
            }
            TextField("Or paste or type here", text: $text, axis: .vertical)
                .lineLimit(text.isEmpty ? 3...6 : 4...8)
                .font(.callout)
            if !text.isEmpty {
                Button("Clear", role: .destructive) {
                    text = ""
                    leftOut = []
                }
            }
        } header: {
            Text("Your notes")
        }
    }

    private var booksSection: some View {
        Section {
            ForEach(plans) { plan in
                Button {
                    toggle(plan)
                } label: {
                    BookPlanRow(plan: plan, included: included(plan))
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text(plans.count == 1 ? "1 book" : "\(plans.count) books")
        } footer: {
            Text("Tap a book to leave it out. A ✅ after a title in your notes marks the book finished. Books already here are only filled in, never doubled.")
        }
    }

    @ViewBuilder
    private var teamsSection: some View {
        if !found.teams.isEmpty {
            Section(found.teams.count == 1 ? "1 street team" : "\(found.teams.count) street teams") {
                ForEach(found.teams) { team in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(team.name)
                            let detail = [team.author.isEmpty ? nil : "For \(team.author)",
                                          team.posts.isEmpty ? nil
                                            : team.posts.count == 1 ? "1 post planned" : "\(team.posts.count) posts planned"]
                                .compactMap { $0 }
                            if !detail.isEmpty {
                                Text(detail.joined(separator: " \u{00B7} "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if exists(team: team) { AlreadyHere() }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var programsSection: some View {
        if !found.programs.isEmpty {
            Section(found.programs.count == 1 ? "1 influencer program" : "\(found.programs.count) influencer programs") {
                ForEach(found.programs) { program in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(program.name)
                            Text(programDetail(program))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if exists(program: program) { AlreadyHere() }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var pagesSection: some View {
        if !found.myLinks.isEmpty {
            Section("Your pages") {
                ForEach(found.myLinks) { link in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(link.label)
                            Text(link.url)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if tracker.data.myLinks.contains(where: { $0.url == link.url }) { AlreadyHere() }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var skippedSection: some View {
        if !found.skipped.isEmpty {
            Section {
                ForEach(Array(found.skipped.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Lines left out")
            } footer: {
                Text("These lines didn't fit a book, team or program. Add them by hand if you need them.")
            }
        }
    }

    // MARK: - Reading and adding

    private func read(_ text: String) {
        found = NoteImport.parse(text)
        plans = found.plan(against: tracker.data)
        // Taken once, like the plans, so the list does not turn to
        // "Already here" behind the "Added" message.
        teamsHere = Set(tracker.data.teams.map { ArcEntry.matchKey($0.name) })
        programsHere = Set(tracker.data.programs.map { ArcEntry.matchKey($0.name) })
    }

    private func included(_ plan: NoteImport.BookPlan) -> Bool {
        !leftOut.contains(ArcEntry.matchKey(plan.book.title))
    }

    private func toggle(_ plan: NoteImport.BookPlan) {
        let key = ArcEntry.matchKey(plan.book.title)
        if leftOut.contains(key) { leftOut.remove(key) } else { leftOut.insert(key) }
    }

    private var nothingToAdd: Bool {
        found.isEmpty || (plans.allSatisfy { !included($0) } && found.teams.isEmpty
                          && found.programs.isEmpty && found.myLinks.isEmpty)
    }

    private func add() {
        let chosen = Set(plans.filter(included).map(\.book.id))
        finished = tracker.importNotes(found, chosen: chosen)
    }

    private func exists(team: StreetTeam) -> Bool {
        teamsHere.contains(ArcEntry.matchKey(team.name))
    }

    private func exists(program: InfluencerProgram) -> Bool {
        programsHere.contains(ArcEntry.matchKey(program.name))
    }

    private func programDetail(_ program: InfluencerProgram) -> String {
        var parts: [String] = []
        if program.postsPerMonth > 0 {
            parts.append(program.postsPerMonth == 1 ? "1 post a month" : "\(program.postsPerMonth) posts a month")
        }
        if !program.posts.isEmpty {
            parts.append(program.posts.count == 1 ? "1 post planned" : "\(program.posts.count) posts planned")
        }
        return parts.isEmpty ? "No posts planned" : parts.joined(separator: ", ")
    }

    private func describe(_ summary: NoteImport.Summary) -> String {
        func count(_ n: Int, _ one: String, _ many: String) -> String? {
            n == 0 ? nil : n == 1 ? "1 \(one)" : "\(n) \(many)"
        }
        let parts = [
            count(summary.newBooks, "new book", "new books"),
            count(summary.updatedBooks, "book filled in", "books filled in"),
            count(summary.newTeams, "street team", "street teams"),
            count(summary.newPrograms, "influencer program", "influencer programs"),
            count(summary.newPosts, "planned post", "planned posts"),
        ].compactMap { $0 }
        guard !parts.isEmpty else { return "Everything in these notes was already here." }
        return ListFormatter.localizedString(byJoining: parts) + "."
    }
}

private struct BookPlanRow: View {
    let plan: NoteImport.BookPlan
    let included: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: included ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(included ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(plan.book.title)
                        .font(.body.weight(.semibold))
                    if plan.book.status == .finished {
                        // In words: a second tick beside the one that
                        // includes the book reads as a riddle.
                        Text("Finished")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.purple)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.15), in: Capsule())
                    }
                }
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let existing = plan.existing {
                    Text(plan.changes.isEmpty ? "Already here, nothing new"
                         : "Already here; adds \(ListFormatter.localizedString(byJoining: plan.changes))")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(plan.changes.isEmpty ? Color.secondary : Color.orange)
                        .accessibilityHint(existing.title)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .opacity(included ? 1 : 0.5)
        .contentShape(Rectangle())
    }

    private var summary: String {
        var parts: [String] = []
        if !plan.book.author.isEmpty { parts.append(plan.book.author) }
        if let release = plan.book.release.display { parts.append("releases \(release)") }
        if let reviewBy = plan.book.reviewBy {
            parts.append("review by \(reviewBy.formatted(.dateTime.month(.abbreviated).day()))")
        }
        if !plan.book.tropes.isEmpty {
            parts.append(plan.book.tropes.count == 1 ? "1 trope" : "\(plan.book.tropes.count) tropes")
        }
        if !plan.book.hashtags.isEmpty {
            parts.append(plan.book.hashtags.count == 1 ? "1 hashtag" : "\(plan.book.hashtags.count) hashtags")
        }
        return parts.joined(separator: " · ")
    }
}

private struct AlreadyHere: View {
    var body: some View {
        Text("Already here")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
