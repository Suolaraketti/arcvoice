import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// The books on this phone. Everything lives under Application Support:
///
///     Library/
///       library.json            list of books
///       <book id>/
///         book.<format>  the original file (book.epub, book.pdf, book.docx, ...)
///         sentences.json        extracted text, one string per sentence
///         position.json         where she stopped
@MainActor
final class LibraryStore: ObservableObject {

    @Published private(set) var books: [Book] = []

    private let root: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = support.appendingPathComponent("Library", isDirectory: true)

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        loadIndex()
    }

    // MARK: - Paths

    private var indexURL: URL { root.appendingPathComponent("library.json") }

    private func folder(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func sentencesURL(for id: UUID) -> URL {
        folder(for: id).appendingPathComponent("sentences.json")
    }

    private func chaptersURL(for id: UUID) -> URL {
        folder(for: id).appendingPathComponent("chapters.json")
    }

    private func paragraphsURL(for id: UUID) -> URL {
        folder(for: id).appendingPathComponent("paragraphs.json")
    }

    private func bookmarksURL(for id: UUID) -> URL {
        folder(for: id).appendingPathComponent("bookmarks.json")
    }

    private func positionURL(for id: UUID) -> URL {
        folder(for: id).appendingPathComponent("position.json")
    }

    // MARK: - Index

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? decoder.decode([Book].self, from: data) else {
            books = []
            return
        }
        books = decoded
    }

    private func saveIndex() {
        guard let data = try? encoder.encode(books) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    /// The book she touched most recently, which is what "resume" means.
    var mostRecent: Book? {
        books.max { ($0.lastOpenedAt ?? $0.addedAt) < ($1.lastOpenedAt ?? $1.addedAt) }
    }

    var sortedBooks: [Book] {
        books.sorted { ($0.lastOpenedAt ?? $0.addedAt) > ($1.lastOpenedAt ?? $1.addedAt) }
    }

    // MARK: - Import

    /// Copies a book into the library and extracts its text. Any format
    /// `BookFile` reads: EPUB, PDF (scanned ones too), Word, Kindle, web
    /// pages, text and more.
    /// Importing a file that is already in the library returns the existing book.
    func importBook(from source: URL) async throws -> Book {
        let id = UUID()
        let bookFolder = folder(for: id)

        // Files picked from iCloud Drive or another app are security scoped.
        // The copy has to happen while access is held.
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        // Apple Books on a Mac keeps EPUBs as unpacked folders.
        if (try? source.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            throw EPUBImportError.unpacked
        }

        // Copy first, through a file coordinator: a book in iCloud Drive may
        // only be a placeholder on this phone, and coordinated reading makes
        // iOS download it. Then the contents decide the format, not the name.
        let incoming = bookFolder.appendingPathComponent("incoming")
        let format: BookFile.Format
        do {
            try FileManager.default.createDirectory(at: bookFolder, withIntermediateDirectories: true)
            try await Task.detached(priority: .userInitiated) {
                try BookFile.copy(source, to: incoming)
            }.value
            format = try BookFile.format(of: incoming, extensionHint: source.pathExtension)
        } catch {
            try? FileManager.default.removeItem(at: bookFolder)
            throw error
        }
        let bookURL = bookFolder.appendingPathComponent("book." + format.fileExtension)
        do {
            try FileManager.default.moveItem(at: incoming, to: bookURL)
        } catch {
            try? FileManager.default.removeItem(at: bookFolder)
            throw BookFile.Problem.unreadable
        }

        // A file handed over with "Open in" is a copy in our Inbox. Clear it out.
        if source.path.contains("/Inbox/") {
            try? FileManager.default.removeItem(at: source)
        }

        let extracted: ExtractedBook
        do {
            extracted = try await Task.detached(priority: .userInitiated) {
                try BookFile.extract(format, from: bookURL)
            }.value
        } catch {
            try? FileManager.default.removeItem(at: bookFolder)
            throw error
        }

        if let existing = books.first(where: { $0.bookKey == extracted.bookKey }) {
            try? FileManager.default.removeItem(at: bookFolder)
            return existing
        }

        do {
            let data = try JSONEncoder().encode(extracted.sentences)
            try data.write(to: sentencesURL(for: id), options: .atomic)
            let paragraphs = try JSONEncoder().encode(extracted.paragraphEnds)
            try paragraphs.write(to: paragraphsURL(for: id), options: .atomic)
            let chapters = try JSONEncoder().encode(extracted.chapters)
            try chapters.write(to: chaptersURL(for: id), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: bookFolder)
            throw error
        }

        let fallbackTitle = source.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_", with: " ")
        let book = Book(
            id: id,
            title: extracted.title ?? fallbackTitle,
            bookKey: extracted.bookKey,
            pageCount: extracted.pageCount,
            sentenceCount: extracted.sentences.count,
            addedAt: Date(),
            lastOpenedAt: nil,
            sentenceIndex: 0
        )
        books.append(book)
        saveIndex()
        return book
    }

    // MARK: - Reading

    func sentences(for book: Book) throws -> [String] {
        let data = try Data(contentsOf: sentencesURL(for: book.id))
        return try JSONDecoder().decode([String].self, from: data)
    }

    /// Indices of the sentences that end a paragraph. Books added before
    /// paragraphs were tracked have none, and are paced sentence by sentence.
    func paragraphEnds(for book: Book) -> Set<Int> {
        guard let data = try? Data(contentsOf: paragraphsURL(for: book.id)),
              let ends = try? JSONDecoder().decode([Int].self, from: data)
        else { return [] }
        return Set(ends)
    }

    func position(for book: Book) -> ReadingPosition? {
        guard let data = try? Data(contentsOf: positionURL(for: book.id)) else { return nil }
        return try? decoder.decode(ReadingPosition.self, from: data)
    }

    func markOpened(_ book: Book) {
        guard let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        books[index].lastOpenedAt = Date()
        saveIndex()
    }

    /// The newest position not yet written to disk.
    private var unsavedPosition: (bookID: UUID, sentenceIndex: Int, anchor: String)?
    private var lastPositionWrite = Date.distantPast
    /// While a book is read aloud the position moves every few seconds.
    /// Writing two files each time keeps waking the phone's storage, so
    /// while reading on it is written this often, and at once on a pause or
    /// a jump. A crash or a dead battery costs at most this much.
    private let positionWriteInterval: TimeInterval = 20

    /// Called every time the reader moves to a new sentence. With `now`
    /// false the write may wait up to `positionWriteInterval`.
    func savePosition(bookID: UUID, sentenceIndex: Int, anchor: String, now: Bool = true) {
        if let unsavedPosition, unsavedPosition.bookID != bookID { flushPosition() }
        unsavedPosition = (bookID, sentenceIndex, anchor)
        if now || Date().timeIntervalSince(lastPositionWrite) >= positionWriteInterval {
            flushPosition()
        }
    }

    /// Writes the position that is waiting, if any. Also called when the app
    /// leaves the screen.
    func flushPosition() {
        guard let (bookID, sentenceIndex, anchor) = unsavedPosition else { return }
        unsavedPosition = nil
        lastPositionWrite = Date()
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        let book = books[index]
        let count = max(book.sentenceCount, 1)
        let position = ReadingPosition(
            bookKey: book.bookKey,
            sentenceIndex: sentenceIndex,
            sentenceCount: book.sentenceCount,
            fraction: count > 1 ? Double(sentenceIndex) / Double(count - 1) : 0,
            anchor: String(anchor.prefix(200)),
            updatedAt: Date(),
            device: Self.deviceName
        )
        if let data = try? encoder.encode(position) {
            try? data.write(to: positionURL(for: bookID), options: .atomic)
        }
        if books[index].sentenceIndex != sentenceIndex {
            books[index].sentenceIndex = sentenceIndex
            saveIndex()
        }
    }

    private static var deviceName: String {
        #if canImport(UIKit)
        return UIDevice.current.name
        #else
        return Host.current().localizedName ?? "Mac"
        #endif
    }

    /// The book's chapters. Books added before chapters were saved get them
    /// worked out from their sentences.
    func chapters(for book: Book, sentences: [String], paragraphEnds: Set<Int>) -> [Chapter] {
        if let data = try? Data(contentsOf: chaptersURL(for: book.id)),
           let chapters = try? JSONDecoder().decode([Chapter].self, from: data) {
            return chapters
        }
        return Chapter.guessed(sentences: sentences, paragraphEnds: paragraphEnds)
    }

    // MARK: - Bookmarks

    /// The book's bookmarks, in the order they come in the book.
    func bookmarks(for book: Book) -> [Bookmark] {
        guard let data = try? Data(contentsOf: bookmarksURL(for: book.id)),
              let bookmarks = try? decoder.decode([Bookmark].self, from: data)
        else { return [] }
        return bookmarks.sorted { $0.sentenceIndex < $1.sentenceIndex }
    }

    func saveBookmarks(_ bookmarks: [Bookmark], for book: Book) {
        guard let data = try? encoder.encode(bookmarks) else { return }
        try? data.write(to: bookmarksURL(for: book.id), options: .atomic)
    }

    func delete(_ book: Book) {
        if unsavedPosition?.bookID == book.id { unsavedPosition = nil }
        let id = book.id
        Task.detached(priority: .utility) { PreparedAudio.remove(bookID: id) }
        try? FileManager.default.removeItem(at: folder(for: book.id))
        books.removeAll { $0.id == book.id }
        saveIndex()
    }
}
