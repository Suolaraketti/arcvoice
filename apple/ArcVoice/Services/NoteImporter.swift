import Foundation

/// Reads ARCs, street teams and influencer programs out of text pasted from
/// her notes, in the shape she already writes them:
///
///     Ember Court✅
///     Releases December 1 2026
///     Review by November 20 2026
///     Author Jane Doe
///     Artist of cover Someone
///     Tropes
///     Dark academia
///     🔥Slow burn
///     #darkacademia #darkromantasy
///
///     Street Teams
///     The Ember Guard for Jane Doe
///
///     Influencer
///     Some PR Agency
///     * Post 1 per month
///     12/14 Maya
///
/// A ✅ on a title means she has finished the book. Anything it cannot
/// place is listed in `skipped`, so the preview can show it rather than
/// lose it quietly.
struct NoteImport: Sendable {
    var books: [ArcEntry] = []
    var teams: [StreetTeam] = []
    var programs: [InfluencerProgram] = []
    /// Links before the first book: her own Goodreads, Instagram.
    var myLinks: [ArcLink] = []
    /// Lines that did not fit anywhere.
    var skipped: [String] = []

    var isEmpty: Bool { books.isEmpty && teams.isEmpty && programs.isEmpty && myLinks.isEmpty }

    // MARK: - Reading

    static func parse(_ text: String, now: Date = Date()) -> NoteImport {
        var parser = Parser(now: now)
        parser.run(lines(of: text))
        return parser.result
    }

    /// The text as lines, without the invisible characters notes apps add.
    static func lines(of text: String) -> [String] {
        let invisible: Set<Character> = ["\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}", "\u{00A0}"]
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                String(line.map { invisible.contains($0) && $0 != "\u{200D}" ? " " : $0 })
                    .trimmingCharacters(in: .whitespaces)
            }
    }

    private enum Section { case books, teams, programs }

    private enum Field {
        case release(String)
        case reviewBy(String)
        case author(String)
        case coverArtist(String)
        case tropes(String)
    }

    private struct Parser {
        let now: Date
        var result = NoteImport()
        var section = Section.books

        // The book being read.
        var book: ArcEntry?
        enum Place { case fields, tropes, afterTags }
        var place = Place.fields
        /// A blank line since the last line that went into the book.
        var gap = false
        /// The last line was a short label ("Goodreads") a link may follow.
        var pendingLabel: String?

        init(now: Date) { self.now = now }

        mutating func run(_ lines: [String]) {
            for (index, line) in lines.enumerated() {
                if line.isEmpty {
                    gap = true
                    continue
                }
                let next = lines[(index + 1)...].first { !$0.isEmpty }
                handle(line, next: next)
            }
            finishBook()
            // A label with no link after it was not a label after all.
            if let pendingLabel { result.skipped.append(pendingLabel) }
        }

        mutating func handle(_ line: String, next: String?) {
            // A title is a line followed by "Releases", "Author" or "Review
            // by". Checked first so a book can follow teams or programs.
            if startsBook(line, next: next) {
                finishBook()
                flushLabel()
                section = .books
                startBook(line)
                return
            }
            if let header = NoteImport.sectionHeader(line) {
                finishBook()
                flushLabel()
                section = header
                return
            }
            switch section {
            case .books: bookLine(line, next: next)
            case .teams: teamLine(line)
            case .programs: programLine(line)
            }
        }

        func startsBook(_ line: String, next: String?) -> Bool {
            guard let next, NoteImport.isFreeText(line),
                  let field = NoteImport.field(in: next) else { return false }
            switch field {
            case .tropes, .coverArtist: return false
            case .release, .reviewBy, .author: break
            }
            // A line straight after a book's line, with no gap, belongs to
            // that book unless the book already has what follows.
            guard let book, !gap else { return true }
            switch field {
            case .release: return !book.release.isEmpty
            case .author: return !book.author.isEmpty
            case .reviewBy: return book.reviewBy != nil
            default: return true
            }
        }

        mutating func startBook(_ line: String) {
            let (title, finished) = NoteImport.title(from: line)
            book = ArcEntry(title: title, status: finished ? .finished : .upcoming, addedAt: now)
            place = .fields
            gap = false
        }

        mutating func finishBook() {
            guard var finished = book else { return }
            finished.notes = finished.notes.trimmingCharacters(in: .whitespacesAndNewlines)
            result.books.append(finished)
            book = nil
        }

        mutating func flushLabel() {
            if let pendingLabel { result.skipped.append(pendingLabel) }
            pendingLabel = nil
        }

        // MARK: Books

        mutating func bookLine(_ line: String, next: String?) {
            if NoteImport.isLink(line) {
                let label = pendingLabel ?? ArcLink.label(for: line)
                pendingLabel = nil
                let link = ArcLink(label: label, url: line)
                if book != nil {
                    book?.links.append(link)
                    gap = false
                } else {
                    result.myLinks.append(link)
                }
                return
            }
            flushLabel()
            // A short line with a link under it names the link. Inside a
            // book only a line that sounds like a site does, so the last
            // trope before a link stays a trope.
            if let next, NoteImport.isLink(next), NoteImport.isFreeText(line), line.count <= 40,
               book == nil || NoteImport.soundsLikeSite(line) {
                pendingLabel = line
                return
            }
            guard book != nil else {
                result.skipped.append(line)
                return
            }
            let tags = NoteImport.hashtags(in: line)
            // "#a #b", or a line with a few tags among other words.
            if !tags.isEmpty, NoteImport.isHashtagLine(line) || tags.count >= 2 {
                for tag in tags
                where !book!.hashtags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                    book!.hashtags.append(tag)
                }
                place = .afterTags
                gap = false
                return
            }
            if let field = NoteImport.field(in: line) {
                apply(field)
                gap = false
                return
            }
            switch place {
            case .tropes:
                // Tropes run on until the hashtags, blank lines and all.
                let trope = NoteImport.withoutBullet(line)
                if !trope.isEmpty { book!.tropes.append(trope) }
                gap = false
            case .fields, .afterTags:
                if gap {
                    result.skipped.append(line)
                } else {
                    book!.notes += (book!.notes.isEmpty ? "" : "\n") + line
                }
            }
        }

        mutating func apply(_ field: Field) {
            switch field {
            case .release(let words):
                book!.release = LooseDate(text: words, now: now)
            case .reviewBy(let words):
                if let day = LooseDate.exactDay(in: words, now: now) {
                    book!.reviewBy = day
                } else {
                    book!.notes += (book!.notes.isEmpty ? "" : "\n") + "Review by \(words)"
                }
            case .author(let name):
                book!.author = name
            case .coverArtist(let name):
                book!.coverArtist = name
            case .tropes(let inline):
                place = .tropes
                // "Tropes: slow burn, found family" on one line.
                for trope in inline.split(separator: ",") {
                    let words = trope.trimmingCharacters(in: .whitespaces)
                    if !words.isEmpty { book!.tropes.append(words) }
                }
            }
        }

        // MARK: Street teams

        mutating func teamLine(_ line: String) {
            if NoteImport.isLink(line) {
                if result.teams.isEmpty {
                    result.skipped.append(line)
                } else {
                    result.teams[result.teams.count - 1].links.append(ArcLink(label: ArcLink.label(for: line), url: line))
                }
                return
            }
            // "12/14 cover reveal" under a team is a post planned for it.
            if !result.teams.isEmpty, let post = NoteImport.scheduledPost(in: line, now: now) {
                result.teams[result.teams.count - 1].posts.append(post)
                return
            }
            result.teams.append(NoteImport.team(from: NoteImport.withoutBullet(line)))
        }

        // MARK: Influencer programs

        mutating func programLine(_ line: String) {
            let last = result.programs.count - 1
            if let count = NoteImport.postsPerMonth(in: line) {
                if last >= 0 { result.programs[last].postsPerMonth = count } else { result.skipped.append(line) }
                return
            }
            if let post = NoteImport.scheduledPost(in: line, now: now) {
                if last >= 0 { result.programs[last].posts.append(post) } else { result.skipped.append(line) }
                return
            }
            if NoteImport.isLink(line) {
                if last >= 0 {
                    result.programs[last].links.append(ArcLink(label: ArcLink.label(for: line), url: line))
                } else {
                    result.skipped.append(line)
                }
                return
            }
            let bulleted = NoteImport.withoutBullet(line) != line
            if bulleted, last >= 0 {
                // "* Tag the author in stories": a note on the program.
                let note = NoteImport.withoutBullet(line)
                result.programs[last].notes += (result.programs[last].notes.isEmpty ? "" : "\n") + note
                return
            }
            result.programs.append(InfluencerProgram(name: NoteImport.withoutBullet(line)))
        }
    }

    // MARK: - Pieces of a line

    /// "Street Teams" or "Influencer", ignoring case, emoji and a colon.
    private static func sectionHeader(_ line: String) -> Section? {
        let words = ArcEntry.tropeKey(line).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        switch words {
        case "street teams", "street team", "streetteams", "street teams i am on", "my street teams":
            return .teams
        case "influencer", "influencers", "influencer programs", "influencer program",
             "influencer teams", "agencies", "pr agencies", "pr teams", "programs":
            return .programs
        case "book content", "books", "arcs", "arc list", "my arcs", "arc books":
            return .books
        default:
            return nil
        }
    }

    /// A line that could be a title or a trope: not a field, a link or hashtags.
    private static func isFreeText(_ line: String) -> Bool {
        !line.isEmpty && field(in: line) == nil && !isLink(line) && !isHashtagLine(line)
            && sectionHeader(line) == nil
    }

    private static func soundsLikeSite(_ line: String) -> Bool {
        let lower = line.lowercased()
        let words = ["goodreads", "instagram", "insta", "amazon", "tiktok", "facebook", "threads", "bookfunnel",
                     "netgalley", "storygraph", "bluesky", "youtube", "link", "page", "website", "site", "preorder",
                     "pre-order", "signup", "sign up", "form"]
        return lower.hasSuffix(":") || words.contains { lower.contains($0) }
    }

    private static func isLink(_ line: String) -> Bool {
        let lower = line.lowercased()
        return (lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www."))
            && !line.contains(" ")
    }

    /// Every word on the line is a hashtag.
    private static func isHashtagLine(_ line: String) -> Bool {
        let words = line.split(whereSeparator: \.isWhitespace)
        return !words.isEmpty && words.allSatisfy { $0.hasPrefix("#") && $0.count > 1 }
    }

    private static func hashtags(in line: String) -> [String] {
        guard let pattern = try? NSRegularExpression(pattern: #"#[\p{L}\p{N}_]+"#) else { return [] }
        let range = NSRange(line.startIndex..., in: line)
        return pattern.matches(in: line, range: range).compactMap {
            Range($0.range, in: line).map { String(line[$0]) }
        }
    }

    /// The line without a leading "-", "*", "•" or numbering.
    private static func withoutBullet(_ line: String) -> String {
        line.replacingOccurrences(of: #"^\s*(?:[-*•·◦▪︎‣]+|\d+[.)])\s*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// The words that start a field, with any emoji or bullet before them
    /// taken off ("📅 Releases: Jan 4" is a release date).
    private static func field(in line: String) -> Field? {
        let plain = ArcEntry.tropePlain(line)
        func value(_ pattern: String) -> String? {
            guard let match = plain.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
            return String(plain[match.upperBound...])
                .trimmingCharacters(in: CharacterSet(charactersIn: ":-–— ").union(.whitespaces))
        }
        if let words = value(#"^(releases?|release date|releasing|publishes|pub date|publication date)\b"#),
           looksLikeWhen(words) {
            return .release(words)
        }
        if let words = value(#"^(reviews?\s+(by|due)|review deadline|deadline)\b"#), looksLikeWhen(words) {
            return .reviewBy(words)
        }
        if let name = value(#"^(artist of (the )?cover|cover artist|cover art( by)?|cover by|cover design(er| by)?|illustrator)\b"#),
           !name.isEmpty {
            return .coverArtist(name)
        }
        if let name = value(#"^(author|written by)\b"#), !name.isEmpty, name.count <= 60 {
            return .author(name)
        }
        if let rest = value(#"^tropes?\b"#), rest.isEmpty || plain.contains(":") || rest.contains(",") {
            return .tropes(rest)
        }
        return nil
    }

    /// Words that could be a date: digits, a month, a season, or "TBD".
    /// Keeps a title like "Release Me" from reading as a release date.
    private static func looksLikeWhen(_ words: String) -> Bool {
        let lower = words.lowercased()
        if lower.rangeOfCharacter(from: .decimalDigits) != nil { return true }
        let hints = ["tbd", "tba", "unknown", "soon", "not yet", "spring", "summer", "fall", "autumn", "winter",
                     "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        return hints.contains { lower.contains($0) }
    }

    /// The title without its ✅, and whether the ✅ was there.
    private static func title(from line: String) -> (String, Bool) {
        let marks = ["✅", "✔️", "✔", "☑️", "☑", "✓"]
        var title = line
        var finished = false
        var changed = true
        while changed {
            changed = false
            title = title.trimmingCharacters(in: .whitespaces)
            for mark in marks {
                if title.hasSuffix(mark) {
                    title = String(title.dropLast(mark.count))
                    finished = true
                    changed = true
                } else if title.hasPrefix(mark) {
                    title = String(title.dropFirst(mark.count))
                    finished = true
                    changed = true
                }
            }
        }
        return (title.trimmingCharacters(in: .whitespaces), finished)
    }

    /// "The Ember Guard for Jane Doe", "Jane Doe’s street team".
    private static func team(from line: String) -> StreetTeam {
        if let match = line.range(of: #"\s+for\s+"#, options: [.regularExpression, .caseInsensitive]) {
            let name = String(line[..<match.lowerBound]).trimmingCharacters(in: .whitespaces)
            let author = String(line[match.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !author.isEmpty { return StreetTeam(name: name, author: author) }
        }
        if let match = line.range(of: #"['’]s\s+street\s*team$"#, options: [.regularExpression, .caseInsensitive]) {
            let author = String(line[..<match.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !author.isEmpty { return StreetTeam(name: line, author: author) }
        }
        return StreetTeam(name: line)
    }

    /// "Post 1 per month", "4 posts a month", "2/month".
    private static func postsPerMonth(in line: String) -> Int? {
        let lower = withoutBullet(line).lowercased()
        guard let match = lower.range(of: #"(\d+)\s*(posts?)?\s*(per|a|each|every|/|x)\s*(month|mo)\b"#, options: .regularExpression),
              let digits = lower[match].range(of: #"\d+"#, options: .regularExpression)
        else { return nil }
        return Int(lower[match][digits])
    }

    /// "12/14 Maya" or "1/7/27 - ch5". A day with no year takes the
    /// year that puts it nearest to today.
    private static func scheduledPost(in line: String, now: Date) -> ScheduledPost? {
        let plain = withoutBullet(line)
        guard let match = plain.range(of: #"^(\d{1,2})/(\d{1,2})(/(\d{2,4}))?\b"#, options: .regularExpression)
        else { return nil }
        let parts = plain[match].split(separator: "/").compactMap { Int($0) }
        guard parts.count >= 2, (1...12).contains(parts[0]), (1...31).contains(parts[1]) else { return nil }
        let date: Date?
        if parts.count == 3 {
            let year = parts[2] < 100 ? 2000 + parts[2] : parts[2]
            date = Calendar.current.date(from: DateComponents(year: year, month: parts[0], day: parts[1]))
        } else {
            date = LooseDate.nearest(month: parts[0], day: parts[1], to: now)
        }
        guard let date else { return nil }
        let label = String(plain[match.upperBound...])
            .trimmingCharacters(in: CharacterSet(charactersIn: ":-–— ").union(.whitespaces))
        return ScheduledPost(date: date, label: label)
    }

    // MARK: - Adding to the tracker

    /// What importing would do to one book.
    struct BookPlan: Identifiable, Sendable {
        var id: UUID { book.id }
        let book: ArcEntry
        /// The entry already in the tracker with the same title.
        let existing: ArcEntry?
        /// What the import adds to an existing entry, in plain words.
        let changes: [String]
    }

    /// Each book found, matched against what is already there by title.
    func plan(against file: TrackerFile) -> [BookPlan] {
        var seen: [String: ArcEntry] = [:]
        for entry in file.entries { seen[ArcEntry.matchKey(entry.title)] = entry }
        return books.map { book in
            let existing = seen[ArcEntry.matchKey(book.title)]
            let changes = existing.map { NoteImport.merge(book, into: $0).changes } ?? []
            return BookPlan(book: book, existing: existing, changes: changes)
        }
    }

    /// Adds what was found. Books, teams and programs already there are
    /// matched by name and only filled in, never duplicated or overwritten.
    /// Books not in `chosen` are left out.
    func apply(to file: inout TrackerFile, chosen: Set<UUID>? = nil) -> Summary {
        var summary = Summary()
        for book in books where chosen?.contains(book.id) ?? true {
            let key = ArcEntry.matchKey(book.title)
            if let index = file.entries.firstIndex(where: { ArcEntry.matchKey($0.title) == key }) {
                let merged = NoteImport.merge(book, into: file.entries[index])
                file.entries[index] = merged.entry
                if !merged.changes.isEmpty { summary.updatedBooks += 1 }
            } else {
                var new = book
                new.promo = file.newArcChecklist.map { PromoTask(title: $0) }
                file.entries.append(new)
                summary.newBooks += 1
            }
        }
        for team in teams {
            let key = ArcEntry.matchKey(team.name)
            if let index = file.teams.firstIndex(where: { ArcEntry.matchKey($0.name) == key }) {
                if file.teams[index].author.isEmpty { file.teams[index].author = team.author }
                for post in team.posts where !file.teams[index].posts.contains(where: {
                    Calendar.current.isDate($0.date, inSameDayAs: post.date)
                        && $0.label.caseInsensitiveCompare(post.label) == .orderedSame
                }) {
                    file.teams[index].posts.append(post)
                    summary.newPosts += 1
                }
                NoteImport.add(team.links, to: &file.teams[index].links)
            } else {
                file.teams.append(team)
                summary.newTeams += 1
                summary.newPosts += team.posts.count
            }
        }
        for program in programs {
            let key = ArcEntry.matchKey(program.name)
            if let index = file.programs.firstIndex(where: { ArcEntry.matchKey($0.name) == key }) {
                if file.programs[index].postsPerMonth == 0 { file.programs[index].postsPerMonth = program.postsPerMonth }
                for post in program.posts where !file.programs[index].posts.contains(where: {
                    Calendar.current.isDate($0.date, inSameDayAs: post.date)
                        && $0.label.caseInsensitiveCompare(post.label) == .orderedSame
                }) {
                    file.programs[index].posts.append(post)
                    summary.newPosts += 1
                }
                NoteImport.add(program.links, to: &file.programs[index].links)
                if !program.notes.isEmpty, !file.programs[index].notes.contains(program.notes) {
                    file.programs[index].notes += (file.programs[index].notes.isEmpty ? "" : "\n") + program.notes
                }
            } else {
                file.programs.append(program)
                summary.newPrograms += 1
                summary.newPosts += program.posts.count
            }
        }
        NoteImport.add(myLinks, to: &file.myLinks)
        return summary
    }

    struct Summary: Sendable {
        var newBooks = 0
        var updatedBooks = 0
        var newTeams = 0
        var newPrograms = 0
        var newPosts = 0

        /// True when the notes had nothing that was not already here.
        var isNothing: Bool {
            newBooks + updatedBooks + newTeams + newPrograms + newPosts == 0
        }
    }

    private static func add(_ links: [ArcLink], to list: inout [ArcLink]) {
        for link in links where !list.contains(where: { $0.url == link.url }) {
            list.append(link)
        }
    }

    /// Fills in an entry from the note without overwriting anything she has
    /// set in the app, except a release date that was only words ("TBD")
    /// and is now a day.
    static func merge(_ book: ArcEntry, into entry: ArcEntry) -> (entry: ArcEntry, changes: [String]) {
        var entry = entry
        var changes: [String] = []
        if entry.author.isEmpty, !book.author.isEmpty {
            entry.author = book.author
            changes.append("author")
        }
        if !book.release.isEmpty, entry.release.isEmpty || (!entry.release.isExact && book.release.isExact) {
            entry.release = book.release
            changes.append("release date")
        }
        if entry.reviewBy == nil, let reviewBy = book.reviewBy {
            entry.reviewBy = reviewBy
            changes.append("review-by date")
        }
        if entry.coverArtist.isEmpty, !book.coverArtist.isEmpty {
            entry.coverArtist = book.coverArtist
            changes.append("cover artist")
        }
        let tropeKeys = Set(entry.tropes.map(ArcEntry.tropeKey))
        let newTropes = book.tropes.filter { !tropeKeys.contains(ArcEntry.tropeKey($0)) }
        if !newTropes.isEmpty {
            entry.tropes += newTropes
            changes.append(newTropes.count == 1 ? "1 trope" : "\(newTropes.count) tropes")
        }
        let newTags = book.hashtags.filter { tag in
            !entry.hashtags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
        }
        if !newTags.isEmpty {
            entry.hashtags += newTags
            changes.append(newTags.count == 1 ? "1 hashtag" : "\(newTags.count) hashtags")
        }
        if book.status == .finished, entry.status != .finished {
            entry.status = .finished
            changes.append("marked finished")
        }
        let before = entry.links.count
        add(book.links, to: &entry.links)
        if entry.links.count > before { changes.append("links") }
        if !book.notes.isEmpty, !entry.notes.contains(book.notes) {
            entry.notes += (entry.notes.isEmpty ? "" : "\n") + book.notes
            changes.append("notes")
        }
        return (entry, changes)
    }
}
