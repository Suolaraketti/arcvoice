import AVFoundation
import Foundation
import MediaPlayer
import os

/// Plays a book one sentence at a time.
///
/// The voice renders a sentence several times faster than it takes to speak it,
/// so the player keeps a few sentences rendered ahead of the one being spoken.
/// Each rendered sentence is handed to an `AVAudioPlayerNode` as its own
/// buffer; when a buffer finishes playing, the position moves forward one
/// sentence and the pump tops the queue back up. Playback starts as soon as
/// the first sentence is ready, which is what makes pressing play feel instant.
@MainActor
final class ReaderPlayer: ObservableObject {

    enum State: Equatable {
        case idle
        case playing
        case paused
        case finished
    }

    // MARK: - Published state

    @Published private(set) var state: State = .idle
    @Published private(set) var book: Book?
    @Published private(set) var sentences: [String] = []
    @Published private(set) var currentIndex = 0
    /// The book's chapters, empty when it has none worth listing.
    @Published private(set) var chapters: [Chapter] = []

    /// Position in `chapters` of the chapter being read.
    var currentChapterIndex: Int? {
        Chapter.index(containing: currentIndex, in: chapters)
    }

    var currentChapter: Chapter? {
        currentChapterIndex.map { chapters[$0] }
    }

    /// Page numbers for the open book.
    @Published private(set) var pagination = Pagination.empty

    /// The page being read, from 1.
    var currentPage: Int { pagination.page(of: currentIndex) }

    /// Jumps to the start of a chapter. Keeps playing if it was playing.
    func play(chapter: Chapter) {
        seek(to: chapter.start)
    }

    /// Jumps to the top of a page, counted from 1.
    func seek(toPage page: Int) {
        seek(to: pagination.firstSentence(ofPage: page))
    }

    /// The next chapter, or with -1 the start of this one: like a music
    /// player, "previous" only goes to the chapter before when this one has
    /// barely begun.
    func skipChapter(by delta: Int) {
        guard let current = currentChapterIndex else { return }
        if delta < 0 {
            let barelyBegun = currentIndex - chapters[current].start <= 3
            seek(to: chapters[barelyBegun ? max(0, current - 1) : current].start)
        } else if current + 1 < chapters.count {
            seek(to: chapters[current + 1].start)
        }
    }
    /// True while the sentence that should be playing is still being rendered.
    @Published private(set) var isBuffering = false
    @Published var lastError: String?

    // MARK: - Sleep timer

    enum SleepTimer: Hashable {
        /// Stops after this many minutes of listening.
        case minutes(Int)
        /// Stops when the chapter being read ends.
        case endOfChapter
    }

    /// The timer that is running, if any.
    @Published private(set) var sleepTimer: SleepTimer?
    /// Minutes of listening left on a timed sleep timer, rounded up.
    @Published private(set) var sleepMinutesLeft: Int?
    /// After the sleep timer has stopped the book: the sentence she was on
    /// when she set it. She was probably asleep before it ran out, and this
    /// is the way back to the last thing she remembers.
    @Published private(set) var sleepReturnPoint: Int?

    private var sleepSecondsLeft = 0.0
    private var sleepSetAt = 0
    private var sleptAt = 0
    /// For a timed timer: the last sentence that will be played. Fixed once
    /// the audio already queued covers the time that is left, so the book
    /// stops by running out at the end of a sentence, not by being cut off.
    private var timedFence: Int?

    /// Starts a sleep timer, or with nil cancels it. Time only counts down
    /// while the book is playing.
    func setSleepTimer(_ timer: SleepTimer?) {
        sleepTimer = timer
        timedFence = nil
        sleepReturnPoint = nil
        sleepSetAt = currentIndex
        if case .minutes(let minutes) = timer {
            sleepSecondsLeft = Double(minutes) * 60
            sleepMinutesLeft = minutes
        } else {
            sleepSecondsLeft = 0
            sleepMinutesLeft = nil
        }
        // A fence that has gone lets the queue fill again.
        startPump()
    }

    /// Goes back to where the sleep timer was set.
    func returnToSleepPoint() {
        guard let point = sleepReturnPoint else { return }
        sleepReturnPoint = nil
        seek(to: point)
    }

    func dismissSleepReturnPoint() {
        sleepReturnPoint = nil
    }

    /// The last sentence the sleep timer lets play, if it has one yet.
    private var sleepFence: Int? {
        switch sleepTimer {
        case .endOfChapter:
            guard let chapter = currentChapterIndex else { return nil }
            return (chapter + 1 < chapters.count ? chapters[chapter + 1].start : sentences.count) - 1
        case .minutes:
            return timedFence
        case nil:
            return nil
        }
    }

    private func countDownSleep(by seconds: Double) {
        guard case .minutes = sleepTimer else { return }
        sleepSecondsLeft = max(0, sleepSecondsLeft - seconds)
        let minutes = max(1, Int((sleepSecondsLeft / 60).rounded(.up)))
        if sleepMinutesLeft != minutes { sleepMinutesLeft = minutes }
    }

    /// The sleep timer has run out, at the end of a sentence with nothing
    /// queued after it.
    private func fallAsleep() {
        sleepReturnPoint = sleepSetAt < currentIndex ? sleepSetAt : nil
        sleptAt = currentIndex
        sleepTimer = nil
        sleepMinutesLeft = nil
        timedFence = nil
        pause()
        // Get the next sentences ready for the morning.
        startPump()
    }

    // MARK: - Audio prepared ahead

    /// Whether audio is rendered hours ahead while the device is charging,
    /// so that listening on battery only has to play it back.
    var preparesAhead = true {
        didSet {
            guard preparesAhead != oldValue else { return }
            if preparesAhead {
                preparingFailed = false
                startPump()
            } else if let prepared {
                // Turning it off gives the storage back.
                preparedMinutes = 0
                Task { await prepared.removeAll() }
            }
        }
    }
    /// True while audio is being prepared ahead.
    @Published private(set) var isPreparing = false
    /// Minutes of audio ready on disk from the sentence being read.
    @Published private(set) var preparedMinutes = 0

    /// True while the book is being read in the default voice because the
    /// natural voice ran out of saved audio with the app off screen. The
    /// reader says so, and why.
    @Published private(set) var readingInStandInVoice = false {
        didSet { if readingInStandInVoice != oldValue { updateNowPlaying() } }
    }

    /// Set when the stand-in voice takes over and kept until she has read
    /// why: by the time she opens the app, her voice is already back.
    @Published private(set) var standInNotice: StandInReason?

    /// Why the default voice is reading instead of the natural one.
    enum StandInReason {
        /// The phone is locked, and nothing was saved for this part.
        case offScreen
        /// It is still starting, which takes a minute after an update.
        case gettingReady
        /// It would not start on this phone.
        case gaveUp

        init?(_ error: Error) {
            switch error {
            case SpeechEngineError.needsScreen: self = .offScreen
            case SpeechEngineError.notReady(let gaveUp): self = gaveUp ? .gaveUp : .gettingReady
            default: return nil
            }
        }
    }

    func dismissStandInNotice() { standInNotice = nil }

    /// The app came back to the screen: the natural voice can work again.
    func appReturnedToScreen() {
        NaturalVoice.isBlockedOffScreen = false
        guard NaturalVoice.isNatural(voice) else { return }
        // Sentences queued in the stand-in voice play out; the rest are
        // made in her voice again.
        startPump()
    }

    /// True while sentences are being rendered, for the screen or for later.
    var isRendering: Bool { pumpTask != nil }

    /// Power was connected, or the phone cooled down: see if there is audio
    /// to prepare.
    func powerSourceChanged() {
        startPump()
    }

    // MARK: - Settings

    var voice: String = SpeechEngine.defaultVoice {
        didSet {
            guard voice != oldValue else { return }
            // Throw away audio already rendered in the old voice.
            rendered.removeAll()
            readingInStandInVoice = false
            standInNotice = nil
            refreshPrepared()
            guard book != nil else { return }
            seek(to: currentIndex)
        }
    }

    /// Reading speed, 0.5 to 2. The voice itself speaks faster or slower,
    /// which sounds natural; stretching recorded audio would sound phasey.
    /// Sentences already rendered at the old speed are rendered again.
    var rate: Float = 1.0 {
        didSet {
            rate = min(2.0, max(0.5, rate))
            guard rate != oldValue else { return }
            rendered.removeAll()
            refreshPrepared()
            if book != nil { seek(to: currentIndex) }
            updateNowPlaying()
        }
    }

    /// Sentences after which a paragraph ends, for a longer pause.
    private(set) var paragraphEnds: Set<Int> = []

    /// Called whenever the reading position changes: book id, sentence
    /// index, sentence text, and whether it must be saved right away (a
    /// pause or a jump) or can wait a few seconds (reading on).
    var onPositionChanged: (@MainActor (UUID, Int, String, Bool) -> Void)?

    // MARK: - Audio graph

    private let engine: SpeechEngine
    private let audioEngine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format: AVAudioFormat

    // MARK: - Queue bookkeeping

    /// Seconds of rendered audio to keep queued ahead of the listener, like a
    /// video player's buffer. Rendering runs about three times faster than
    /// speech, so the buffer fills quickly and is topped up as it plays.
    private let bufferAheadSeconds = 30.0
    /// The same for the natural voice off screen. One long sentence can take
    /// it half a minute there, and the queue must outlast that.
    private let offScreenBufferSeconds = 120.0
    /// Off screen, with nothing saved for the next sentence, the natural
    /// voice still gets to make it while at least this much is queued. Below
    /// it, the default voice takes over.
    private let standInBelowSeconds = 45.0
    /// How much the stand-in voice queues. It renders over ten times faster
    /// than it speaks, so this is plenty.
    private let standInBufferSeconds = 16.0
    /// While paused, only this much is rendered: enough for play to be
    /// instant, without rendering half a minute of audio for every chapter
    /// she taps while finding her place. Rendering is what uses the battery.
    private let pausedBufferSeconds = 10.0
    /// With this much audio in hand there is no hurry, so rendering runs at
    /// a background priority, which lets the phone use its efficiency cores.
    /// Below it, rendering goes back to full speed.
    private let relaxedBufferSeconds = 14.0
    /// Whole sentences already rendered in the current voice and speed, by
    /// sentence. Going back a sentence, or skipping one, plays from here
    /// instead of rendering the same audio again.
    private var rendered: [Int: [Float]] = [:]
    /// The most audio `rendered` keeps: about 90 seconds, 9 MB.
    private let renderedLimit = Int(SpeechEngine.sampleRate * 90)
    /// Audio on disk for the open book in the current voice and speed.
    private var prepared: PreparedAudio?
    /// How far ahead audio is prepared while charging: three hours, about
    /// 65 MB.
    private let preparedAheadSeconds = 3 * 3600.0
    /// Prepared sentences this far behind the reader are kept, for going back.
    private let preparedKeepBehind = 30
    /// Set when prepared audio could not be saved (the phone is full), so
    /// rendering for later stops until the next book is opened.
    private var preparingFailed = false
    /// Seconds of audio queued on the player and not yet heard.
    private var queuedSeconds = 0.0
    /// Below this much buffered audio, sentences are rendered a clause at a
    /// time, so each piece is ready before the one before it finishes
    /// playing. Above it, whole sentences, for the most natural delivery.
    private let lowBufferSeconds = 8.0
    /// When the listener last asked for sound from an empty buffer (play,
    /// skip, voice or speed change), to measure how quickly it came.
    private var waitingSince: ContinuousClock.Instant?
    private let log = Logger(subsystem: "com.kaczmarowski.arcvoice", category: "player")

    /// Bumped on every seek or stop. Anything still in flight from an older
    /// generation (a render, a buffer callback) sees the mismatch and is ignored.
    private var generation = 0
    private var nextToSynthesize = 0
    private var pumpTask: Task<Void, Never>?
    #if os(iOS)
    private var interruptedWhilePlaying = false
    #endif
    private var observers: [NSObjectProtocol] = []

    // MARK: - Setup

    init(engine: SpeechEngine) {
        self.engine = engine
        // 24 kHz mono float is a valid format, so this cannot fail in practice.
        self.format = AVAudioFormat(standardFormatWithSampleRate: SpeechEngine.sampleRate, channels: 1)!

        audioEngine.attach(node)
        audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)

        registerRemoteCommands()
        registerNotifications()
    }

    // MARK: - Opening a book

    func open(book: Book, sentences: [String], paragraphEnds: Set<Int>, chapters: [Chapter], startIndex: Int) {
        stopAudio()
        self.book = book
        self.sentences = sentences
        self.paragraphEnds = paragraphEnds
        self.chapters = chapters
        self.pagination = Pagination(sentences: sentences, pageCount: book.pageCount)
        self.rendered.removeAll()
        self.preparingFailed = false
        self.preparedMinutes = 0
        self.sleepTimer = nil
        self.sleepMinutesLeft = nil
        self.sleepReturnPoint = nil
        self.timedFence = nil
        refreshPrepared()
        self.currentIndex = min(max(0, startIndex), max(0, sentences.count - 1))
        self.nextToSynthesize = currentIndex
        self.state = .paused
        self.lastError = nil
        updateNowPlaying()
        // Start buffering now, so pressing play is instant.
        startPump()
    }

    /// The voice finished loading: start buffering the open book.
    func voiceDidLoad() {
        startPump()
    }

    func close() {
        stopAudio()
        book = nil
        sentences = []
        paragraphEnds = []
        chapters = []
        pagination = .empty
        rendered.removeAll()
        prepared = nil
        preparedMinutes = 0
        sleepTimer = nil
        sleepMinutesLeft = nil
        sleepReturnPoint = nil
        timedFence = nil
        currentIndex = 0
        state = .idle
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: - Transport

    func play() {
        guard book != nil, !sentences.isEmpty else { return }
        if state == .playing { return }
        if state == .finished {
            generation += 1
            pumpTask?.cancel()
            pumpTask = nil
            currentIndex = 0
            nextToSynthesize = 0
            queuedSeconds = 0
        }
        do {
            #if os(iOS)
            // The Mac has no audio session to configure.
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            #endif
            if !audioEngine.isRunning {
                audioEngine.prepare()
                try audioEngine.start()
            }
        } catch {
            lastError = "Audio could not start: \(error.localizedDescription)"
            return
        }
        node.play()
        state = .playing
        lastError = nil
        isBuffering = queuedSeconds == 0
        if queuedSeconds == 0 { waitingSince = .now }
        log.info("play: \(self.queuedSeconds, format: .fixed(precision: 1))s already buffered")
        updateNowPlaying()
        startPump()
    }

    func pause() {
        guard state == .playing else { return }
        node.pause()
        audioEngine.pause()
        state = .paused
        isBuffering = false
        reportPosition()
        updateNowPlaying()
    }

    func togglePlayPause() {
        if state == .playing { pause() } else { play() }
    }

    /// Jumps to a sentence. Keeps playing if it was playing.
    func seek(to index: Int) {
        guard !sentences.isEmpty else { return }
        let wasPlaying = state == .playing
        let target = min(max(0, index), sentences.count - 1)

        generation += 1
        pumpTask?.cancel()
        pumpTask = nil
        // Stopping the node drops every buffer that was queued on it.
        node.stop()

        currentIndex = target
        nextToSynthesize = target
        queuedSeconds = 0
        timedFence = nil
        isPreparing = false
        isBuffering = wasPlaying
        if state == .finished { state = .paused }
        reportPosition()
        updateNowPlaying()

        if wasPlaying {
            node.play()
            waitingSince = .now
        }
        startPump()
    }

    func skip(by delta: Int) {
        seek(to: currentIndex + delta)
    }

    // MARK: - Rendering pump

    /// Makes sure `prepared` is the audio on disk for the open book in the
    /// current voice and speed.
    private func refreshPrepared() {
        guard let book else {
            prepared = nil
            return
        }
        if let prepared, prepared.matches(bookID: book.id, voice: voice, rate: rate) { return }
        prepared = PreparedAudio(bookID: book.id, voice: voice, rate: rate)
        preparedMinutes = 0
    }

    /// Updates how much prepared audio is ready from the reader's position.
    private func refreshPreparedMinutes(_ cache: PreparedAudio) async {
        let ready = await cache.secondsReady(from: currentIndex)
        guard cache === prepared else { return }
        let minutes = Int(ready / 60)
        if preparedMinutes != minutes { preparedMinutes = minutes }
    }

    /// True if audio may be rendered for later right now: on mains power,
    /// with the phone not running hot.
    ///
    /// The natural voice also saves ahead on battery: with the phone locked
    /// it works slower than it speaks, so she needs a head start.
    private var canPrepareAhead: Bool {
        guard preparesAhead, !preparingFailed, prepared != nil, PowerSource.isCool else { return false }
        if NaturalVoice.isNatural(voice) {
            // Shown to keep up with the phone locked: saving ahead would
            // only cost battery and heat.
            if NaturalVoice.processorSpeed != nil, NaturalVoice.keepsUpOffScreen(at: rate) {
                return PowerSource.isPluggedIn
            }
            // Off screen, once the stand-in voice has taken over it stays:
            // saving a sentence here and there would switch voices back and
            // forth in the middle of a page.
            if ScreenGate.shared.isOnScreen { return true }
            guard NaturalVoice.canWorkOffScreen, !readingInStandInVoice else { return false }
            // If it keeps up by itself, saving ahead would only use battery.
            return !NaturalVoice.keepsUpOffScreen(at: rate) || PowerSource.isPluggedIn
        }
        return PowerSource.isPluggedIn
    }

    /// How far ahead to save from where she is.
    private var prepareLimitSeconds: Double {
        guard NaturalVoice.isNatural(voice) else { return preparedAheadSeconds }
        // On the charger, the whole book. On battery, the next hour.
        return PowerSource.isPluggedIn ? 48 * 3600.0 : 60 * 60.0
    }

    /// True while the natural voice is off screen and slower than it speaks.
    private var isNaturalOffScreen: Bool {
        NaturalVoice.isNatural(voice) && !ScreenGate.shared.isOnScreen && !NaturalVoice.keepsUpOffScreen(at: rate)
    }

    private enum PumpResult {
        /// Nothing more to render for now.
        case done
        /// The buffer ran low during a background-priority run: start again
        /// at full priority.
        case hurry
        /// The buffer is full and there is audio to prepare for later: start
        /// again at background priority.
        case relax
    }

    /// - Parameter relaxed: nil to choose from how much is buffered.
    private func startPump(relaxed chosen: Bool? = nil) {
        guard pumpTask == nil, book != nil, state == .playing || state == .paused else { return }
        let pumpGeneration = generation
        let relaxed = chosen ?? (queuedSeconds >= relaxedBufferSeconds)
        // Off screen the natural voice needs the fast cores even with a full
        // buffer: every second it gains is one more in her voice.
        pumpTask = Task(priority: relaxed && !isNaturalOffScreen ? .utility : .userInitiated) { [weak self] in
            await self?.pump(generation: pumpGeneration, relaxed: relaxed)
        }
    }

    private func pump(generation pumpGeneration: Int, relaxed: Bool) async {
        let result = await render(generation: pumpGeneration, relaxed: relaxed)
        guard pumpGeneration == generation else { return }
        pumpTask = nil
        switch result {
        case .done:
            isPreparing = false
        case .hurry:
            isPreparing = false
            startPump(relaxed: false)
        case .relax:
            startPump(relaxed: true)
        }
    }

    /// True if the player's queue wants the next sentence: the buffer is
    /// short of its target, and the sleep timer has not fenced it off.
    private var queueWantsMore: Bool {
        guard nextToSynthesize < sentences.count else { return false }
        if let fence = sleepFence, nextToSynthesize > fence { return false }
        // The stand-in voice queues little, so her voice is back within
        // seconds of opening the app.
        let playing = readingInStandInVoice
            ? standInBufferSeconds : isNaturalOffScreen ? offScreenBufferSeconds : bufferAheadSeconds
        let wanted = state == .playing ? playing : pausedBufferSeconds
        return queuedSeconds < wanted || nextToSynthesize <= currentIndex + 1
    }

    /// Renders and saves the next sentence that is not on disk yet. Returns
    /// nil to carry on, or how the pump should end.
    private func saveNext(
        generation pumpGeneration: Int, relaxed: Bool, pruned: inout Bool
    ) async -> PumpResult? {
        guard canPrepareAhead, let cache = prepared else { return .done }
        if !relaxed { return .relax }
        if !pruned {
            pruned = true
            await cache.prune(before: currentIndex - preparedKeepBehind)
        }
        let wanted = await cache.nextMissing(
            from: nextToSynthesize, sentenceCount: sentences.count, limit: prepareLimitSeconds)
        guard pumpGeneration == generation, !Task.isCancelled, let index = wanted else { return .done }
        if !isPreparing { isPreparing = true }

        let started = ContinuousClock.now
        let offScreen = isNaturalOffScreen
        var samples: [Float]
        do {
            samples = try await engine.synthesize(
                sentences[index], voice: voice, speed: rate,
                after: paragraphEnds.contains(index) ? .paragraph : .sentence, forLater: true,
                upcoming: comingUp(after: index))
        } catch SpeechEngineError.notLoaded {
            return .done
        } catch SpeechEngineError.needsScreen {
            // The app left the screen. While the book plays, the pump starts
            // again with the next buffer and goes on without the screen.
            return .done
        } catch SpeechEngineError.notReady {
            return .done
        } catch SpeechEngineError.interrupted {
            return pumpGeneration == generation && !Task.isCancelled ? nil : .done
        } catch where NaturalVoice.isNatural(voice) {
            // Never save a gap in her voice: read live, another voice fills it.
            log.error("could not save \(index): \(String(describing: error))")
            return .done
        } catch {
            // The same beat of silence it gets when read live.
            samples = [Float](repeating: 0, count: Int(SpeechEngine.sampleRate * 0.3))
        }
        guard pumpGeneration == generation, !Task.isCancelled else { return .done }
        if offScreen {
            let audio = Double(samples.count) / SpeechEngine.sampleRate
            log.info("saved \(index) off screen: \(audio, format: .fixed(precision: 2))s of audio in \(started.duration(to: .now).description), buffer \(self.queuedSeconds, format: .fixed(precision: 1))s")
        }
        guard await cache.store(samples, for: index) else {
            if pumpGeneration == generation { preparingFailed = true }
            log.error("prepared audio could not be saved; preparing stops for this book")
            return .done
        }
        guard pumpGeneration == generation else { return .done }
        await refreshPreparedMinutes(cache)
        return nil
    }

    /// Fills the player's queue up to `bufferAheadSeconds` of audio, then,
    /// on mains power, prepares audio for later. It is started again each
    /// time a buffer finishes playing.
    ///
    /// Each sentence comes from the cheapest place that has it: memory (she
    /// just went back a sentence), disk (prepared while charging), and only
    /// then the voice itself.
    ///
    /// Like a video player, rendering adapts to how much is buffered.
    /// Starting from an empty buffer (a new book, a skip, a voice or speed
    /// change) or running low, sentences are rendered in clause-sized pieces
    /// with a short first piece, so speech starts within a second and each
    /// piece arrives before the last one finishes. With a few seconds in
    /// hand it renders whole sentences again.
    private func render(generation pumpGeneration: Int, relaxed: Bool) async -> PumpResult {
        if let cache = prepared {
            await refreshPreparedMinutes(cache)
        }
        var pruned = false
        while !Task.isCancelled, pumpGeneration == generation, state == .playing || state == .paused {
            guard queueWantsMore else {
                // The queue is full. With power to spare, render for later.
                if let result = await saveNext(generation: pumpGeneration, relaxed: relaxed, pruned: &pruned) {
                    return result
                }
                continue
            }
            if relaxed, queuedSeconds < relaxedBufferSeconds { return .hurry }

            let index = nextToSynthesize
            // A timed sleep timer: once what is queued covers the time left,
            // this sentence is the first one that will not be played.
            if case .minutes = sleepTimer, timedFence == nil, index > currentIndex, queuedSeconds >= sleepSecondsLeft {
                timedFence = index - 1
                continue
            }
            if let samples = rendered[index] {
                // Rendered before the listener jumped: play it again as it is.
                if index == currentIndex { isBuffering = false }
                waitingSince = nil
                schedule(samples, index: index, endsSentence: true, generation: pumpGeneration)
                nextToSynthesize = index + 1
                continue
            }
            if let cache = prepared, let samples = await cache.samples(for: index) {
                // Prepared while charging: nothing to render.
                guard pumpGeneration == generation, !Task.isCancelled else { return .done }
                if readingInStandInVoice { readingInStandInVoice = false }
                if index == currentIndex { isBuffering = false }
                waitingSince = nil
                schedule(samples, index: index, endsSentence: true, generation: pumpGeneration)
                nextToSynthesize = index + 1
                continue
            }
            guard pumpGeneration == generation, !Task.isCancelled else { return .done }
            if isNaturalOffScreen, queuedSeconds > standInBelowSeconds, canPrepareAhead {
                if let result = await saveNext(generation: pumpGeneration, relaxed: relaxed, pruned: &pruned) {
                    return result
                }
                continue
            }
            let text = sentences[index]
            let voiceName = voice
            let speed = rate
            let after: SpeechEngine.After = paragraphEnds.contains(index) ? .paragraph : .sentence
            var pieces: [(text: String, after: SpeechEngine.After)] = [(text, after)]
            // The Neural Engine voice is already working on whole sentences
            // ahead, so only the very first one is worth cutting up.
            let speaksAhead = NaturalVoice.isNatural(voiceName) && NaturalVoice.engine == .neural
            if queuedSeconds < (speaksAhead ? 0.5 : lowBufferSeconds) {
                let parts = Self.clausePieces(text, shortFirst: queuedSeconds == 0)
                pieces = parts.enumerated().map { number, part in
                    (part, number == parts.count - 1 ? after : .clause)
                }
            }
            if index == currentIndex, state == .playing { isBuffering = true }

            var whole: [Float]? = []
            for (number, piece) in pieces.enumerated() {
                var samples: [Float]
                let started = ContinuousClock.now
                do {
                    do {
                        samples = try await engine.synthesize(
                            piece.text, voice: voiceName, speed: speed, after: piece.after,
                            upcoming: pieces[(number + 1)...].map(\.text) + comingUp(after: index))
                        if readingInStandInVoice, pumpGeneration == generation {
                            readingInStandInVoice = false
                            if standInNotice == .gettingReady { standInNotice = nil }
                        }
                    } catch SpeechEngineError.notLoaded {
                        throw SpeechEngineError.notLoaded
                    } catch where NaturalVoice.isNatural(voiceName) && pumpGeneration == generation && !Task.isCancelled {
                        // Her voice cannot read this now. The story goes on
                        // in the default voice, never in silence, and is not
                        // kept as if it were hers.
                        samples = try await engine.synthesize(
                            piece.text, voice: SpeechEngine.defaultVoice, speed: speed, after: piece.after)
                        whole = nil
                        if pumpGeneration == generation, let reason = StandInReason(error) {
                            if !readingInStandInVoice || (reason == .gaveUp && standInNotice == .gettingReady) {
                                standInNotice = reason
                                log.info("reading on in the default voice from sentence \(index): \(String(describing: error))")
                            }
                            readingInStandInVoice = true
                        }
                    }
                } catch SpeechEngineError.notLoaded {
                    // Buffering starts again once the voice has loaded.
                    return .done
                } catch {
                    // One piece the voice cannot read must not stop the book.
                    // Log it and pass over it with a beat of silence.
                    guard pumpGeneration == generation else { return .done }
                    log.error("skipped sentence \(index): \(error.localizedDescription)")
                    samples = [Float](repeating: 0, count: Int(SpeechEngine.sampleRate * 0.3))
                    whole = nil
                }

                // A seek, or a voice or speed change, may have happened meanwhile.
                guard pumpGeneration == generation, !Task.isCancelled else { return .done }
                let took = started.duration(to: .now)
                let audio = Double(samples.count) / SpeechEngine.sampleRate
                log.info(
                    "rendered \(index)\(pieces.count > 1 ? " piece \(number + 1)/\(pieces.count)" : ""): \(audio, format: .fixed(precision: 2))s of audio in \(took.description), buffer \(self.queuedSeconds + audio, format: .fixed(precision: 1))s\(relaxed ? ", relaxed" : "")"
                )
                if let waited = waitingSince, state == .playing {
                    log.info("sound started \(waited.duration(to: .now).description) after asking")
                    waitingSince = nil
                }
                if index == currentIndex { isBuffering = false }
                whole?.append(contentsOf: samples)
                schedule(
                    samples, index: index, endsSentence: number == pieces.count - 1, generation: pumpGeneration)
            }
            if let whole { remember(whole, for: index) }
            nextToSynthesize = index + 1
        }
        return .done
    }

    /// The next few sentences, for a voice that can work on several at once.
    private func comingUp(after index: Int) -> [String] {
        let last = min(index + 5, sentences.count - 1, sleepFence ?? .max)
        guard index < last else { return [] }
        return ((index + 1)...last).filter { rendered[$0] == nil }.map { sentences[$0] }
    }

    /// Keeps a rendered sentence for a while, in case the listener goes back
    /// to it. Sentences far from the one being read are dropped first.
    private func remember(_ samples: [Float], for index: Int) {
        rendered[index] = samples
        var total = rendered.values.reduce(0) { $0 + $1.count }
        guard total > renderedLimit else { return }
        // Behind the listener goes before ahead: what is ahead will be played.
        let current = currentIndex
        let farthestFirst = rendered.keys.sorted {
            let first = $0 < current ? (current - $0) * 8 : $0 - current
            let second = $1 < current ? (current - $1) * 8 : $1 - current
            return first > second
        }
        for key in farthestFirst where total > renderedLimit && key != index {
            total -= rendered.removeValue(forKey: key)?.count ?? 0
        }
    }

    /// A sentence cut into pieces for rendering while the buffer is low.
    /// Cuts prefer clause breaks (comma, semicolon, colon, dash) and fall
    /// back to the space between two words. With `shortFirst` (nothing
    /// buffered at all) the pieces grow: about 20 to 40 characters, then up
    /// to 65, 110 and 140, so the first sound comes fast and each piece lasts
    /// long enough to cover rendering the next (measured: a piece renders in
    /// well under half the time it takes to speak, plus a fixed moment).
    /// Otherwise pieces are up to 140 characters.
    static func clausePieces(_ text: String, shortFirst: Bool) -> [String] {
        let sizes = shortFirst ? [(20, 40), (30, 65), (40, 110)] : []
        var pieces: [String] = []
        var rest = Array(text.trimmingCharacters(in: .whitespaces))
        while !rest.isEmpty {
            let (minimum, limit) = pieces.count < sizes.count ? sizes[pieces.count] : (40, 140)
            // Not worth cutting: what is left is barely over the limit.
            if rest.count <= limit + 20 {
                pieces.append(String(rest))
                break
            }
            let upper = min(limit, rest.count - 12)
            var cut: Int?
            if minimum < upper {
                for index in minimum..<upper where isClauseBreak(rest, at: index) {
                    cut = index + 1
                }
                if cut == nil {
                    let target = limit * 4 / 5
                    cut = (minimum..<upper).filter { rest[$0] == " " }
                        .min(by: { abs($0 - target) < abs($1 - target) })
                }
            }
            guard let cut else {
                pieces.append(String(rest))
                break
            }
            pieces.append(String(rest[..<cut]).trimmingCharacters(in: .whitespaces))
            rest = Array(String(rest[cut...]).trimmingCharacters(in: .whitespaces))
        }
        return pieces.filter { !$0.isEmpty }
    }

    private static func isClauseBreak(_ characters: [Character], at index: Int) -> Bool {
        let mark = characters[index]
        if mark == "\u{2014}" || mark == "\u{2013}" { return true }
        return [",", ";", ":"].contains(mark) && index + 1 < characters.count && characters[index + 1] == " "
    }

    /// Queues rendered audio for sentence `index`: all of it, or its opening
    /// clause when `endsSentence` is false. The engine has already trimmed it
    /// and added the pause that follows it.
    private func schedule(_ samples: [Float], index: Int, endsSentence: Bool, generation scheduledGeneration: Int) {
        let totalFrames = max(1, samples.count)
        let seconds = Double(totalFrames) / SpeechEngine.sampleRate

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)),
              let channel = buffer.floatChannelData?[0] else {
            // Could not build a buffer. Treat the sentence as already spoken so
            // the book does not stall on it.
            if endsSentence { bufferFinished(index: index, seconds: 0, endsSentence: true, generation: scheduledGeneration) }
            return
        }
        queuedSeconds += seconds
        buffer.frameLength = AVAudioFrameCount(totalFrames)
        channel[0] = 0
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                channel.update(from: base, count: samples.count)
            }
        }

        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.bufferFinished(
                    index: index, seconds: seconds, endsSentence: endsSentence, generation: scheduledGeneration)
            }
        }
    }

    private func bufferFinished(index: Int, seconds: Double, endsSentence: Bool, generation finishedGeneration: Int) {
        // Buffers dropped by a seek also call back. Ignore those.
        guard finishedGeneration == generation else { return }
        queuedSeconds = max(0, queuedSeconds - seconds)
        countDownSleep(by: seconds)
        guard endsSentence else {
            startPump()
            return
        }

        if index + 1 >= sentences.count {
            finishBook()
            return
        }
        // Read before the position moves: the end of a chapter is judged
        // from the sentence that just finished.
        let asleep = index == sleepFence
        currentIndex = index + 1
        if asleep {
            fallAsleep()
            return
        }
        // She has carried on well past where the sleep timer stopped.
        if sleepReturnPoint != nil, currentIndex > sleptAt + 40 { sleepReturnPoint = nil }
        // Reading on: the position is saved every few seconds, not every sentence.
        reportPosition(urgent: false)
        updateNowPlaying()
        startPump()
    }

    private func finishBook() {
        generation += 1
        pumpTask?.cancel()
        pumpTask = nil
        node.stop()
        audioEngine.pause()
        queuedSeconds = 0
        sleepTimer = nil
        sleepMinutesLeft = nil
        timedFence = nil
        currentIndex = max(0, sentences.count - 1)
        state = .finished
        isBuffering = false
        reportPosition()
        updateNowPlaying()
    }

    private func stopAudio() {
        generation += 1
        pumpTask?.cancel()
        pumpTask = nil
        node.stop()
        if audioEngine.isRunning { audioEngine.pause() }
        queuedSeconds = 0
        isBuffering = false
        isPreparing = false
    }

    private func reportPosition(urgent: Bool = true) {
        guard let book, sentences.indices.contains(currentIndex) else { return }
        onPositionChanged?(book.id, currentIndex, sentences[currentIndex], urgent)
    }

    // MARK: - Lock screen and headphone controls

    private func registerRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.play() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.togglePlayPause() }
            return .success
        }
        // "Next" and "previous" move one sentence. Previous is the useful one:
        // a double or triple tap on AirPods replays what she just missed.
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.skip(by: 1) }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.skip(by: -1) }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard let book else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        // The lock screen shows the chapter and page under the book's title.
        let page = "Page \(currentPage) of \(pagination.pageCount)"
        var detail = currentChapter.map { "\($0.title) \u{00B7} \(page)" } ?? page
        // Locked is where the stand-in voice happens, so say it there too.
        if readingInStandInVoice { detail = "Juniper is reading for now \u{00B7} " + detail }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: book.title,
            MPMediaItemPropertyArtist: detail,
            MPNowPlayingInfoPropertyPlaybackRate: state == .playing ? Double(rate) : 0.0,
        ]
        #if os(macOS)
        // On the Mac the system only routes the keyboard's media keys to an
        // app that says whether it is playing.
        MPNowPlayingInfoCenter.default().playbackState = state == .playing ? .playing : .paused
        #endif
    }

    // MARK: - Interruptions and route changes

    private func registerNotifications() {
        let center = NotificationCenter.default

        #if os(iOS)
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let info = notification.userInfo
            let typeValue = info?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsValue = info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                self?.handleInterruption(typeValue: typeValue, optionsValue: optionsValue)
            }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleRouteChange(reasonValue: reasonValue)
            }
        })
        #endif

        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleEngineReset()
            }
        })
    }

    #if os(iOS)
    /// A phone call, Siri or an alarm took the audio away.
    private func handleInterruption(typeValue: UInt?, optionsValue: UInt) {
        guard let typeValue, let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            interruptedWhilePlaying = state == .playing
            if interruptedWhilePlaying { pause() }
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            if interruptedWhilePlaying, options.contains(.shouldResume) { play() }
            interruptedWhilePlaying = false
        @unknown default:
            break
        }
    }

    /// Headphones unplugged or AirPods taken out: stop instead of blasting the
    /// book out of the phone speaker.
    private func handleRouteChange(reasonValue: UInt?) {
        guard let reasonValue,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
        if reason == .oldDeviceUnavailable { pause() }
    }
    #endif

    /// The audio hardware changed underneath the engine, which stops it.
    /// Restart from the current sentence if she was listening.
    private func handleEngineReset() {
        guard state == .playing else { return }
        state = .paused
        seek(to: currentIndex)
        play()
    }
}
