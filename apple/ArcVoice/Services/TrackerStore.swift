import Foundation
import SwiftUI

/// The ARC tracker's data: her ARCs, street teams, influencer programs and
/// pictures. Kept apart from the reading library on purpose, in its own
/// folder, so nothing here can touch a book, a position or a bookmark:
///
///     ARCs/
///       arcs.json          everything but the pictures
///       Pictures/
///         <id>.jpg         a downsized copy of a picture she added
///         <id>-thumb.jpg   the small version lists show
///
/// The file is read once at launch and written a moment after each change
/// (and at once when the app leaves the screen), atomically, so a crash
/// mid-write leaves the previous version.
@MainActor
final class TrackerStore: ObservableObject {

    @Published var data: TrackerFile {
        didSet { scheduleSave() }
    }

    /// Set when the saved file could not be read and was put aside.
    @Published var problem: String?

    let folder: URL
    let picturesFolder: URL
    private var fileURL: URL { folder.appendingPathComponent("arcs.json") }

    private let encoder: JSONEncoder
    private let writer = DispatchQueue(label: "ArcVoice.TrackerStore.write", qos: .utility)
    private var saveTask: Task<Void, Never>?
    /// The schema the file on disk had when it was read.
    private var loadedSchema = TrackerFile.currentSchema

    init(folder: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.folder = folder ?? support.appendingPathComponent("ARCs", isDirectory: true)
        picturesFolder = self.folder.appendingPathComponent("Pictures", isDirectory: true)
        try? FileManager.default.createDirectory(at: picturesFolder, withIntermediateDirectories: true)

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        data = TrackerFile()
        load()
    }

    // MARK: - Reading and writing

    private func load() {
        guard let bytes = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            var file = try decoder.decode(TrackerFile.self, from: bytes)
            loadedSchema = file.schemaVersion
            if file.schemaVersion < TrackerFile.currentSchema {
                // Keep the old file as it was before changing its shape.
                let backup = folder.appendingPathComponent("arcs-schema-\(file.schemaVersion).json")
                if !FileManager.default.fileExists(atPath: backup.path) {
                    try? bytes.write(to: backup, options: .atomic)
                }
                Self.migrate(&file)
            }
            // A file from a newer build keeps its number, so that build
            // does not think it needs moving over again.
            file.schemaVersion = max(file.schemaVersion, TrackerFile.currentSchema)
            // Assigned before saving is possible, so loading does not write.
            data = file
            saveTask?.cancel()
            saveTask = nil
        } catch {
            // Not JSON at all. Never write over it: put it aside and start
            // an empty list, and say so.
            let stamp = Int(Date().timeIntervalSince1970)
            let aside = folder.appendingPathComponent("arcs-unreadable-\(stamp).json")
            try? FileManager.default.moveItem(at: fileURL, to: aside)
            problem = "Your ARC list could not be read, so it was put aside as \(aside.lastPathComponent) and a new list was started."
        }
    }

    /// Moves a file written by an older build over to the current shape.
    /// Nothing to do yet: version 1 is the first.
    private static func migrate(_ file: inout TrackerFile) {}

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    /// Writes now, off the main thread.
    func save() {
        saveTask?.cancel()
        saveTask = nil
        guard let bytes = try? encoder.encode(data) else { return }
        let url = fileURL
        writer.async { try? bytes.write(to: url, options: .atomic) }
    }

    /// Writes anything waiting before the app can be stopped.
    func flush() {
        guard saveTask != nil else { return }
        saveTask?.cancel()
        saveTask = nil
        guard let bytes = try? encoder.encode(data) else { return }
        let url = fileURL
        writer.sync { try? bytes.write(to: url, options: .atomic) }
    }

    // MARK: - Entries

    func entry(_ id: UUID) -> ArcEntry? {
        data.entries.first { $0.id == id }
    }

    /// A binding to one entry that stays safe after the entry is deleted.
    func binding(for id: UUID) -> Binding<ArcEntry>? {
        guard let start = entry(id) else { return nil }
        var last = start
        return Binding(
            get: { [weak self] in
                if let current = self?.entry(id) { last = current }
                return last
            },
            set: { [weak self] new in
                guard let self, let index = self.data.entries.firstIndex(where: { $0.id == id }) else { return }
                self.data.entries[index] = new
            })
    }

    /// Adds a new ARC with her usual promo checklist, and returns it.
    @discardableResult
    func addEntry(title: String = "") -> ArcEntry {
        let entry = ArcEntry(title: title, promo: data.newArcChecklist.map { PromoTask(title: $0) })
        data.entries.append(entry)
        return entry
    }

    func setStage(_ stage: ArcStage, for id: UUID) {
        guard let index = data.entries.firstIndex(where: { $0.id == id }) else { return }
        data.entries[index].stage = stage
    }

    func delete(_ id: UUID) {
        guard let entry = entry(id) else { return }
        data.entries.removeAll { $0.id == id }
        let pictures = entry.pictures.map(\.id)
        let folder = picturesFolder
        Task.detached(priority: .utility) {
            for picture in pictures { TrackerPictures.remove(picture, in: folder) }
        }
    }

    // MARK: - Pictures

    /// Keeps a downsized copy of a picture for an entry, as its cover if
    /// asked. The resizing runs off the main thread. Returns false if the
    /// picture could not be read.
    func addPicture(_ bytes: Data, to entryID: UUID, asCover: Bool = false) async -> Bool {
        let id = UUID()
        let folder = picturesFolder
        let stored = await Task.detached(priority: .userInitiated) {
            TrackerPictures.store(bytes, id: id, in: folder)
        }.value
        guard stored else { return false }
        guard let index = data.entries.firstIndex(where: { $0.id == entryID }) else {
            TrackerPictures.remove(id, in: folder)
            return false
        }
        data.entries[index].pictures.append(ArcPicture(id: id))
        if asCover { data.entries[index].coverPictureID = id }
        return true
    }

    func removePicture(_ pictureID: UUID, from entryID: UUID) {
        guard let index = data.entries.firstIndex(where: { $0.id == entryID }) else { return }
        data.entries[index].pictures.removeAll { $0.id == pictureID }
        if data.entries[index].coverPictureID == pictureID { data.entries[index].coverPictureID = nil }
        let folder = picturesFolder
        Task.detached(priority: .utility) { TrackerPictures.remove(pictureID, in: folder) }
    }

    func pictureURL(_ id: UUID) -> URL { TrackerPictures.fullURL(id, in: picturesFolder) }
    func thumbnailURL(_ id: UUID) -> URL { TrackerPictures.thumbnailURL(id, in: picturesFolder) }

    // MARK: - Teams and programs

    func binding(forTeam id: UUID) -> Binding<StreetTeam>? {
        guard let start = data.teams.first(where: { $0.id == id }) else { return nil }
        var last = start
        return Binding(
            get: { [weak self] in
                if let current = self?.data.teams.first(where: { $0.id == id }) { last = current }
                return last
            },
            set: { [weak self] new in
                guard let self, let index = self.data.teams.firstIndex(where: { $0.id == id }) else { return }
                self.data.teams[index] = new
            })
    }

    func binding(forProgram id: UUID) -> Binding<InfluencerProgram>? {
        guard let start = data.programs.first(where: { $0.id == id }) else { return nil }
        var last = start
        return Binding(
            get: { [weak self] in
                if let current = self?.data.programs.first(where: { $0.id == id }) { last = current }
                return last
            },
            set: { [weak self] new in
                guard let self, let index = self.data.programs.firstIndex(where: { $0.id == id }) else { return }
                self.data.programs[index] = new
            })
    }

    // MARK: - Import

    /// Adds an ARC found from a link, with her usual promo checklist, or
    /// fills in `existing` the way importing notes does: only what it is
    /// missing, nothing she wrote is changed. Returns the entry's id.
    func addFromLink(_ book: ArcEntry, fillingIn existing: UUID?) -> UUID {
        if let existing, let index = data.entries.firstIndex(where: { $0.id == existing }) {
            data.entries[index] = NoteImport.merge(book, into: data.entries[index]).entry
            return existing
        }
        var new = book
        new.promo = data.newArcChecklist.map { PromoTask(title: $0) }
        data.entries.append(new)
        return new.id
    }

    @discardableResult
    func importNotes(_ found: NoteImport, chosen: Set<UUID>? = nil) -> NoteImport.Summary {
        var file = data
        let summary = found.apply(to: &file, chosen: chosen)
        data = file
        save()
        return summary
    }

    // MARK: - The reading library

    /// The library book with the same title, if there is one: the book she
    /// most likely means when linking an ARC to what she is reading.
    nonisolated static func suggestedBook(for entry: ArcEntry, in books: [Book]) -> Book? {
        let key = ArcEntry.matchKey(entry.title)
        guard key.count >= 3 else { return nil }
        if let exact = books.first(where: { ArcEntry.matchKey($0.title) == key }) { return exact }
        // Library titles often carry a subtitle or series: "Ember Court: A
        // Dark Academia Romance", "Ember Court (Book 1)".
        return books.first {
            let other = ArcEntry.matchKey($0.title)
            return other.count >= 3 && (other.hasPrefix(key) || key.hasPrefix(other))
        }
    }
}
