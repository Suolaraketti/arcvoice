import Foundation

/// An author's street team she is on: who it is for, where it lives, and
/// what she has noted about it.
struct StreetTeam: Identifiable, Hashable, Sendable {
    let id: UUID
    var name: String
    var author: String
    var links: [ArcLink]
    var notes: String
    var extras: [String: JSONValue] = [:]

    init(id: UUID = UUID(), name: String, author: String = "", links: [ArcLink] = [], notes: String = "") {
        self.id = id
        self.name = name
        self.author = author
        self.links = links
        self.notes = notes
    }
}

/// An influencer program or agency (a PR agency, a book box): how many
/// posts a month she has promised, and the posts she has planned.
struct InfluencerProgram: Identifiable, Hashable, Sendable {
    let id: UUID
    var name: String
    /// Posts promised each month. Zero when there is no fixed number.
    var postsPerMonth: Int
    var posts: [ScheduledPost]
    var links: [ArcLink]
    var notes: String
    var extras: [String: JSONValue] = [:]

    init(id: UUID = UUID(), name: String, postsPerMonth: Int = 0, posts: [ScheduledPost] = [],
         links: [ArcLink] = [], notes: String = "") {
        self.id = id
        self.name = name
        self.postsPerMonth = postsPerMonth
        self.posts = posts
        self.links = links
        self.notes = notes
    }

    /// Posts done in the month `now` is in.
    func doneThisMonth(now: Date = Date()) -> Int {
        posts.filter { $0.done && Calendar.current.isDate($0.date, equalTo: now, toGranularity: .month) }.count
    }

    /// Posts planned in the month `now` is in, done or not.
    func plannedThisMonth(now: Date = Date()) -> Int {
        posts.filter { Calendar.current.isDate($0.date, equalTo: now, toGranularity: .month) }.count
    }

    /// The next post not done yet, from today on or overdue.
    func nextPost(now: Date = Date()) -> ScheduledPost? {
        posts.filter { !$0.done }.min { $0.date < $1.date }
    }
}

/// One planned post: the day and what it is ("Maya", "ch5").
struct ScheduledPost: Identifiable, Hashable, Sendable {
    let id: UUID
    var date: Date
    var label: String
    var done: Bool
    var extras: [String: JSONValue] = [:]

    init(id: UUID = UUID(), date: Date, label: String, done: Bool = false) {
        self.id = id
        self.date = date
        self.label = label
        self.done = done
    }
}

/// Everything the tracker keeps, as it is written to `arcs.json`.
struct TrackerFile: Sendable {
    /// Bumped when the shape of the file changes in a way that needs moving
    /// old data over. Fields that are only added do not need a new version.
    static let currentSchema = 1

    var schemaVersion: Int = TrackerFile.currentSchema
    var entries: [ArcEntry] = []
    var teams: [StreetTeam] = []
    var programs: [InfluencerProgram] = []
    /// Her own pages: Goodreads, Instagram.
    var myLinks: [ArcLink] = []
    /// What a new ARC's promo checklist starts with.
    var newArcChecklist: [String] = PromoTask.standard
    var extras: [String: JSONValue] = [:]
}

// MARK: - What belongs together

/// Nothing here is stored. An ARC, its author's street team and the posts
/// planned for it find each other by the author's name, the way her notes
/// keep them, so they are connected without her having to link anything.
extension TrackerFile {
    /// ARCs by this author.
    func entries(by author: String) -> [ArcEntry] {
        let key = ArcEntry.matchKey(author)
        guard !key.isEmpty else { return [] }
        return entries.filter { ArcEntry.matchKey($0.author) == key }
    }

    /// The street teams for this ARC's author.
    func teams(for entry: ArcEntry) -> [StreetTeam] {
        let key = ArcEntry.matchKey(entry.author)
        guard !key.isEmpty else { return [] }
        return teams.filter { ArcEntry.matchKey($0.author) == key }
    }

    /// The ARCs a planned post is about.
    func entries(for post: ScheduledPost) -> [ArcEntry] {
        entries.filter { post.isAbout($0) }
    }

    /// Posts planned for this ARC in any program, soonest first.
    func posts(for entry: ArcEntry) -> [(program: InfluencerProgram, post: ScheduledPost)] {
        programs
            .flatMap { program in program.posts.filter { $0.isAbout(entry) }.map { (program, $0) } }
            .sorted { $0.post.date < $1.post.date }
    }

    /// The ARC that is this library book: the one linked to it, else the
    /// one with its title.
    func entry(forBook book: Book) -> ArcEntry? {
        if let linked = entries.first(where: { $0.linkedBookID == book.id }) { return linked }
        return entries.first {
            $0.linkedBookID == nil && TrackerStore.suggestedBook(for: $0, in: [book]) != nil
        }
    }
}

extension ScheduledPost {
    /// Her notes name a post by the author ("Dahlia", "Taylor") or the
    /// book. A post is about an ARC when its label has a word of the
    /// author's name, or starts the title.
    func isAbout(_ entry: ArcEntry) -> Bool {
        let words = Self.words(label)
        guard !words.isEmpty else { return false }
        if !Set(words).isDisjoint(with: Self.words(entry.author)) { return true }
        let labelKey = ArcEntry.matchKey(label)
        return labelKey.count >= 4 && ArcEntry.matchKey(entry.title).hasPrefix(labelKey)
    }

    /// Words of three letters or more, lowercased: long enough not to match
    /// on an initial or "of".
    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { $0.count >= 3 }
    }
}

// MARK: - Reading and writing

extension StreetTeam: Codable {
    init(from decoder: Decoder) throws {
        let read = try FieldReader(decoder)
        id = read("id", UUID())
        name = read("name", "")
        author = read("author", "")
        links = read.list("links")
        notes = read("notes", "")
        extras = read.leftovers()
    }

    func encode(to encoder: Encoder) throws {
        var write = try FieldWriter(encoder, extras: extras)
        try write("id", id)
        try write("name", name)
        try write("author", author)
        try write("links", links)
        try write("notes", notes)
    }
}

extension InfluencerProgram: Codable {
    init(from decoder: Decoder) throws {
        let read = try FieldReader(decoder)
        id = read("id", UUID())
        name = read("name", "")
        postsPerMonth = read("postsPerMonth", 0)
        posts = read.list("posts")
        links = read.list("links")
        notes = read("notes", "")
        extras = read.leftovers()
    }

    func encode(to encoder: Encoder) throws {
        var write = try FieldWriter(encoder, extras: extras)
        try write("id", id)
        try write("name", name)
        try write("postsPerMonth", postsPerMonth)
        try write("posts", posts)
        try write("links", links)
        try write("notes", notes)
    }
}

extension ScheduledPost: Codable {
    init(from decoder: Decoder) throws {
        let read = try FieldReader(decoder)
        id = read("id", UUID())
        date = read("date", Date())
        label = read("label", "")
        done = read("done", false)
        extras = read.leftovers()
    }

    func encode(to encoder: Encoder) throws {
        var write = try FieldWriter(encoder, extras: extras)
        try write("id", id)
        try write("date", date)
        try write("label", label)
        try write("done", done)
    }
}

extension TrackerFile: Codable {
    init(from decoder: Decoder) throws {
        let read = try FieldReader(decoder)
        schemaVersion = read("schemaVersion", 1)
        entries = read.list("entries")
        teams = read.list("teams")
        programs = read.list("programs")
        myLinks = read.list("myLinks")
        newArcChecklist = read("newArcChecklist", PromoTask.standard)
        extras = read.leftovers()
    }

    func encode(to encoder: Encoder) throws {
        var write = try FieldWriter(encoder, extras: extras)
        try write("schemaVersion", schemaVersion)
        try write("entries", entries)
        try write("teams", teams)
        try write("programs", programs)
        try write("myLinks", myLinks)
        try write("newArcChecklist", newArcChecklist)
    }
}
