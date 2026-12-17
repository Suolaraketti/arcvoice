import SwiftUI

/// Her ARCs, answering "what do I owe next?": grouped by what is due
/// soonest (the review-by date, else the release date), with the status
/// one tap away on every row.
struct ArcListView: View {
    @EnvironmentObject private var tracker: TrackerStore
    @EnvironmentObject private var nav: TrackerNavigation

    @State private var search = ""
    @State private var stageFilter: ArcStage?
    /// A trope's key (`ArcEntry.tropeKey`).
    @State private var tropeFilter: String?
    /// The paste-import sheet, with any text to start it with.
    @State private var importing: ImportRequest?
    /// The add-from-a-link sheet, with any link to start it with.
    @State private var addingLink: LinkRequest?
    @State private var showingChecklist = false
    @State private var deleting: ArcEntry?
    @State private var copied: String?

    var body: some View {
        NavigationStack(path: $nav.arcPath) {
            content
                .navigationTitle("ARCs")
                .searchable(text: $search, prompt: "Title, author, trope, hashtag")
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button {
                                addEntry()
                            } label: {
                                Label("New ARC", systemImage: "plus")
                            }
                            Button {
                                addingLink = LinkRequest()
                            } label: {
                                Label("Add from a link", systemImage: "link")
                            }
                            Button {
                                importing = ImportRequest()
                            } label: {
                                Label("Add from your notes", systemImage: "doc.on.clipboard")
                            }
                            Divider()
                            Button {
                                showingChecklist = true
                            } label: {
                                Label("Promo steps for new ARCs", systemImage: "checklist")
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
        .environment(\.pushTracker, PushTrackerAction { nav.push($0, in: \.arcPath) })
        .onChange(of: tracker.data.entries.count + tracker.data.teams.count + tracker.data.programs.count) { _, _ in
            nav.prune(keeping: tracker.data)
        }
        .sheet(item: $importing) { request in
            ImportNotesView(initialText: request.text)
        }
        .sheet(item: $addingLink) { request in
            AddFromLinkView(initialLink: request.link) { id in
                nav.arcPath.append(.arc(id))
            }
        }
        .sheet(isPresented: $showingChecklist) {
            ChecklistSettingsView()
        }
        .confirmationDialog(
            "Delete \(deleting?.title.isEmpty == false ? "“\(deleting!.title)”" : "this ARC")?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let deleting { tracker.delete(deleting.id) }
                deleting = nil
            }
        } message: {
            Text("Its notes, review draft and pictures are deleted too. The book in your library stays.")
        }
        .copiedNote($copied)
        #if DEBUG
        .task { openForTesting() }
        #endif
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if tracker.data.entries.isEmpty {
            ContentUnavailableView {
                Label("No ARCs yet", systemImage: "books.vertical")
            } description: {
                Text("Keep every ARC here: when it releases, when the review is due, tropes, hashtags and promo. Bring in the list you keep in Notes, or add one at a time.")
            } actions: {
                Button("Add from your notes") {
                    importing = ImportRequest()
                }
                .buttonStyle(.borderedProminent)
                Button("Add from a link") {
                    addingLink = LinkRequest()
                }
                Button("Add an ARC") { addEntry() }
            }
        } else {
            List {
                filters
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                if groups.isEmpty {
                    Text(search.isEmpty ? "No ARCs match these filters." : "No ARCs match “\(search)”.")
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                }
                ForEach(groups) { group in
                    Section {
                        ForEach(group.entries) { entry in
                            row(entry)
                        }
                    } header: {
                        HStack {
                            Text(group.title)
                                .font(Theme.title(.subheadline))
                                .foregroundStyle(Theme.ink)
                            Spacer()
                            Text("\(group.entries.count)")
                                .foregroundStyle(Theme.inkSoft)
                        }
                        .textCase(nil)
                    }
                }
            }
            .listStyle(.plain)
            .onPaper()
        }
    }

    private func row(_ entry: ArcEntry) -> some View {
        HStack(spacing: 12) {
            Button {
                nav.arcPath.append(.arc(entry.id))
            } label: {
                ArcRow(entry: entry)
            }
            .buttonStyle(.plain)
            StageMenu(stage: entry.stage) { stage in
                withAnimation { tracker.setStage(stage, for: entry.id) }
            }
        }
        .padding(.vertical, 4)
        .listRowBackground(Color.clear)
        .listRowSeparatorTint(Theme.line)
        .swipeActions(edge: .leading) {
            if let next = entry.stage.next {
                Button {
                    withAnimation { tracker.setStage(next, for: entry.id) }
                } label: {
                    Label(next.shortLabel, systemImage: next.symbol)
                }
                .tint(next.color)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                deleting = entry
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        // Right click on a Mac, long press on an iPhone.
        .contextMenu {
            Picker("Status", selection: Binding(
                get: { entry.stage },
                set: { tracker.setStage($0, for: entry.id) })) {
                ForEach(ArcStage.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
            }
            if !entry.hashtags.isEmpty {
                Button {
                    Clipboard.copy(entry.hashtagLine)
                    copied = "Hashtags copied"
                } label: {
                    Label("Copy hashtags", systemImage: "number")
                }
            }
            Button {
                Clipboard.copy(entry.caption)
                copied = "Caption copied"
            } label: {
                Label("Copy caption", systemImage: "text.quote")
            }
            Button(role: .destructive) {
                deleting = entry
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    // MARK: - Filters

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All", count: tracker.data.entries.count, selected: stageFilter == nil) {
                    stageFilter = nil
                }
                ForEach(ArcStage.allCases) { stage in
                    chip(stage.shortLabel, count: tracker.data.entries.filter { $0.stage == stage }.count,
                         selected: stageFilter == stage, color: stage.color) {
                        stageFilter = stageFilter == stage ? nil : stage
                    }
                }
                tropeMenu
            }
            .padding(.horizontal)
        }
    }

    private func chip(_ title: String, count: Int, selected: Bool, color: Color = Theme.berry,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                Text("\(count)")
                    .foregroundStyle(selected ? Theme.onBerry.opacity(0.8) : Theme.inkSoft)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(selected ? Theme.onBerry : Theme.ink)
            .background(selected ? color : Theme.blush.opacity(0.55), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Every trope she has used, the most used first.
    private var allTropes: [(key: String, name: String, count: Int)] {
        var counts: [String: (name: String, count: Int)] = [:]
        for entry in tracker.data.entries {
            for trope in Set(entry.tropes.map(ArcEntry.tropeKey)) where !trope.isEmpty {
                let name = entry.tropes.first { ArcEntry.tropeKey($0) == trope }.map(ArcEntry.tropePlain) ?? trope
                counts[trope] = (counts[trope]?.name ?? name.prefix(1).uppercased() + name.dropFirst(),
                                 (counts[trope]?.count ?? 0) + 1)
            }
        }
        return counts.map { ($0.key, $0.value.name, $0.value.count) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
    }

    private var tropeMenu: some View {
        let tropes = allTropes
        let chosen = tropes.first { $0.key == tropeFilter }
        return Menu {
            if tropeFilter != nil {
                Button("Any trope") { tropeFilter = nil }
                Divider()
            }
            ForEach(tropes, id: \.key) { trope in
                Button {
                    tropeFilter = trope.key
                } label: {
                    if trope.key == tropeFilter {
                        Label("\(trope.name) (\(trope.count))", systemImage: "checkmark")
                    } else {
                        Text("\(trope.name) (\(trope.count))")
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(chosen?.name ?? "Trope")
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(chosen != nil ? Theme.onBerry : Theme.ink)
            .background(chosen != nil ? Theme.berry : Theme.blush.opacity(0.55), in: Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .disabled(tropes.isEmpty)
    }

    // MARK: - Grouping

    private struct Group: Identifiable {
        let id: Int
        let title: String
        let entries: [ArcEntry]
    }

    private var filtered: [ArcEntry] {
        let words = search.trimmingCharacters(in: .whitespaces)
        return tracker.data.entries.filter { entry in
            if let stageFilter, entry.stage != stageFilter { return false }
            if let tropeFilter, !entry.tropes.contains(where: { ArcEntry.tropeKey($0) == tropeFilter }) { return false }
            guard !words.isEmpty else { return true }
            let haystack = [entry.title, entry.author, entry.coverArtist, entry.notes]
                + entry.tropes + entry.hashtags
            return haystack.contains { $0.localizedCaseInsensitiveContains(words) }
        }
    }

    /// Past due, the next 7 days, the next 30, later, no date yet, and the
    /// ones with the review up. Soonest first within each.
    private var groups: [Group] {
        let now = Date()
        var buckets: [Int: [(entry: ArcEntry, date: Date?)]] = [:]
        for entry in filtered {
            let due = entry.nextDue()
            let bucket: Int
            if entry.isDone {
                bucket = 5
            } else if let due {
                if due.approximate {
                    bucket = 3
                } else {
                    let days = DueText.days(until: due.date, from: now)
                    bucket = days < 0 ? 0 : days <= 7 ? 1 : days <= 30 ? 2 : 3
                }
            } else {
                bucket = 4
            }
            buckets[bucket, default: []].append((entry, due?.date ?? entry.release.sortDate))
        }
        let titles = ["Past due", "Next 7 days", "Next 30 days", "Later", "No date yet", "Review posted"]
        return buckets.keys.sorted().map { bucket in
            var items = buckets[bucket]!
            if bucket == 5 {
                // Done: the most recent release first.
                items.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            } else {
                items.sort {
                    switch ($0.date, $1.date) {
                    case let (a?, b?): return a < b
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil): return $0.entry.title.localizedCompare($1.entry.title) == .orderedAscending
                    }
                }
            }
            return Group(id: bucket, title: titles[bucket], entries: items.map(\.entry))
        }
    }

    private func addEntry() {
        let entry = tracker.addEntry()
        nav.arcPath.append(.arc(entry.id))
    }

    #if DEBUG
    private static var testedLaunch = false

    /// Launch arguments for checking the screens in the simulator:
    /// `-ArcsImport <file>` imports a notes file, `-ArcsPreview <file>` opens
    /// the import preview with it, `-ArcsOpen <title>` opens that ARC,
    /// `-ArcsLink <link>` opens "Add from a link" and looks it up (with
    /// `-ArcsLinkPage <file>` the saved page is read instead of the web).
    private func openForTesting() {
        guard !Self.testedLaunch else { return }
        Self.testedLaunch = true
        let defaults = UserDefaults.standard
        if let path = defaults.string(forKey: "ArcsImport"),
           let text = try? String(contentsOfFile: path, encoding: .utf8) {
            tracker.importNotes(NoteImport.parse(text))
        }
        if let path = defaults.string(forKey: "ArcsPreview"),
           let text = try? String(contentsOfFile: path, encoding: .utf8) {
            importing = ImportRequest(text: text)
        }
        if let link = defaults.string(forKey: "ArcsLink") {
            addingLink = LinkRequest(link: link)
        }
        if let title = defaults.string(forKey: "ArcsOpen"),
           let entry = tracker.data.entries.first(where: { ArcEntry.matchKey($0.title) == ArcEntry.matchKey(title) }) {
            nav.arcPath = [.arc(entry.id)]
        }
    }
    #endif
}

private struct ImportRequest: Identifiable {
    let id = UUID()
    var text = ""
}

private struct LinkRequest: Identifiable {
    let id = UUID()
    var link = ""
}

/// One ARC in a list: cover, title, author, and what is due.
struct ArcRow: View {
    let entry: ArcEntry

    var body: some View {
        HStack(spacing: 12) {
            CoverThumb(entry: entry, width: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title.isEmpty ? "Untitled" : entry.title)
                    .font(Theme.title(.headline))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(2)
                if !entry.author.isEmpty {
                    Text(entry.author)
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkSoft)
                        .lineLimit(1)
                }
                if let due = entry.nextDue() {
                    Text(DueText.phrase(for: due, entry: entry))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(DueText.urgency(for: due))
                        .lineLimit(1)
                } else if entry.release.isEmpty, !entry.reviewPosted {
                    Text("Release date not set")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let release = entry.release.display {
                    Text("Released \(release)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // Before the review is up the review is what is owed;
                // after it, the promo steps still open.
                if entry.reviewPosted, entry.openPromoCount > 0 {
                    Text(entry.openPromoCount == 1 ? "1 promo step left" : "\(entry.openPromoCount) promo steps left")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// The promo steps a new ARC starts with.
struct ChecklistSettingsView: View {
    @EnvironmentObject private var tracker: TrackerStore
    @Environment(\.dismiss) private var dismiss

    private struct Step: Identifiable {
        let id = UUID()
        var title: String
    }

    @State private var steps: [Step] = []

    var body: some View {
        NavigationStack {
            ThemedForm {
                Section {
                    ForEach($steps) { $step in
                        TextField("Step", text: $step.title)
                    }
                    .onDelete { steps.remove(atOffsets: $0) }
                    .onMove { steps.move(fromOffsets: $0, toOffset: $1) }
                    Button {
                        steps.append(Step(title: ""))
                    } label: {
                        Label("Add a step", systemImage: "plus")
                    }
                } footer: {
                    Text("Every new ARC starts with these. Each ARC's own list can still be changed. Swipe a step to delete it.")
                }
                Section {
                    Button("Back to the usual steps") {
                        steps = PromoTask.standard.map { Step(title: $0) }
                    }
                }
            }
            .formStyle(.grouped)
            // Starting to scroll puts the keyboard away; the form gives no other
            // way. (A Done bar above the keys was tried: with it the form stopped
            // scrolling long fields clear of the keyboard.)
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("Promo steps")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            steps = tracker.data.newArcChecklist.map { Step(title: $0) }
        }
        .onDisappear {
            tracker.data.newArcChecklist = steps
                .map { $0.title.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 420)
        #endif
    }
}
