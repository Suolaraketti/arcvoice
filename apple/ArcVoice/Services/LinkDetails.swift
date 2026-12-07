import Foundation

/// What a web page says about a book: its title, author, cover, release
/// date and description. Read from three places pages already fill in for
/// other apps, most trustworthy first:
///
/// 1. The book data stores and Goodreads write for search engines (a
///    `<script type="application/ld+json">` block describing a Book or a
///    Product).
/// 2. The tags that make a link show a picture and a title when it is sent
///    in Messages (`og:title`, `og:image`, `twitter:description`).
/// 3. The page's own title, which needs the most tidying: "Ember Court by
///    Jane Doe | Goodreads", "Amazon.com: Ember Court eBook : Doe, Jane:
///    Kindle Store".
///
/// `read` only looks at the text it is given, so it is checked against
/// saved pages; `LinkLookup` does the fetching.
struct LinkDetails: Hashable, Sendable {
    var title = ""
    var author = ""
    /// "The Empyrean, #1", taken off the end of the title.
    var series = ""
    var release: LooseDate = .none
    /// Plain text, without the page's markup.
    var description = ""
    /// Found in the description, each with its "#".
    var hashtags: [String] = []
    var isbn = ""
    var imageURL: URL?
    /// What the site calls itself ("Goodreads", "Jane Doe Books"), if it says.
    var siteName = ""

    /// Nothing worth showing: a login wall, a "just a moment" check, an
    /// empty page.
    var isEmpty: Bool {
        title.isEmpty && author.isEmpty && imageURL == nil && description.isEmpty && release.isEmpty
    }

    // MARK: - Reading a page

    /// Everything the page says about the book. `page` is where the page
    /// ended up after any redirects; relative picture links are taken from it.
    static func read(_ html: String, from page: URL, now: Date = Date()) -> LinkDetails {
        let host = (page.host ?? "").lowercased()
        let social = isSocial(host)
        let parts = Parts(html)
        var details = LinkDetails()
        details.siteName = clean(parts.meta["og:site_name"] ?? parts.meta["application-name"] ?? "")
        if details.siteName.count > 40 { details.siteName = "" }

        let book = parts.books.first
        let rawTitle = [book?.name, parts.meta["og:title"], parts.meta["twitter:title"], parts.title]
            .compactMap { $0 }.map(clean).first { !$0.isEmpty } ?? ""
        let rawDescription = [book?.description, parts.meta["og:description"],
                              parts.meta["twitter:description"], parts.meta["description"]]
            .compactMap { $0 }.map(clean).first { !$0.isEmpty } ?? ""

        if social {
            // A post's title is "Jane on Instagram: …", not a book. The
            // caption is the useful part, and may name the book and its tags.
            details.description = caption(rawDescription.isEmpty ? rawTitle : rawDescription)
        } else {
            details.author = book?.author ?? metaAuthor(parts.meta) ?? ""
            let cleaned = cleanTitle(rawTitle, host: host, siteName: details.siteName, knownAuthor: details.author)
            details.title = cleaned.title
            details.series = cleaned.series
            if details.author.isEmpty { details.author = cleaned.author }
            details.description = tidyDescription(rawDescription, host: host)
            if let isbn = book?.isbn ?? parts.meta["books:isbn"] ?? parts.meta["book:isbn"] ?? cleaned.isbn {
                details.isbn = isbn.filter { $0.isNumber || $0 == "X" || $0 == "x" }
            }
        }
        details.author = cleanAuthor(details.author)
        if isJunk(details.title) { details.title = "" }
        if isJunkDescription(details.description) { details.description = "" }
        // Amazon's description is sometimes only the title again.
        let descriptionKey = ArcEntry.matchKey(details.description)
        if !descriptionKey.isEmpty, descriptionKey.count < 120,
           ArcEntry.matchKey(rawTitle).contains(descriptionKey)
            || descriptionKey == ArcEntry.matchKey(details.title + details.series) {
            details.description = ""
        }

        // The cover: the book data's own picture first, then the preview picture.
        let imageLinks = [book?.image, parts.meta["og:image:secure_url"], parts.meta["og:image"],
                          parts.meta["og:image:url"], parts.meta["twitter:image"], parts.meta["twitter:image:src"],
                          parts.imageSource, host.contains("amazon") ? amazonCover(html) : nil]
        details.imageURL = imageLinks.compactMap { $0 }.lazy
            .compactMap { link -> URL? in
                let trimmed = decodeEntities(link).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("data:") else { return nil }
                guard let url = URL(string: trimmed, relativeTo: page)?.absoluteURL,
                      ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else { return nil }
                return url
            }.first

        details.release = releaseDate(book: book, meta: parts.meta, description: details.description,
                                      html: html, now: now)
        details.hashtags = hashtags(in: details.description)
        if details.description.count > 2000 {
            details.description = shortened(details.description, to: 2000)
        }
        return details
    }

    // MARK: - The pieces of a page

    /// The tags, title and book data of a page, pulled out once.
    private struct Parts {
        /// Keyed by the tag's `property` or `name`, lowercased. The first
        /// tag of each wins, as it does for the apps that read them.
        var meta: [String: String] = [:]
        var title = ""
        /// `<link rel="image_src">`, an older way of naming the picture.
        var imageSource: String?
        var books: [BookData] = []

        init(_ html: String) {
            // The tags belong in the head; a page without one is read whole.
            let headEnd = html.range(of: "</head>", options: .caseInsensitive)?.lowerBound ?? html.endIndex
            let head = String(html[..<headEnd])
            for match in LinkDetails.matches(Pattern.meta, in: head) {
                let attributes = LinkDetails.attributes(match[0] ?? "")
                guard let key = (attributes["property"] ?? attributes["name"])?.lowercased(),
                      let content = attributes["content"], meta[key] == nil,
                      !content.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                meta[key] = content
            }
            title = LinkDetails.matches(Pattern.title, in: head).first?[1] ?? ""
            for match in LinkDetails.matches(Pattern.link, in: head) {
                let attributes = LinkDetails.attributes(match[0] ?? "")
                if attributes["rel"]?.lowercased() == "image_src", let href = attributes["href"] {
                    imageSource = href
                    break
                }
            }
            var found: [BookData] = []
            for match in LinkDetails.matches(Pattern.jsonLD, in: html) {
                guard var text = match[1] else { continue }
                text = text.replacingOccurrences(of: "<!--", with: "").replacingOccurrences(of: "-->", with: "")
                guard let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                else { continue }
                BookData.collect(json, into: &found)
            }
            // A Book says more than a Product does.
            books = found.filter(\.isBook) + found.filter { !$0.isBook }
        }
    }

    /// A Book or Product described for search engines.
    private struct BookData {
        var isBook = false
        var name: String?
        var author: String?
        var datePublished: String?
        var image: String?
        var description: String?
        var isbn: String?

        static func collect(_ value: Any, into found: inout [BookData]) {
            if let array = value as? [Any] {
                for item in array { collect(item, into: &found) }
                return
            }
            guard let object = value as? [String: Any] else { return }
            let types = (object["@type"] as? [Any] ?? [object["@type"] as Any])
                .compactMap { $0 as? String }
                .map { $0.split(separator: "/").last.map(String.init) ?? $0 }
                .map { $0.replacingOccurrences(of: "schema:", with: "") }
            if types.contains("Book") || types.contains("Product") {
                var book = BookData()
                book.isBook = types.contains("Book")
                book.name = object["name"] as? String
                book.author = names(object["author"])
                book.description = object["description"] as? String
                book.image = imageLink(object["image"])
                book.isbn = object["isbn"] as? String
                book.datePublished = object["datePublished"] as? String
                // Goodreads and publishers put an edition's details under
                // "workExample".
                let editions = (object["workExample"] as? [Any]) ?? [object["workExample"] as Any]
                for case let edition as [String: Any] in editions {
                    book.datePublished = book.datePublished ?? edition["datePublished"] as? String
                    book.isbn = book.isbn ?? edition["isbn"] as? String
                }
                if book.name?.isEmpty == false { found.append(book) }
            }
            for key in ["@graph", "mainEntity", "itemListElement", "item"] {
                if let inner = object[key] { collect(inner, into: &found) }
            }
        }

        /// "Jane Doe", or "Jane Doe & Sam Lee": from a name, a person, or a list of either.
        private static func names(_ value: Any?) -> String? {
            let list = (value as? [Any]) ?? [value as Any]
            let names = list.compactMap { item -> String? in
                if let name = item as? String { return name }
                return (item as? [String: Any])?["name"] as? String
            }
            .map(LinkDetails.clean).filter { !$0.isEmpty && !$0.contains("://") }
            return names.isEmpty ? nil : names.joined(separator: " & ")
        }

        private static func imageLink(_ value: Any?) -> String? {
            if let link = value as? String { return link }
            if let list = value as? [Any] { return list.lazy.compactMap { imageLink($0) }.first }
            if let object = value as? [String: Any] {
                return (object["url"] as? String) ?? (object["contentUrl"] as? String)
            }
            return nil
        }
    }

    private enum Pattern {
        static let meta = regex(#"<meta\b[^>]*>"#)
        static let link = regex(#"<link\b[^>]*>"#)
        static let image = regex(#"<img\b[^>]*>"#)
        static let title = regex(#"<title\b[^>]*>([\s\S]*?)</title>"#)
        static let jsonLD = regex(#"<script\b[^>]*application/ld\+json[^>]*>([\s\S]*?)</script>"#)
        static let attribute = regex(#"([^\s=/>"']+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>"']+))"#)
        static let tag = regex(#"<[^>]+>"#)
        static let scriptOrStyle = regex(#"<(script|style|noscript|svg)\b[\s\S]*?</\1>"#)
        static let unclosedScript = regex(#"<(?:script|style)\b[\s\S]*$"#)
        static let hashtag = regex(#"(?<![\p{L}\p{N}_&/#])#([\p{L}\p{N}_]*\p{L}[\p{L}\p{N}_]*)"#)

        private static let month = #"(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?"#
        /// A day: "March 4, 2026", "4th March 2026", "3/4/26", "2026-03-04".
        static let exactDay = #"(?:\#(month)\s+\d{1,2}(?:st|nd|rd|th)?,?\s+\d{4}|\d{1,2}(?:st|nd|rd|th)?\s+(?:of\s+)?\#(month),?\s+\d{4}|\d{4}-\d{2}-\d{2}|\d{1,2}/\d{1,2}/\d{2,4})"#
        /// Words for a time that is not a day yet: "March 2026", "Summer 2027".
        static let looseDay = #"(?:\#(month),?\s+\d{4}|(?:early\s+|mid\s+|late\s+)?(?:spring|summer|fall|autumn|winter)\s+(?:of\s+)?\d{4})"#
        static let anyDay = regex(#"\b\#(exactDay)\b"#)
        /// A date after words that say it is the release.
        static let release = regex(#"\b(?:expected publication|first published|published|publication date|publishing|publishes|release date|releases|releasing|release day|release|coming|out|available|pub date|pub day|launches|launching)\b(?:\s+on|\s+in)?[\s:\-–—]*(\#(exactDay)|\#(looseDay))\b"#)

        static func regex(_ pattern: String) -> NSRegularExpression {
            // The patterns are fixed, so a mistake shows on the first test run.
            try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        }
    }

    /// Each match's whole text and capture groups.
    private static func matches(_ regex: NSRegularExpression, in text: String) -> [[String?]] {
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { match in
            (0..<match.numberOfRanges).map { group in
                Range(match.range(at: group), in: text).map { String(text[$0]) }
            }
        }
    }

    /// A tag's attributes, names lowercased, values decoded.
    private static func attributes(_ tag: String) -> [String: String] {
        var result: [String: String] = [:]
        for match in matches(Pattern.attribute, in: tag) {
            guard let name = match[1]?.lowercased() else { continue }
            let value = match[2] ?? match[3] ?? match[4] ?? ""
            if result[name] == nil { result[name] = value }
        }
        return result
    }

    // MARK: - Titles

    private static let bookSites = ["goodreads", "booksirens", "booksprout", "storygraph", "bookbub",
                                    "barnesandnoble", "bookshop", "netgalley", "edelweiss", "kobo"]

    private static func isSocial(_ host: String) -> Bool {
        ["instagram.", "facebook.", "fb.com", "tiktok.", "threads.", "twitter.", "x.com", "bsky."]
            .contains { host.contains($0) }
    }

    /// Titles that are the site talking, not a book.
    private static func isJunk(_ title: String) -> Bool {
        let key = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let junk: Set<String> = [
            "instagram", "login • instagram", "log in", "login", "sign in", "sign up", "just a moment",
            "attention required! | cloudflare", "attention required", "access denied", "robot check",
            "amazon.com", "amazon", "page not found", "not found", "404", "403 forbidden", "forbidden", "error",
            "home", "welcome", "books", "about", "shop", "blog", "news", "facebook", "log into facebook",
            "goodreads", "untitled", "google forms", "tiktok - make your day", "x", "bluesky",
        ]
        return key.isEmpty || junk.contains(key) || key.hasPrefix("404 ") || key.hasPrefix("page not found")
    }

    /// What a sign-in page or an app's own blurb says about itself.
    private static func isJunkDescription(_ text: String) -> Bool {
        let lower = text.lowercased()
        let junk = ["create an account or log in", "log in to", "log into", "sign up for instagram", "welcome back to instagram",
                    "see instagram photos and videos", "see posts, photos and more on facebook", "make your day",
                    "please enable javascript", "enable cookies", "checking your browser", "verify you are human"]
        return junk.contains { lower.hasPrefix($0) || lower.contains($0) && lower.count < 200 }
    }

    struct CleanTitle: Equatable {
        var title: String
        var author = ""
        var series = ""
        var isbn: String?
    }

    /// A page's title as just the book's title, with the author, series or
    /// ISBN it carried taken off.
    static func cleanTitle(_ raw: String, host: String, siteName: String = "", knownAuthor: String = "") -> CleanTitle {
        var result = CleanTitle(title: clean(raw))
        if host.contains("amazon") || result.title.range(of: #"amazon\.[a-z.]+\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil {
            amazon(&result)
        }
        result.title = withoutSiteName(result.title, host: host, siteName: siteName)

        // "ARC sign-up: Ember Court", "Ember Court ARC Team Application".
        var markedAsArc = false
        let arcPrefix = #"^(?:arc (?:sign[- ]?ups?|applications?|requests?|team|reader team|form)|arcs?|advance reader cop(?:y|ies)|cover reveal|pre-?order)(?:\s+(?:for|form for))?\s*[:|\-–—]?\s+"#
        let arcSuffix = #"\s*[:|\-–—]?\s*(?:arcs?|arc (?:sign[- ]?ups?|applications?|requests?|team(?: application)?|reader team|form))$"#
        for pattern in [arcPrefix, arcSuffix] {
            let stripped = result.title.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
            if stripped != result.title, !stripped.isEmpty {
                result.title = stripped
                markedAsArc = true
            }
        }

        // "Ember Court by Jane Doe": only trusted where it is the way the
        // site writes titles, or the name is one the page gave already or
        // the site is named after, so "Stand by Me" stays whole.
        if let by = result.title.range(of: " by ", options: [.caseInsensitive, .backwards]) {
            let before = String(result.title[..<by.lowerBound]).trimmingCharacters(in: .whitespaces)
            let after = String(result.title[by.upperBound...]).trimmingCharacters(in: .whitespaces)
            let nameKey = ArcEntry.matchKey(after)
            let trusted = bookSites.contains { host.contains($0) } || markedAsArc
                || (!knownAuthor.isEmpty && nameKey == ArcEntry.matchKey(knownAuthor))
                || (nameKey.count >= 4 && ArcEntry.matchKey(host).contains(nameKey))
                || (nameKey.count >= 4 && ArcEntry.matchKey(siteName).contains(nameKey))
            if trusted, !before.isEmpty, looksLikeName(after) {
                result.title = before
                if result.author.isEmpty { result.author = after }
            }
        }

        // "Fourth Wing (Standard Edition)", "Ember Court (Special Edition)".
        let edition = #"\s*\((?:[^()]*\s)?edition\)\s*$"#
        result.title = result.title.replacingOccurrences(of: edition, with: "", options: [.regularExpression, .caseInsensitive])
        // "Fourth Wing (The Empyrean, #1)", "Ember Court (Ember Court Book 1)".
        let seriesPattern = #"\s*\(([^()]*?(?:#\s*\d+(?:\.\d+)?|\b(?:book|volume|vol\.?|part|novella)\s+(?:\d+|one|two|three|four|five|six|seven|eight|nine|ten)|,\s*\d+(?:\.\d+)?))\)\s*$"#
        if let range = result.title.range(of: seriesPattern, options: [.regularExpression, .caseInsensitive]) {
            let inside = result.title[range].trimmingCharacters(in: .whitespaces).dropFirst().dropLast()
            let title = String(result.title[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !title.isEmpty {
                result.series = String(inside).trimmingCharacters(in: .whitespaces)
                result.title = title
            }
        }
        result.title = result.title
            .replacingOccurrences(of: edition, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s*[:(]\s*a novel\)?\s*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'‘’ ").union(.whitespaces))
        result.author = cleanAuthor(result.author)
        return result
    }

    /// Amazon's titles, in the shapes it uses:
    ///
    ///     Amazon.com: Ember Court eBook : Doe, Jane: Kindle Store
    ///     Amazon.com: Ember Court: 9781234567897: Doe, Jane: Books
    ///     Ember Court: Doe, Jane: 9781234567897: Amazon.com: Books
    ///     Ember Court - Kindle edition by Doe, Jane. Romance Kindle eBooks @ Amazon.com.
    private static func amazon(_ result: inout CleanTitle) {
        var text = result.title
        let hadPrefix = text.range(of: #"^amazon\.[a-z.]+\s*:\s*"#, options: [.regularExpression, .caseInsensitive]) != nil
        text = text.replacingOccurrences(of: #"^amazon\.[a-z.]+\s*:\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
        if let match = text.range(of: #"\s+-\s+(?:kindle|audible|audiobook|paperback|hardcover)\s+edition\s+by\s+"#,
                                  options: [.regularExpression, .caseInsensitive]) {
            result.title = String(text[..<match.lowerBound])
            let rest = String(text[match.upperBound...])
            // The author runs to the first ". " ("Doe, Jane. Romance Kindle eBooks").
            result.author = rest.components(separatedBy: ". ").first ?? rest
            return
        }
        text = text.replacingOccurrences(
            of: #"(?:\s*:\s*(?:amazon\.[a-z.]+|books|kindle store|kindle ebooks|audible books & originals|audible audiobooks))+\s*\.?$"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        if let match = text.range(of: #"\s+(?:ebook|kindle edition)\s*:\s*"#, options: [.regularExpression, .caseInsensitive]) {
            result.title = String(text[..<match.lowerBound])
            result.author = String(text[match.upperBound...])
            return
        }
        let pieces = text.components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespaces) }
        if let index = pieces.firstIndex(where: isISBN) {
            result.isbn = pieces[index]
            if hadPrefix, index + 1 < pieces.count, index > 0 {
                result.title = pieces[..<index].joined(separator: ": ")
                result.author = pieces[index + 1]
            } else if index >= 2 {
                result.title = pieces[..<(index - 1)].joined(separator: ": ")
                result.author = pieces[index - 1]
            } else {
                result.title = pieces[..<index].joined(separator: ": ")
            }
            return
        }
        // "Amazon.com: Ember Court: Doe, Jane": the author written surname first.
        if pieces.count >= 2, let last = pieces.last,
           last.range(of: #"^\p{Lu}[^,]*,\s+\p{Lu}[^,]*$"#, options: .regularExpression) != nil {
            result.title = pieces.dropLast().joined(separator: ": ")
            result.author = last
            return
        }
        result.title = text
            .replacingOccurrences(of: #"\s*\(?(?:ebook|kindle edition|paperback|hardcover)\)?$"#, with: "",
                                  options: [.regularExpression, .caseInsensitive])
    }

    /// Amazon shows the cover as a plain picture on the page rather than
    /// naming it for link previews.
    private static func amazonCover(_ html: String) -> String? {
        let ids: Set<String> = ["landingimage", "imgblkfront", "ebooksimgblkfront", "main-image"]
        for match in matches(Pattern.image, in: html) {
            let attributes = attributes(match[0] ?? "")
            guard let id = attributes["id"]?.lowercased(), ids.contains(id) else { continue }
            if let large = attributes["data-old-hires"], !large.isEmpty { return large }
            // {"https://…/cover._SY466_.jpg":[466,305], …}: the largest.
            if let sizes = attributes["data-a-dynamic-image"],
               let data = decodeEntities(sizes).data(using: .utf8),
               let choices = try? JSONSerialization.jsonObject(with: data) as? [String: [Int]],
               let best = choices.max(by: { ($0.value.first ?? 0) < ($1.value.first ?? 0) }) {
                return best.key
            }
            if let source = attributes["src"], !source.hasPrefix("data:") { return source }
        }
        return nil
    }

    private static func isISBN(_ text: String) -> Bool {
        let digits = text.filter { $0.isNumber || $0 == "X" || $0 == "x" }
        return (digits.count == 10 || digits.count == 13)
            && text.allSatisfy { $0.isNumber || $0 == "-" || $0 == "X" || $0 == "x" }
    }

    /// The title without " | Goodreads", " – Jane Doe Books" and the like.
    private static func withoutSiteName(_ title: String, host: String, siteName: String) -> String {
        let hostWords = host.split(separator: ".").filter { !["www", "com", "co", "uk", "net", "org", "ca", "au", "m"].contains($0) }
        let hostKey = ArcEntry.matchKey(hostWords.joined())
        let siteKey = ArcEntry.matchKey(siteName)
        func isSite(_ piece: String) -> Bool {
            let key = ArcEntry.matchKey(piece)
            guard !key.isEmpty else { return true }
            if key == siteKey || key == hostKey { return true }
            // "Jane Doe Books" on janedoe.com, "Jane Doe" on janedoebooks.com.
            if hostKey.count >= 6 && key.count >= 6 && (hostKey.contains(key) || key.contains(hostKey)) { return true }
            return ["goodreads", "amazoncom", "amazon", "booksirens", "booksprout", "thestorygraph", "storygraph",
                    "bookbub", "instagram", "facebook", "tiktok", "home", "googleforms"].contains(key)
        }
        var title = title
        let separators = [" | ", " - ", " – ", " — ", " · ", " :: ", " • "]
        for _ in 0..<2 {
            // The last piece after a separator, if it is the site.
            let cuts = separators.compactMap { title.range(of: $0, options: .backwards) }
            guard let cut = cuts.max(by: { $0.lowerBound < $1.lowerBound }) else { break }
            let tail = String(title[cut.upperBound...])
            let head = String(title[..<cut.lowerBound]).trimmingCharacters(in: .whitespaces)
            if isSite(tail), !head.isEmpty {
                title = head
                continue
            }
            // Or the first piece: "Goodreads | Ember Court".
            if let first = separators.compactMap({ title.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
                let lead = String(title[..<first.lowerBound])
                let rest = String(title[first.upperBound...]).trimmingCharacters(in: .whitespaces)
                if isSite(lead), !rest.isEmpty {
                    title = rest
                    continue
                }
            }
            break
        }
        return title
    }

    /// Two to six words that read like a name: "Jane Doe", "V.E. Schwab",
    /// "Jane Doe & Sam Lee". Not "the Sea" or "Chocolate Cake: A Recipe".
    private static func looksLikeName(_ text: String) -> Bool {
        guard text.count <= 60, text.rangeOfCharacter(from: CharacterSet(charactersIn: ":|!?()[]0123456789")) == nil
        else { return false }
        let words = text.split(whereSeparator: \.isWhitespace)
        guard (1...6).contains(words.count), words.count >= 2 || text.contains(".") else { return false }
        let particles: Set<String> = ["de", "van", "von", "der", "le", "la", "du", "da", "di", "and", "&", "st."]
        return words.allSatisfy { word in
            particles.contains(word.lowercased()) || word.first?.isUppercase == true
        }
    }

    /// "Doe, Jane" becomes "Jane Doe".
    private static func cleanAuthor(_ text: String) -> String {
        var name = clean(text)
            .replacingOccurrences(of: #"\s*\((?:author|editor|illustrator|narrator)[^)]*\)"#, with: "",
                                  options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"^(?:by|author:?)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
        let parts = name.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        // Only a one-word surname first, so "Jane Doe, Sam Lee" stays two people.
        if parts.count == 2, !name.contains("&"), !name.lowercased().contains(" and "),
           parts[0].split(separator: " ").count == 1, (1...3).contains(parts[1].split(separator: " ").count) {
            name = parts[1] + " " + parts[0]
        }
        return name.count > 80 ? "" : name
    }

    private static func metaAuthor(_ meta: [String: String]) -> String? {
        for key in ["book:author", "books:author", "author", "article:author", "twitter:creator:name"] {
            if let value = meta[key], !value.contains("://"), !value.hasPrefix("@") { return value }
        }
        for number in 1...2 where meta["twitter:label\(number)"].map({ ["written by", "author", "by"].contains($0.lowercased()) }) == true {
            if let value = meta["twitter:data\(number)"] { return value }
        }
        return nil
    }

    // MARK: - Descriptions

    private static func tidyDescription(_ text: String, host: String) -> String {
        var text = text
        // Goodreads: "Read 2,345 reviews from the world's largest community for readers."
        text = text.replacingOccurrences(
            of: #"^read [\d,.]+[km]? reviews? from the world.s largest community for readers\.\s*"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        if host.contains("amazon") {
            // "Ember Court [Doe, Jane] on Amazon.com. *FREE* shipping on qualifying offers."
            text = text.replacingOccurrences(of: #"^[\s\S]*?\bon amazon\.[a-z.]+\.\s*(?:\*free\*[^.]*\.\s*)?"#, with: "",
                                             options: [.regularExpression, .caseInsensitive])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A post's caption without "123 likes, 4 comments - jane on May 1, 2026:" and its quotes.
    private static func caption(_ text: String) -> String {
        var text = text.replacingOccurrences(
            of: #"^[\d,.]+[km]?\s+likes?,\s*[\d,.]+[km]?\s+comments?\s*[-–—]\s*[^:]*?:\s*"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: #"^[^:"“]{1,60}\s+on\s+(?:instagram|tiktok|threads|facebook|x)\s*:\s*"#, with: "",
                                         options: [.regularExpression, .caseInsensitive])
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = text.first, "\"“".contains(first) {
            text = String(text.dropFirst())
            text = text.replacingOccurrences(of: #"["”]\.?\s*$"#, with: "", options: .regularExpression)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func shortened(_ text: String, to length: Int) -> String {
        let cut = text.prefix(length)
        if let end = cut.range(of: ". ", options: .backwards), cut.distance(from: cut.startIndex, to: end.lowerBound) > length / 2 {
            return String(cut[..<end.lowerBound]) + "."
        }
        return String(cut).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func hashtags(in text: String) -> [String] {
        var result: [String] = []
        for match in matches(Pattern.hashtag, in: text) {
            guard let word = match[1] else { continue }
            let tag = "#" + word
            if !result.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) { result.append(tag) }
            if result.count == 30 { break }
        }
        return result
    }

    // MARK: - Release dates

    /// The book data's date, then a date the description or the page calls
    /// the release ("Releases March 4, 2026", "Expected publication …"),
    /// then any day the description names.
    private static func releaseDate(book: BookData?, meta: [String: String], description: String,
                                    html: String, now: Date) -> LooseDate {
        for value in [book?.datePublished, meta["book:release_date"], meta["books:release_date"],
                      meta["og:book:release_date"]].compactMap({ $0 }) {
            // "2026-03-04T00:00:00Z": the day is enough.
            let day = value.count > 10 && value.dropFirst(4).first == "-" ? String(value.prefix(10)) : value
            let date = LooseDate(text: day, now: now)
            if date.isExact { return LooseDate(date: date.date, text: "") }
        }
        if let found = releasePhrase(in: description, now: now) { return found }
        if let found = releasePhrase(in: visibleText(html), now: now) { return found }
        if let match = matches(Pattern.anyDay, in: description).first, let words = match[0] {
            let date = LooseDate(text: tidyDate(words), now: now)
            if date.isExact { return date }
        }
        return .none
    }

    private static func releasePhrase(in text: String, now: Date) -> LooseDate? {
        for match in matches(Pattern.release, in: text) {
            guard let words = match[1] else { continue }
            let date = LooseDate(text: tidyDate(words), now: now)
            if !date.isEmpty { return date }
        }
        return nil
    }

    /// "Sept. 4th, 2026" as `LooseDate` reads it: "Sep 4th, 2026".
    private static func tidyDate(_ words: String) -> String {
        words.replacingOccurrences(of: #"(?<=[A-Za-z])\."#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\bsept\b"#, with: "Sep", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
    }

    /// The words a reader sees, without scripts, styles and tags.
    private static func visibleText(_ html: String) -> String {
        let start = html.range(of: "<body", options: .caseInsensitive)?.lowerBound ?? html.startIndex
        var body = String(html[start...])
        body = Pattern.scriptOrStyle.stringByReplacingMatches(
            in: body, range: NSRange(body.startIndex..., in: body), withTemplate: " ")
        // A page cut off at the size limit can end inside a script.
        body = Pattern.unclosedScript.stringByReplacingMatches(
            in: body, range: NSRange(body.startIndex..., in: body), withTemplate: " ")
        body = Pattern.tag.stringByReplacingMatches(in: body, range: NSRange(body.startIndex..., in: body), withTemplate: " ")
        return clean(body)
    }

    // MARK: - Text

    /// Decoded, without tags, on one line.
    static func clean(_ text: String) -> String {
        var text = text
        if text.contains("<") {
            text = Pattern.tag.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        }
        text = decodeEntities(text)
        let invisible: Set<Character> = ["\u{200B}", "\u{200E}", "\u{200F}", "\u{FEFF}"]
        text = String(text.filter { !invisible.contains($0) })
        return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static let entities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "rsquo": "’", "lsquo": "‘",
        "rdquo": "”", "ldquo": "“", "ndash": "–", "mdash": "—", "hellip": "…", "lrm": "", "rlm": "",
        "eacute": "é", "egrave": "è", "aacute": "á", "agrave": "à", "iacute": "í", "oacute": "ó", "uacute": "ú",
        "ntilde": "ñ", "ouml": "ö", "uuml": "ü", "auml": "ä", "ccedil": "ç", "copy": "©", "reg": "®",
        "trade": "™", "middot": "·", "bull": "•", "laquo": "«", "raquo": "»", "zwj": "\u{200D}", "zwnj": "",
    ]

    /// "&amp;", "&#8217;" and "&#x1F525;" as the characters they stand for.
    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var rest = Substring(text)
        while let amp = rest.firstIndex(of: "&") {
            result += rest[..<amp]
            let after = rest[rest.index(after: amp)...]
            if let semi = after.prefix(12).firstIndex(of: ";") {
                let name = String(after[..<semi])
                var decoded: String?
                if name.hasPrefix("#x") || name.hasPrefix("#X") {
                    decoded = UInt32(name.dropFirst(2), radix: 16).flatMap { Unicode.Scalar($0) }.map { String(Character($0)) }
                } else if name.hasPrefix("#") {
                    decoded = UInt32(name.dropFirst()).flatMap { Unicode.Scalar($0) }.map { String(Character($0)) }
                } else {
                    decoded = entities[name.lowercased()]
                }
                if let decoded {
                    result += decoded
                    rest = after[after.index(after: semi)...]
                    continue
                }
            }
            result += "&"
            rest = after
        }
        return result + rest
    }

    // MARK: - Where it came from

    /// What to call the link in the entry's links: "Goodreads", "Amazon",
    /// "Sign-up form", or the site's own name.
    static func linkLabel(for page: URL, siteName: String) -> String {
        let host = (page.host ?? "").lowercased()
        if host == "forms.gle" || (host.hasPrefix("docs.google.") && page.path.contains("/forms")) || host.contains("typeform")
            || host.contains("jotform") {
            return "Sign-up form"
        }
        let known = ArcLink.label(for: page.absoluteString)
        let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        if known != bareHost { return known }
        let name = clean(siteName)
        return (2...30).contains(name.count) ? name : known
    }
}
