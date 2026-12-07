import Foundation

/// One advance reader copy she has taken on: the book, what she owes for
/// it, and everything she posts about it. Kept in the tracker's own file,
/// apart from the reading library (`TrackerStore`).
struct ArcEntry: Identifiable, Hashable, Sendable {
    let id: UUID
    var title: String
    var author: String
    var release: LooseDate
    /// When the author or publisher wants the review up, if they said.
    var reviewBy: Date?
    var status: ArcStatus
    var reviewPosted: Bool
    /// One per line, as she writes them, emoji and all.
    var tropes: [String]
    /// Each with its "#".
    var hashtags: [String]
    var coverArtist: String
    var links: [ArcLink]
    var pictures: [ArcPicture]
    /// Which picture is the cover. The first picture if not chosen.
    var coverPictureID: UUID?
    var notes: String
    var reviewDraft: String
    var promo: [PromoTask]
    /// The book in the reading library this ARC is, if she linked one.
    var linkedBookID: UUID?
    var addedAt: Date
    /// Fields written by a newer build, kept as they were.
    var extras: [String: JSONValue] = [:]

    init(id: UUID = UUID(), title: String, author: String = "", release: LooseDate = .none,
         reviewBy: Date? = nil, status: ArcStatus = .upcoming, reviewPosted: Bool = false,
         tropes: [String] = [], hashtags: [String] = [], coverArtist: String = "",
         links: [ArcLink] = [], pictures: [ArcPicture] = [], coverPictureID: UUID? = nil,
         notes: String = "", reviewDraft: String = "", promo: [PromoTask] = [],
         linkedBookID: UUID? = nil, addedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.author = author
        self.release = release
        self.reviewBy = reviewBy
        self.status = status
        self.reviewPosted = reviewPosted
        self.tropes = tropes
        self.hashtags = hashtags
        self.coverArtist = coverArtist
        self.links = links
        self.pictures = pictures
        self.coverPictureID = coverPictureID
        self.notes = notes
        self.reviewDraft = reviewDraft
        self.promo = promo
        self.linkedBookID = linkedBookID
        self.addedAt = addedAt
    }

    var cover: ArcPicture? {
        pictures.first { $0.id == coverPictureID } ?? pictures.first
    }

    /// Where the entry is, as one choice: the status, with "review posted"
    /// as the last step.
    var stage: ArcStage {
        get {
            if reviewPosted { return .posted }
            switch status {
            case .upcoming: return .upcoming
            case .reading: return .reading
            case .finished: return .finished
            }
        }
        set {
            reviewPosted = newValue == .posted
            switch newValue {
            case .upcoming: status = .upcoming
            case .reading: status = .reading
            case .finished, .posted: status = .finished
            }
        }
    }

    var openPromoCount: Int { promo.filter { !$0.done }.count }

    /// Everything posted and the review is up.
    var isDone: Bool { reviewPosted && nextDue() == nil }

    /// What she owes next for this book and when. Until the review is up
    /// that is the review (by its review-by date, else the release date).
    /// After that only a promo step with a date of its own keeps the book
    /// out of "done".
    func nextDue() -> Due? {
        if !reviewPosted {
            if let reviewBy { return Due(date: reviewBy, kind: .review, approximate: false) }
            if let date = release.sortDate {
                return Due(date: date, kind: .release, approximate: !release.isExact)
            }
            return nil
        }
        let dated = promo.filter { !$0.done && $0.date != nil }.sorted { $0.date! < $1.date! }
        if let first = dated.first, let date = first.date {
            return Due(date: date, kind: .promo(first.title), approximate: false)
        }
        return nil
    }

    struct Due: Hashable {
        enum Kind: Hashable {
            case review
            case release
            case promo(String)
        }
        let date: Date
        let kind: Kind
        /// From words like "Summer of 2027": good for sorting, not for
        /// counting days.
        let approximate: Bool
    }

    /// Matches the same book across imports: case, accents, spaces,
    /// punctuation and emoji do not count.
    static func matchKey(_ title: String) -> String {
        let folded = title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(String.UnicodeScalarView(folded.unicodeScalars.filter {
            $0.properties.isAlphabetic || $0.properties.numericType != nil
        }))
    }

    /// The post-ready block, in the shape she writes it in her notes.
    var caption: String {
        var lines = [title.trimmingCharacters(in: .whitespaces)]
        if let releaseText = release.captionText { lines.append("Releases \(releaseText)") }
        if !author.isEmpty { lines.append("Author \(author)") }
        if !coverArtist.isEmpty { lines.append("Artist of cover \(coverArtist)") }
        if !tropes.isEmpty {
            lines.append("Tropes")
            lines.append(contentsOf: tropes)
        }
        if !hashtags.isEmpty { lines.append(hashtagLine) }
        return lines.joined(separator: "\n")
    }

    var hashtagLine: String { hashtags.joined(separator: " ") }

    /// A trope without its emoji or bullet, lowercased, for filtering:
    /// "🖤Forced proximity" and "Forced proximity" are the same trope.
    static func tropeKey(_ trope: String) -> String {
        tropePlain(trope).lowercased()
    }

    /// A trope as plain words, for the filter menu.
    static func tropePlain(_ trope: String) -> String {
        // Emoji carry invisible variation selectors, which count as marks,
        // so this looks for the first letter or digit itself.
        let scalars = trope.unicodeScalars.drop { !($0.properties.isAlphabetic || $0.properties.numericType != nil) }
        return String(String.UnicodeScalarView(scalars))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Hashtags from whatever she typed: "#a #b", "a, b", "#a#b".
    static func hashtags(in text: String) -> [String] {
        var result: [String] = []
        for piece in text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "#" }) {
            let word = piece.filter { $0.isLetter || $0.isNumber || $0 == "_" }
            guard !word.isEmpty else { continue }
            let tag = "#" + word
            if !result.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                result.append(tag)
            }
        }
        return result
    }
}

enum ArcStatus: String, Codable, CaseIterable, Sendable {
    case upcoming, reading, finished
}

/// The four steps shown in the list: the status plus "review posted".
enum ArcStage: String, CaseIterable, Identifiable, Sendable {
    case upcoming, reading, finished, posted

    var id: String { rawValue }

    var label: String {
        switch self {
        case .upcoming: return "Upcoming"
        case .reading: return "Reading"
        case .finished: return "Finished"
        case .posted: return "Review posted"
        }
    }

    var shortLabel: String { self == .posted ? "Posted" : label }

    var symbol: String {
        switch self {
        case .upcoming: return "calendar"
        case .reading: return "book"
        case .finished: return "checkmark.circle"
        case .posted: return "checkmark.seal.fill"
        }
    }

    /// The step after this one, for the one-swipe "next" action.
    var next: ArcStage? {
        switch self {
        case .upcoming: return .reading
        case .reading: return .finished
        case .finished: return .posted
        case .posted: return nil
        }
    }
}

/// A date as she wrote it. Release dates are often not dates yet ("TBD",
/// "Summer of 2027"), so the words are always kept, and `date` is set when
/// the exact day is known.
struct LooseDate: Hashable, Sendable {
    var date: Date?
    var text: String
    var extras: [String: JSONValue] = [:]

    static let none = LooseDate(date: nil, text: "")

    init(date: Date?, text: String) {
        self.date = date
        self.text = text
    }

    /// Reads the day out of the words when they name one.
    init(text: String, now: Date = Date()) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = trimmed
        self.date = LooseDate.exactDay(in: trimmed, now: now)
    }

    var isEmpty: Bool { date == nil && text.trimmingCharacters(in: .whitespaces).isEmpty }
    var isExact: Bool { date != nil }

    /// For sorting: the exact day, or a day in the middle of what the words
    /// describe ("Summer of 2027" sorts as mid July 2027). Nil for "TBD".
    var sortDate: Date? {
        date ?? LooseDate.approximateDay(in: text)
    }

    /// For the screen: "Jan 19, 2027", or her words.
    var display: String? {
        if let date { return date.formatted(.dateTime.month(.abbreviated).day().year()) }
        let words = text.trimmingCharacters(in: .whitespaces)
        return words.isEmpty ? nil : words
    }

    /// For a caption: her own words when they say the same day, otherwise
    /// the day written out the way she writes it ("January 12 2027").
    var captionText: String? {
        let words = text.trimmingCharacters(in: .whitespaces)
        guard let date else { return words.isEmpty ? nil : words }
        if !words.isEmpty, let parsed = LooseDate.exactDay(in: words),
           Calendar.current.isDate(parsed, inSameDayAs: date) {
            return words
        }
        return LooseDate.writtenOut.string(from: date)
    }

    private static let writtenOut: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMMM d yyyy"
        return formatter
    }()

    private static let withYear = ["MMMM d yyyy", "MMM d yyyy", "d MMMM yyyy", "d MMM yyyy",
                                   "M/d/yyyy", "M/d/yy", "yyyy-MM-dd", "M-d-yyyy", "M.d.yyyy"]
    private static let withoutYear = ["MMMM d", "MMM d", "d MMMM", "d MMM", "M/d"]

    private static let formatters: [String: DateFormatter] = {
        var all: [String: DateFormatter] = [:]
        for format in withYear + withoutYear {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            formatter.isLenient = false
            all[format] = formatter
        }
        return all
    }()

    /// The words with the noise taken out: "January 19th, 2027" becomes
    /// "January 19 2027", "the 3rd of May" becomes "3 May".
    private static func tidy(_ text: String) -> String {
        var words = text.replacingOccurrences(of: #"(\d+)(st|nd|rd|th)\b"#, with: "$1", options: [.regularExpression, .caseInsensitive])
        words = words.replacingOccurrences(of: #"\b(the|of|on)\b"#, with: " ", options: [.regularExpression, .caseInsensitive])
        words = words.replacingOccurrences(of: ",", with: " ")
        words = words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // en_US_POSIX month names are matched in their usual capitals.
        return words.capitalized
    }

    /// The exact day the words name, if they name one. A day with no year
    /// ("12/14") is taken in whichever year puts it nearest to `now`.
    static func exactDay(in text: String, now: Date = Date()) -> Date? {
        let words = tidy(text)
        guard !words.isEmpty, words.rangeOfCharacter(from: .decimalDigits) != nil else { return nil }
        let calendar = Calendar.current
        for format in withYear {
            if let date = formatters[format]?.date(from: words) {
                return calendar.startOfDay(for: date)
            }
        }
        for format in withoutYear {
            if let date = formatters[format]?.date(from: words) {
                let parts = calendar.dateComponents([.month, .day], from: date)
                return nearest(month: parts.month ?? 1, day: parts.day ?? 1, to: now)
            }
        }
        return nil
    }

    /// The month and day in the year before, this year or the next,
    /// whichever is nearest to `now`.
    static func nearest(month: Int, day: Int, to now: Date) -> Date? {
        let calendar = Calendar.current
        let year = calendar.component(.year, from: now)
        let candidates = [year - 1, year, year + 1].compactMap {
            calendar.date(from: DateComponents(year: $0, month: month, day: day))
        }
        return candidates.min { abs($0.timeIntervalSince(now)) < abs($1.timeIntervalSince(now)) }
    }

    private static let months = ["january", "february", "march", "april", "may", "june", "july",
                                 "august", "september", "october", "november", "december"]

    /// A day for sorting words that do not name a day: a season, a month,
    /// "early 2027", a quarter, a year. Nil for "TBD" and the like.
    static func approximateDay(in text: String) -> Date? {
        if let exact = exactDay(in: text) { return exact }
        let lower = text.lowercased()
        guard let yearRange = lower.range(of: #"\b(20\d\d)\b"#, options: .regularExpression),
              let year = Int(lower[yearRange]) else { return nil }
        func day(_ month: Int, _ day: Int) -> Date? {
            Calendar.current.date(from: DateComponents(year: year, month: month, day: day))
        }
        for (index, name) in months.enumerated() where lower.contains(name) || lower.contains(String(name.prefix(3)) + " ") {
            return day(index + 1, 15)
        }
        let seasons: [(String, Int)] = [("spring", 4), ("summer", 7), ("fall", 10), ("autumn", 10), ("winter", 1)]
        for (name, month) in seasons where lower.contains(name) { return day(month, 15) }
        if let quarter = lower.range(of: #"q([1-4])"#, options: .regularExpression),
           let number = Int(lower[quarter].dropFirst()) {
            return day(number * 3 - 1, 15)
        }
        if lower.contains("early") || lower.contains("beginning") { return day(2, 15) }
        if lower.contains("mid") { return day(6, 30) }
        if lower.contains("late") || lower.contains("end") { return day(11, 15) }
        return day(7, 1)
    }
}

/// A link with what it is: "Goodreads", "Instagram", "Author's TikTok".
struct ArcLink: Identifiable, Hashable, Sendable {
    let id: UUID
    var label: String
    var url: String
    var extras: [String: JSONValue] = [:]

    init(id: UUID = UUID(), label: String, url: String) {
        self.id = id
        self.label = label
        self.url = url
    }

    /// The address as a link that opens, adding "https://" if she left it off.
    var openable: URL? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }
        let full = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: full), url.host != nil else { return nil }
        return url
    }

    /// A name for a pasted address: "Goodreads" for a goodreads.com link.
    static func label(for url: String) -> String {
        let host = (URL(string: url.trimmingCharacters(in: .whitespaces))?.host ?? url).lowercased()
        let known: [(String, String)] = [
            ("goodreads", "Goodreads"), ("instagram", "Instagram"), ("amazon", "Amazon"),
            ("amzn", "Amazon"), ("tiktok", "TikTok"), ("facebook", "Facebook"),
            ("threads", "Threads"), ("bookfunnel", "BookFunnel"), ("netgalley", "NetGalley"),
            ("storygraph", "StoryGraph"), ("bsky", "Bluesky"), ("youtube", "YouTube"),
            ("x.com", "X"), ("twitter", "X"), ("linktr", "Linktree"),
            ("booksirens", "BookSirens"), ("booksprout", "Booksprout"), ("bookbub", "BookBub"),
            ("edelweiss", "Edelweiss"),
        ]
        if let match = known.first(where: { host.contains($0.0) }) { return match.1 }
        let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return bare.isEmpty ? "Link" : bare
    }

    /// Kinds offered when adding a link.
    static let suggestions = ["Goodreads", "Instagram", "Amazon", "TikTok", "Author's page"]
}

/// One step of promoting a book: a post, a review on a site.
struct PromoTask: Identifiable, Hashable, Sendable {
    let id: UUID
    var title: String
    var done: Bool
    /// When it is planned for, if it has a day.
    var date: Date?
    var extras: [String: JSONValue] = [:]

    init(id: UUID = UUID(), title: String, done: Bool = false, date: Date? = nil) {
        self.id = id
        self.title = title
        self.done = done
        self.date = date
    }

    /// What a new ARC's checklist starts with, until she changes it.
    static let standard = [
        "Cover reveal post",
        "Review on Goodreads",
        "Review on Amazon",
        "Review post on Instagram",
        "Release day post",
    ]
}

/// A picture kept for a book: the cover, art, a photo for a post. The image
/// itself is a file in the tracker's Pictures folder (`TrackerPictures`).
struct ArcPicture: Identifiable, Hashable, Sendable {
    let id: UUID
    var addedAt: Date
    var extras: [String: JSONValue] = [:]

    init(id: UUID = UUID(), addedAt: Date = Date()) {
        self.id = id
        self.addedAt = addedAt
    }
}

// MARK: - Reading and writing

extension ArcEntry: Codable {
    init(from decoder: Decoder) throws {
        let read = try FieldReader(decoder)
        id = read("id", UUID())
        title = read("title", "")
        author = read("author", "")
        release = read("release", LooseDate.none)
        reviewBy = read.optional("reviewBy")
        status = read("status", ArcStatus.upcoming)
        reviewPosted = read("reviewPosted", false)
        tropes = read("tropes", [String]())
        hashtags = read("hashtags", [String]())
        coverArtist = read("coverArtist", "")
        links = read.list("links")
        pictures = read.list("pictures")
        coverPictureID = read.optional("coverPictureID")
        notes = read("notes", "")
        reviewDraft = read("reviewDraft", "")
        promo = read.list("promo")
        linkedBookID = read.optional("linkedBookID")
        addedAt = read("addedAt", Date())
        extras = read.leftovers()
    }

    func encode(to encoder: Encoder) throws {
        var write = try FieldWriter(encoder, extras: extras)
        try write("id", id)
        try write("title", title)
        try write("author", author)
        try write("release", release)
        try write.optional("reviewBy", reviewBy)
        try write("status", status)
        try write("reviewPosted", reviewPosted)
        try write("tropes", tropes)
        try write("hashtags", hashtags)
        try write("coverArtist", coverArtist)
        try write("links", links)
        try write("pictures", pictures)
        try write.optional("coverPictureID", coverPictureID)
        try write("notes", notes)
        try write("reviewDraft", reviewDraft)
        try write("promo", promo)
        try write.optional("linkedBookID", linkedBookID)
        try write("addedAt", addedAt)
    }
}

extension LooseDate: Codable {
    init(from decoder: Decoder) throws {
        let read = try FieldReader(decoder)
        date = read.optional("date")
        text = read("text", "")
        extras = read.leftovers()
    }

    func encode(to encoder: Encoder) throws {
        var write = try FieldWriter(encoder, extras: extras)
        try write.optional("date", date)
        try write("text", text)
    }
}

extension ArcLink: Codable {
    init(from decoder: Decoder) throws {
        let read = try FieldReader(decoder)
        id = read("id", UUID())
        label = read("label", "")
        url = read("url", "")
        extras = read.leftovers()
    }

    func encode(to encoder: Encoder) throws {
        var write = try FieldWriter(encoder, extras: extras)
        try write("id", id)
        try write("label", label)
        try write("url", url)
    }
}

extension PromoTask: Codable {
    init(from decoder: Decoder) throws {
        let read = try FieldReader(decoder)
        id = read("id", UUID())
        title = read("title", "")
        done = read("done", false)
        date = read.optional("date")
        extras = read.leftovers()
    }

    func encode(to encoder: Encoder) throws {
        var write = try FieldWriter(encoder, extras: extras)
        try write("id", id)
        try write("title", title)
        try write("done", done)
        try write.optional("date", date)
    }
}

extension ArcPicture: Codable {
    init(from decoder: Decoder) throws {
        let read = try FieldReader(decoder)
        id = read("id", UUID())
        addedAt = read("addedAt", Date())
        extras = read.leftovers()
    }

    func encode(to encoder: Encoder) throws {
        var write = try FieldWriter(encoder, extras: extras)
        try write("id", id)
        try write("addedAt", addedAt)
    }
}
