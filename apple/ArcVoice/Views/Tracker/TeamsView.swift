import SwiftUI

/// Street teams and influencer programs she is part of, and her own pages.
struct TeamsView: View {
    @EnvironmentObject private var tracker: TrackerStore
    @EnvironmentObject private var nav: TrackerNavigation

    @State private var showingImport = false

    var body: some View {
        NavigationStack(path: $nav.teamPath) {
            content
                .navigationTitle("Teams")
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button {
                                let program = InfluencerProgram(name: "")
                                tracker.data.programs.append(program)
                                nav.teamPath.append(.program(program.id))
                            } label: {
                                Label("New influencer program", systemImage: "megaphone")
                            }
                            Button {
                                let team = StreetTeam(name: "")
                                tracker.data.teams.append(team)
                                nav.teamPath.append(.team(team.id))
                            } label: {
                                Label("New street team", systemImage: "person.3")
                            }
                            Button {
                                tracker.data.myLinks.append(ArcLink(label: "", url: ""))
                            } label: {
                                Label("Add one of your pages", systemImage: "link")
                            }
                            Divider()
                            Button {
                                showingImport = true
                            } label: {
                                Label("Add from your notes", systemImage: "doc.on.clipboard")
                            }
                        } label: {
                            Label("Add", systemImage: "plus")
                        }
                    }
                }
                .navigationDestination(for: TrackerDestination.self) { destination in
                    TrackerDestinationView(destination: destination)
                }
                // The bar follows the player by itself, so this screen does
                // not have to (see `NowReadingBar`).
                .safeAreaInset(edge: .bottom) {
                    NowReadingBar(inset: true)
                }
        }
        // On the stack, not its first screen: screens opened on top need it too.
        .environment(\.pushTracker, PushTrackerAction { nav.push($0, in: \.teamPath) })
        .onChange(of: tracker.data.entries.count + tracker.data.teams.count + tracker.data.programs.count) { _, _ in
            nav.prune(keeping: tracker.data)
        }
        .sheet(isPresented: $showingImport) {
            ImportNotesView(initialText: "")
        }
    }

    @ViewBuilder
    private var content: some View {
        let data = tracker.data
        if data.teams.isEmpty && data.programs.isEmpty && data.myLinks.isEmpty {
            ContentUnavailableView {
                Label("No teams yet", systemImage: "person.3")
            } description: {
                Text("Keep the street teams you are on and the influencer programs you post for, with how many posts you have promised each month.")
            } actions: {
                Button("Add from your notes") { showingImport = true }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            List {
                Group {
                if !data.programs.isEmpty {
                    Section("Influencer programs") {
                        ForEach(data.programs) { program in
                            NavigationLink(value: TrackerDestination.program(program.id)) {
                                ProgramRow(program: program)
                            }
                        }
                        .onDelete { tracker.data.programs.remove(atOffsets: $0) }
                    }
                }
                if !data.teams.isEmpty {
                    Section("Street teams") {
                        ForEach(data.teams) { team in
                            NavigationLink(value: TrackerDestination.team(team.id)) {
                                TeamRow(team: team, books: books(by: team.author))
                            }
                        }
                        .onDelete { tracker.data.teams.remove(atOffsets: $0) }
                    }
                }
                if !data.myLinks.isEmpty {
                    LinksSection(title: "Your pages", links: $tracker.data.myLinks,
                                 suggestions: ["Goodreads", "Instagram", "TikTok", "Amazon", "StoryGraph"])
                }
                }
                .listRowBackground(Theme.card)
            }
            .onPaper()
        }
    }

    private func books(by author: String) -> Int {
        let key = ArcEntry.matchKey(author)
        guard !key.isEmpty else { return 0 }
        return tracker.data.entries.filter { ArcEntry.matchKey($0.author) == key }.count
    }
}

private struct ProgramRow: View {
    let program: InfluencerProgram

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(program.name.isEmpty ? "Untitled program" : program.name)
                .font(Theme.title(.headline))
            let done = program.doneThisMonth()
            if program.postsPerMonth > 0 {
                ProgressView(value: Double(min(done, program.postsPerMonth)), total: Double(program.postsPerMonth))
                    .tint(done >= program.postsPerMonth ? .green : .accentColor)
                Text("\(done) of \(program.postsPerMonth) posted this month")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let next = program.nextPost() {
                NextPostText(post: next)
            }
        }
        .padding(.vertical, 3)
    }
}

/// "Next: Maya, Dec 14", orange within a week and red once overdue.
private struct NextPostText: View {
    let post: ScheduledPost

    var body: some View {
        let days = DueText.days(until: post.date)
        Text("Next: \(post.label.isEmpty ? "a post" : post.label), \(post.date.formatted(.dateTime.month(.abbreviated).day()))")
            .font(.caption.weight(.medium))
            .foregroundStyle(days < 0 ? Theme.overdue : days <= 7 ? Theme.soon : Theme.inkSoft)
    }
}

private struct TeamRow: View {
    let team: StreetTeam
    let books: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(team.name.isEmpty ? "Untitled team" : team.name)
                .font(Theme.title(.headline))
            Text([team.author.isEmpty ? nil : "For \(team.author)",
                  books == 0 ? nil : books == 1 ? "1 ARC" : "\(books) ARCs"]
                .compactMap { $0 }.joined(separator: " \u{00B7} "))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            if let next = team.nextPost() {
                NextPostText(post: next)
            }
        }
        .padding(.vertical, 3)
    }
}

// MARK: - A street team

struct TeamDetailView: View {
    @EnvironmentObject private var tracker: TrackerStore
    let teamID: UUID

    var body: some View {
        if let team = tracker.binding(forTeam: teamID) {
            TeamEditor(team: team)
        } else {
            ContentUnavailableView("This team was deleted", systemImage: "trash")
        }
    }
}

private struct TeamEditor: View {
    @EnvironmentObject private var tracker: TrackerStore
    @Environment(\.dismiss) private var dismiss
    @Binding var team: StreetTeam
    @State private var confirmingDelete = false

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.showLibrary) private var showLibrary
    @Environment(\.pushTracker) private var push

    private var books: [ArcEntry] { tracker.data.entries(by: team.author) }

    /// The book in the library an ARC is, to read it from here.
    private func libraryBook(for entry: ArcEntry) -> Book? {
        entry.linkedBookID.flatMap { id in library.books.first { $0.id == id } }
            ?? TrackerStore.suggestedBook(for: entry, in: library.books)
    }

    var body: some View {
        ThemedForm {
            Section {
                TextField("Team name", text: $team.name)
                    .font(Theme.title(.title3))
                TextField("Author it is for", text: $team.author)
            }
            if !team.author.trimmingCharacters(in: .whitespaces).isEmpty {
                Section("ARCs by \(team.author)") {
                    ForEach(books) { entry in
                        HStack(spacing: 12) {
                            if let book = libraryBook(for: entry) {
                                // Straight to listening.
                                Button {
                                    model.open(book)
                                    showLibrary()
                                } label: {
                                    Image(systemName: "play.circle.fill")
                                        .font(.title)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Read \(entry.title)")
                            }
                            TrackerLinkRow(destination: .arc(entry.id)) {
                                ArcRow(entry: entry)
                            }
                        }
                    }
                    Button {
                        var entry = tracker.addEntry()
                        entry.author = team.author.trimmingCharacters(in: .whitespaces)
                        tracker.binding(for: entry.id)?.wrappedValue = entry
                        push(.arc(entry.id))
                    } label: {
                        Label("Add an ARC by \(team.author)", systemImage: "plus")
                    }
                }
            }
            PostSchedule(posts: $team.posts,
                         hint: "Add what the team asks you to post, such as a cover reveal or release day, with its day. Tick it off once it is up.") {
                tracker.data.entries(for: $0, in: team)
            }
            LinksSection(title: "Links", links: $team.links,
                         suggestions: ["Facebook group", "Discord", "Instagram", "Sign-up form", "Author's page"])
            Section("Notes") {
                TextField("Tasks, rules, contacts", text: $team.notes, axis: .vertical)
                    .lineLimit(3...12)
            }
            Section {
                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("Delete this team", systemImage: "trash")
                        .foregroundStyle(.red)
                }
                // On the button, so the question appears beside it.
                .confirmationDialog("Delete “\(team.name.isEmpty ? "this team" : team.name)”?",
                                    isPresented: $confirmingDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        let id = team.id
                        dismiss()
                        tracker.data.teams.removeAll { $0.id == id }
                    }
                } message: {
                    if !team.posts.isEmpty {
                        Text("Its planned posts are deleted too.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        // Starting to scroll puts the keyboard away; the form gives no other
        // way. (A Done bar above the keys was tried: with it the form stopped
        // scrolling long fields clear of the keyboard.)
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle(team.name.isEmpty ? "New street team" : team.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onDisappear {
            if team.name.trimmingCharacters(in: .whitespaces).isEmpty, team.author.isEmpty,
               team.posts.isEmpty, team.links.isEmpty, team.notes.isEmpty {
                tracker.data.teams.removeAll { $0.id == team.id }
            }
        }
    }
}

// MARK: - An influencer program

struct ProgramDetailView: View {
    @EnvironmentObject private var tracker: TrackerStore
    let programID: UUID

    var body: some View {
        if let program = tracker.binding(forProgram: programID) {
            ProgramEditor(program: program)
        } else {
            ContentUnavailableView("This program was deleted", systemImage: "trash")
        }
    }
}

private struct ProgramEditor: View {
    @EnvironmentObject private var tracker: TrackerStore
    @Environment(\.dismiss) private var dismiss
    @Binding var program: InfluencerProgram
    @State private var confirmingDelete = false

    var body: some View {
        ThemedForm {
            Section {
                TextField("Program or agency", text: $program.name)
                    .font(Theme.title(.title3))
                Stepper(value: $program.postsPerMonth, in: 0...60) {
                    Text(program.postsPerMonth == 0 ? "No set number of posts"
                         : program.postsPerMonth == 1 ? "1 post a month" : "\(program.postsPerMonth) posts a month")
                }
                if program.postsPerMonth > 0 {
                    let done = program.doneThisMonth()
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: Double(min(done, program.postsPerMonth)), total: Double(program.postsPerMonth))
                            .tint(done >= program.postsPerMonth ? .green : .accentColor)
                        Text("\(done) of \(program.postsPerMonth) posted in \(Date().formatted(.dateTime.month(.wide))), \(program.plannedThisMonth()) planned")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            PostSchedule(posts: $program.posts,
                         hint: "Add each post you have planned with its day, and tick it off once it is up.") {
                tracker.data.entries(for: $0)
            }
            LinksSection(title: "Links", links: $program.links,
                         suggestions: ["Website", "Instagram", "Sign-up form", "Schedule"])
            Section("Notes") {
                TextField("Rules, contacts, what to tag", text: $program.notes, axis: .vertical)
                    .lineLimit(3...12)
            }
            Section {
                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("Delete this program", systemImage: "trash")
                        .foregroundStyle(.red)
                }
                // On the button, so the question appears beside it.
                .confirmationDialog("Delete “\(program.name.isEmpty ? "this program" : program.name)”?",
                                    isPresented: $confirmingDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        let id = program.id
                        dismiss()
                        tracker.data.programs.removeAll { $0.id == id }
                    }
                } message: {
                    Text("Its planned posts are deleted too.")
                }
            }
        }
        .formStyle(.grouped)
        // Starting to scroll puts the keyboard away; the form gives no other
        // way. (A Done bar above the keys was tried: with it the form stopped
        // scrolling long fields clear of the keyboard.)
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle(program.name.isEmpty ? "New program" : program.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onDisappear {
            if program.name.trimmingCharacters(in: .whitespaces).isEmpty, program.posts.isEmpty,
               program.links.isEmpty, program.notes.isEmpty {
                tracker.data.programs.removeAll { $0.id == program.id }
            }
        }
    }
}

/// The posts planned in a program or a street team: a section for each
/// month, soonest first, then the button that plans another.
private struct PostSchedule: View {
    @Binding var posts: [ScheduledPost]
    /// Shown under the button while nothing is planned.
    let hint: String
    /// The ARCs a post is about.
    let books: (ScheduledPost) -> [ArcEntry]

    @State private var showingPast = false

    /// Months before this one are tucked away unless something in them is
    /// not done.
    private var months: [(month: Date, posts: [Binding<ScheduledPost>])] {
        let calendar = Calendar.current
        let thisMonth = calendar.dateInterval(of: .month, for: Date())?.start ?? Date()
        var grouped: [Date: [Binding<ScheduledPost>]] = [:]
        for post in $posts {
            let month = calendar.dateInterval(of: .month, for: post.wrappedValue.date)?.start ?? post.wrappedValue.date
            grouped[month, default: []].append(post)
        }
        return grouped.keys.sorted()
            .filter { showingPast || $0 >= thisMonth || grouped[$0]!.contains { !$0.wrappedValue.done } }
            .map { month in (month, grouped[month]!.sorted { $0.wrappedValue.date < $1.wrappedValue.date }) }
    }

    private var hiddenPast: Bool {
        let thisMonth = Calendar.current.dateInterval(of: .month, for: Date())?.start ?? Date()
        return !showingPast && posts.contains { $0.date < thisMonth && $0.done }
    }

    var body: some View {
        ForEach(months, id: \.month) { month in
            Section(month.month.formatted(.dateTime.month(.wide).year())) {
                ForEach(month.posts) { $post in
                    PostRow(post: $post, books: books(post))
                        .contextMenu {
                            Button(role: .destructive) {
                                posts.removeAll { $0.id == post.id }
                            } label: {
                                Label("Delete post", systemImage: "trash")
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                posts.removeAll { $0.id == post.id }
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                }
            }
        }
        Section {
            Button {
                addPost()
            } label: {
                Label("Plan a post", systemImage: "calendar.badge.plus")
            }
            if hiddenPast {
                Button("Show earlier months") { showingPast = true }
            }
        } footer: {
            if posts.isEmpty {
                Text(hint)
            }
        }
    }

    /// A new post the day after the last one planned, or today.
    private func addPost() {
        let today = Calendar.current.startOfDay(for: Date())
        let last = posts.map(\.date).max()
        let day = last.flatMap { $0 >= today ? Calendar.current.date(byAdding: .day, value: 1, to: $0) : nil } ?? today
        posts.append(ScheduledPost(date: day, label: ""))
    }
}

private struct PostRow: View {
    @Binding var post: ScheduledPost
    /// The ARCs this post is about, found by its label.
    let books: [ArcEntry]

    @Environment(\.pushTracker) private var push

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            fields
            // Straight to the book the post is about.
            ForEach(books.prefix(3)) { entry in
                Button {
                    push(.arc(entry.id))
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "book.closed")
                        Text(entry.title.isEmpty ? "Untitled ARC" : entry.title)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .font(.subheadline)
                    .padding(.leading, 34)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Open the ARC \(entry.title)")
            }
        }
    }

    private var fields: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { post.done.toggle() }
            } label: {
                Image(systemName: post.done ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(post.done ? Theme.done : Color.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(post.done ? "Posted" : "Not posted yet")
            TextField("What to post", text: $post.label)
                .foregroundStyle(post.done ? .secondary : .primary)
            DatePicker("Day", selection: Binding(
                get: { post.date },
                set: { post.date = Calendar.current.startOfDay(for: $0) }),
                displayedComponents: .date)
                .labelsHidden()
        }
    }
}
