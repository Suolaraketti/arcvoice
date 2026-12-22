import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Ties the library, the voice and the player together. One shared instance,
/// because the Action Button shortcut has to reach the same player the screen
/// is showing, including when iOS starts the app in the background to run it.
@MainActor
final class AppModel: ObservableObject {

    static let shared = AppModel()

    enum VoiceState: Equatable {
        case notLoaded
        case loading(progress: Double, message: String)
        case ready
        case failed(String)
    }

    let library: LibraryStore
    let player: ReaderPlayer
    private let engine: SpeechEngine

    @Published private(set) var voiceState: VoiceState = .notLoaded
    @Published private(set) var voices: [SpeechEngine.Voice] = []

    /// Where this device stands with the natural voice (see `NaturalVoice`).
    enum NaturalVoiceState: Equatable {
        /// This device cannot run it, so it is never mentioned.
        case unavailable
        /// It can be downloaded.
        case offered
        case downloading(progress: Double)
        /// Downloaded; being timed on this device.
        case measuring
        /// In the voice list. `speed` is seconds of speech made per second.
        case ready(speed: Double)
        /// Downloaded and timed, and too slow here to be worth using.
        case tooSlow(speed: Double)
        case failed(String)
    }
    @Published private(set) var naturalVoice: NaturalVoiceState = .unavailable
    @Published private(set) var isImporting = false
    @Published var importError: String?
    /// The book whose reader screen is showing. Setting it navigates.
    @Published var openBook: Book?

    @Published var selectedVoice: String {
        didSet {
            UserDefaults.standard.set(selectedVoice, forKey: Keys.voice)
            player.voice = selectedVoice
        }
    }

    @Published var rate: Double {
        didSet {
            UserDefaults.standard.set(rate, forKey: Keys.rate)
            player.rate = Float(rate)
        }
    }

    static let rateChoices: [Double] = [0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0]

    /// Whether audio is rendered hours ahead while the phone charges, so
    /// that listening on battery only has to play it back.
    @Published var preparesAhead: Bool {
        didSet {
            UserDefaults.standard.set(preparesAhead, forKey: Keys.preparesAhead)
            player.preparesAhead = preparesAhead
        }
    }

    /// Whether the screen stays on while a book plays with the reader in
    /// front, so she can read along without it dimming and locking.
    @Published var keepsScreenOn: Bool {
        didSet { UserDefaults.standard.set(keepsScreenOn, forKey: Keys.keepsScreenOn) }
    }

    /// The open book's bookmarks, in the order they come in the book.
    @Published private(set) var bookmarks: [Bookmark] = []

    private enum Keys {
        static let voice = "selectedVoice"
        static let rate = "playbackRate"
        static let preparesAhead = "preparesAudioAhead"
        static let keepsScreenOn = "keepsScreenOnWhilePlaying"
    }

    private var loadTask: Task<Void, Never>?

    private init() {
        let engine = SpeechEngine()
        let library = LibraryStore()
        let player = ReaderPlayer(engine: engine)
        self.engine = engine
        self.library = library
        self.player = player

        var savedVoice = UserDefaults.standard.string(forKey: Keys.voice) ?? SpeechEngine.defaultVoice
        // Kokoro's voices are gone. Anyone who was on one moves to the default.
        if !savedVoice.hasPrefix("phonon/"), !(NaturalVoice.isNatural(savedVoice) && NaturalVoice.isUsable) {
            // Waiting for an update: go back to this one afterwards.
            if NaturalVoice.isNatural(savedVoice) { UserDefaults.standard.set(savedVoice, forKey: Self.voiceBeforeUpdateKey) }
            savedVoice = SpeechEngine.defaultVoice
            UserDefaults.standard.set(savedVoice, forKey: Keys.voice)
        }
        let savedRate = UserDefaults.standard.double(forKey: Keys.rate)
        self.selectedVoice = savedVoice
        self.rate = savedRate > 0 ? savedRate : 1.0
        // On unless she has turned it off.
        let preparesAhead = UserDefaults.standard.object(forKey: Keys.preparesAhead) as? Bool ?? true
        self.preparesAhead = preparesAhead
        // On unless she has turned it off.
        self.keepsScreenOn = UserDefaults.standard.object(forKey: Keys.keepsScreenOn) as? Bool ?? true

        // didSet does not run for assignments inside init, so push the saved
        // settings into the player by hand.
        player.voice = savedVoice
        player.rate = Float(savedRate > 0 ? savedRate : 1.0)
        player.preparesAhead = preparesAhead
        watchPower()
        if NaturalVoice.deviceCanRunIt {
            if !NaturalVoice.isDownloaded {
                naturalVoice = .offered
            } else if let speed = NaturalVoice.measuredSpeed {
                naturalVoice = speed >= NaturalVoice.slowestUsefulSpeed ? .ready(speed: speed) : .tooSlow(speed: speed)
            } else {
                naturalVoice = .offered
            }
        }
        ScreenGate.shared.start { AppModel.shared.player.appReturnedToScreen() }
        #if canImport(UIKit)
        // The natural voice is the app's biggest use of memory by far. If
        // iOS asks for memory back, it goes first and loads again when needed.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [engine] _ in
            Task { @MainActor in
                await engine.memoryIsShort(isPlaying: AppModel.shared.player.state == .playing)
            }
        }
        #endif
        // Audio prepared for books that are gone, or untouched for weeks.
        let kept = Set(library.books.map(\.id))
        Task.detached(priority: .background) { PreparedAudio.tidy(keeping: kept) }
        player.onPositionChanged = { [weak library] bookID, index, anchor, urgent in
            library?.savePosition(bookID: bookID, sentenceIndex: index, anchor: anchor, now: urgent)
        }
    }

    // MARK: - Voice

    /// Downloads (first launch only) and loads the voices. Safe to call from
    /// several places at once; they all wait on the same load.
    func prepareVoice() async {
        if voiceState == .ready { return }
        if let loadTask {
            await loadTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runLoad()
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    private func runLoad() async {
        voiceState = .loading(progress: 0, message: "Getting the voice ready")
        do {
            voices = try await engine.load { fraction, message in
                Task { @MainActor in
                    AppModel.shared.updateLoadProgress(fraction, message)
                }
            }
            // A voice that no longer exists becomes the default.
            if !voices.contains(where: { $0.id == selectedVoice }) {
                selectedVoice = SpeechEngine.defaultVoice
            }
            voiceState = .ready
            player.voiceDidLoad()
            if NaturalVoice.isNatural(selectedVoice) {
                Task { [engine] in await engine.warmUpNaturalVoice() }
            }
        } catch {
            voiceState = .failed(error.localizedDescription)
        }
    }

    // MARK: - The natural voice

    /// Downloads the natural voice, times it on this device, and if it is
    /// fast enough adds it to the voices and switches to it.
    func getNaturalVoice() async {
        switch naturalVoice {
        case .offered, .failed: break
        default: return
        }
        await prepareVoice()
        guard voiceState == .ready else {
            naturalVoice = .failed("The voices are not ready yet. Try again in a moment.")
            return
        }
        if !NaturalVoice.isDownloaded {
            // Timings of another version say nothing about this one.
            NaturalVoice.measuredSpeed = nil
            NaturalVoice.processorSpeed = nil
        }
        naturalVoice = .downloading(progress: 0)
        #if os(iOS)
        // A phone that locks itself would stop the download.
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        #endif
        do {
            try await engine.downloadNaturalVoice { fraction, _ in
                Task { @MainActor in
                    if case .downloading = AppModel.shared.naturalVoice {
                        AppModel.shared.naturalVoice = .downloading(progress: fraction)
                    }
                }
            }
            naturalVoice = .measuring
            // The test must not fight the book for the voice engine.
            let wasPlaying = player.state == .playing
            if wasPlaying { player.pause() }
            let speed = try await engine.measureNaturalVoice()
            if NaturalVoice.engine == .neural, speed < NaturalVoice.slowestUsefulSpeed {
                // Too slow on this phone's Neural Engine. Give the space
                // back and set up the graphics version instead.
                NaturalVoice.removeFiles()
                NaturalVoice.engine = .graphics
                await engine.releaseNaturalVoice()
                if wasPlaying { player.play() }
                naturalVoice = .offered
                await getNaturalVoice()
                return
            }
            NaturalVoice.measuredSpeed = speed
            voices = await engine.refreshNaturalVoices()
            if speed >= NaturalVoice.slowestUsefulSpeed {
                NaturalVoice.removeGraphicsFiles()
                NaturalVoice.removeOldParts()
                naturalVoice = .ready(speed: speed)
                let before = UserDefaults.standard.string(forKey: Self.voiceBeforeUpdateKey)
                selectedVoice = NaturalVoice.voices.first { $0.id == before }?.id ?? NaturalVoice.voices[0].id
                UserDefaults.standard.removeObject(forKey: Self.voiceBeforeUpdateKey)
            } else {
                naturalVoice = .tooSlow(speed: speed)
            }
            if wasPlaying { player.play() }
        } catch SpeechEngineError.needsScreen {
            naturalVoice = .failed("ArcVoice has to stay open while the voice is tested. Try again.")
        } catch {
            naturalVoice = .failed(error.localizedDescription)
        }
    }

    private static let voiceBeforeUpdateKey = "voiceBeforeRosewaterUpdate"

    /// Starts the natural voice again after it gave up.
    func retryNaturalVoice() {
        player.dismissStandInNotice()
        Task { [engine] in await engine.retryNaturalVoice() }
    }

    /// Deletes the natural voice's files and goes back to the default voice.
    func removeNaturalVoice() async {
        if NaturalVoice.isNatural(selectedVoice) { selectedVoice = SpeechEngine.defaultVoice }
        NaturalVoice.removeFiles()
        NaturalVoice.measuredSpeed = nil
        NaturalVoice.processorSpeed = nil
        voices = await engine.refreshNaturalVoices()
        naturalVoice = NaturalVoice.deviceCanRunIt ? .offered : .unavailable
    }

    private func updateLoadProgress(_ fraction: Double, _ message: String) {
        // Late progress callbacks must not overwrite "ready".
        guard case .loading = voiceState else { return }
        voiceState = .loading(progress: fraction, message: message)
    }

    // MARK: - Preparing ahead

    /// Plugging in is the moment to start rendering for later, and a phone
    /// that has cooled down can carry on.
    private func watchPower() {
        PowerSource.startMonitoring()
        var names = [ProcessInfo.thermalStateDidChangeNotification]
        #if canImport(UIKit)
        names.append(UIDevice.batteryStateDidChangeNotification)
        #endif
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in AppModel.shared.player.powerSourceChanged() }
            }
        }
    }

    /// Prepares audio for the most recent book with no screen showing: iOS
    /// runs this on the charger while the phone is not being used, usually
    /// overnight. Returns when there is nothing left to prepare, or when
    /// the task is cancelled because iOS wants the time back.
    func prepareAheadInBackground() async {
        guard preparesAhead else { return }
        if player.book == nil {
            guard let recent = library.mostRecent, loadIntoPlayer(recent) else { return }
        }
        await prepareVoice()
        guard voiceState == .ready else { return }
        player.powerSourceChanged()
        while player.isRendering, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3))
        }
    }

    // MARK: - Bookmarks

    /// The bookmark whose quote takes in a sentence, if there is one.
    func bookmark(containing sentence: Int) -> Bookmark? {
        bookmarks.first { $0.sentences.contains(sentence) }
    }

    /// Bookmarks a sentence of the open book.
    @discardableResult
    func addBookmark(at sentence: Int) -> Bookmark? {
        guard player.sentences.indices.contains(sentence) else { return nil }
        if let existing = bookmark(containing: sentence) { return existing }
        let bookmark = Bookmark(
            id: UUID(), sentenceIndex: sentence, sentenceCount: 1,
            quote: Bookmark.quote(sentence..<(sentence + 1), in: player.sentences),
            note: "", createdAt: Date())
        bookmarks.append(bookmark)
        saveBookmarks()
        return bookmark
    }

    /// Saves a bookmark that has been edited: a longer or shorter quote, a note.
    func update(_ bookmark: Bookmark) {
        guard let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }) else { return }
        var changed = bookmark
        changed.quote = Bookmark.quote(bookmark.sentences, in: player.sentences)
        bookmarks[index] = changed
        saveBookmarks()
    }

    func delete(_ bookmark: Bookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        saveBookmarks()
    }

    private func saveBookmarks() {
        bookmarks.sort { $0.sentenceIndex < $1.sentenceIndex }
        if let book = player.book { library.saveBookmarks(bookmarks, for: book) }
    }

    /// Where a bookmark is in the book: its chapter's title and its page.
    func place(of bookmark: Bookmark) -> (chapter: String?, page: Int) {
        let chapter = Chapter.index(containing: bookmark.sentenceIndex, in: player.chapters)
            .map { player.chapters[$0].title }
        return (chapter, player.pagination.page(of: bookmark.sentenceIndex))
    }

    /// Bookmarks as text, for pasting into a review. All of them unless
    /// some are chosen.
    func bookmarksText(_ chosen: [Bookmark]? = nil) -> String {
        let quotes = (chosen ?? bookmarks).map { bookmark -> String in
            let place = place(of: bookmark)
            return bookmark.text(chapter: place.chapter, page: place.page)
        }
        return ([player.book?.title].compactMap { $0 } + quotes).joined(separator: "\n\n")
    }

    // MARK: - Books

    func importBook(from url: URL) async {
        isImporting = true
        defer { isImporting = false }
        do {
            let book = try await library.importBook(from: url)
            open(book)
        } catch {
            importError = error.localizedDescription
        }
    }

    /// Loads a book into the player at its saved position and shows its screen.
    func open(_ book: Book) {
        if loadIntoPlayer(book) {
            openBook = book
        }
    }

    @discardableResult
    private func loadIntoPlayer(_ book: Book) -> Bool {
        if player.book?.id == book.id { return true }
        // The book being left may have a position still waiting to be written.
        library.flushPosition()
        do {
            let sentences = try library.sentences(for: book)
            let saved = library.position(for: book)?.sentenceIndex ?? book.sentenceIndex
            let paragraphEnds = library.paragraphEnds(for: book)
            player.open(
                book: book, sentences: sentences, paragraphEnds: paragraphEnds,
                chapters: library.chapters(for: book, sentences: sentences, paragraphEnds: paragraphEnds),
                startIndex: saved)
            bookmarks = library.bookmarks(for: book)
            library.markOpened(book)
            return true
        } catch {
            importError = "That book's text could not be loaded. Try importing the book again."
            return false
        }
    }

    func delete(_ book: Book) {
        if player.book?.id == book.id {
            player.close()
            bookmarks = []
        }
        if openBook?.id == book.id { openBook = nil }
        library.delete(book)
    }

    // MARK: - Playback

    /// Starts reading, loading the voice first if it is not ready yet.
    func play() async {
        await prepareVoice()
        guard voiceState == .ready else { return }
        player.play()
    }

    func togglePlayback() async {
        if player.state == .playing {
            player.pause()
        } else {
            await resume()
        }
    }

    /// Picks up the most recent book where she left off. This is what the
    /// Action Button runs, so it works with no book open and no screen showing.
    func resume() async {
        if player.book == nil {
            guard let recent = library.mostRecent, loadIntoPlayer(recent) else { return }
        }
        await play()
    }
}
