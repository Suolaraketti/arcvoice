import Foundation

/// A line she wanted to keep: a quote from the book, with a note if she
/// wrote one. Saved as `bookmarks.json` next to the book, in Application
/// Support, so bookmarks are part of the phone's backup.
struct Bookmark: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    /// The first sentence of the quote.
    var sentenceIndex: Int
    /// How many sentences the quote runs to.
    var sentenceCount: Int
    /// The quote itself, kept as text so it survives whatever happens to
    /// the book's file.
    var quote: String
    var note: String
    var createdAt: Date

    /// The longest a quote can be made, in sentences.
    static let longestQuote = 12

    var sentences: Range<Int> { sentenceIndex..<(sentenceIndex + sentenceCount) }

    /// The words of sentences `range` of a book, as one quote.
    static func quote(_ range: Range<Int>, in sentences: [String]) -> String {
        range.clamped(to: 0..<sentences.count)
            .map { sentences[$0].trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")
    }

    /// One bookmark as text for pasting into a review: the quote, where it
    /// is ("Maps · Ryker, page 24"), and the note if there is one.
    func text(chapter: String?, page: Int) -> String {
        // Dialogue already has its own quotation marks.
        let opensWithQuote = quote.hasPrefix("\u{201C}") || quote.hasPrefix("\"")
        var lines = [
            opensWithQuote ? quote : "\u{201C}\(quote)\u{201D}",
            [chapter, "page \(page)"].compactMap { $0 }.joined(separator: ", "),
        ]
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty { lines.append("Note: \(note)") }
        return lines.joined(separator: "\n")
    }
}
