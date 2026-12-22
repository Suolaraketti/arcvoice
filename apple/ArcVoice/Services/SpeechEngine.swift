import ArcVoiceCore
import Foundation
import os

enum SpeechEngineError: LocalizedError {
    case notLoaded
    case download(String)
    case engine(String)
    /// The natural voice can only make audio while the app is on screen.
    case needsScreen
    /// Saving off screen was cut short: the app is back on screen, or she
    /// moved elsewhere in the book. Nothing is wrong; try again.
    case interrupted
    /// The Neural Engine voice is still being prepared, or, if it gave up,
    /// could not be. Another voice reads meanwhile.
    case notReady(gaveUp: Bool)
    /// Too little storage to prepare Rosewater, in bytes.
    case needsRoom(needed: Int64, free: Int64)

    var errorDescription: String? {
        switch self {
        case .notLoaded: return "The voice is not loaded yet."
        case .download(let detail): return "The voice could not be downloaded. \(detail)"
        case .engine(let detail): return detail
        case .needsScreen: return "The natural voice can only make new audio while ArcVoice is on screen."
        case .interrupted: return "The natural voice was interrupted."
        case .notReady(let gaveUp):
            return gaveUp ? "\(NaturalVoice.nameAtStart) could not be started." : "\(NaturalVoice.nameAtStart) is still getting ready."
        case .needsRoom(let needed, let free):
            let size = { (bytes: Int64) in String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }
            return "This device is low on storage. \(NaturalVoice.nameAtStart) needs about \(size(needed)) free to get ready, and there is \(size(free)). Make some room, then try again. Your books are safe, and Juniper keeps reading."
        }
    }
}

/// The voices: the same Rust engine the Windows app uses, running on this
/// device. It prepares each sentence for speech (times, numbers, names),
/// renders it, and adds the pause that should follow it. One engine
/// everywhere means a fix reaches every platform at once.
///
/// The app speaks with Phonon's voices (about 70 MB, downloaded once). The
/// engine can also run Kokoro, which earlier versions used as the default;
/// she disliked it in a listening comparison, so the app no longer loads it
/// and gives its space back.
///
/// An actor because the engine is not thread safe and each render blocks for
/// a moment; this keeps every call in a single queue, off the main thread.
actor SpeechEngine {

    private let log = Logger(subsystem: "com.kaczmarowski.arcvoice", category: "voice")

    /// The engine always produces 24 kHz mono audio.
    static let sampleRate: Double = 24_000
    /// Her favourite in listening.
    static let defaultVoice = "phonon/Juniper"

    struct Voice: Hashable, Sendable {
        let id: String
        /// "Harper (US, female)".
        let label: String

        /// One of the natural (LFM3) voices, with their own rules: see `NaturalVoice`.
        var isNatural: Bool { NaturalVoice.isNatural(id) }
    }

    private var engine: OpaquePointer?
    private var voices: [Voice] = []
    /// The natural voice, loaded the first time one of its voices speaks.
    private var natural: NaturalVoiceModel?
    /// Its Neural Engine version, on devices that use that one.
    private var neural: NeuralVoiceModel?
    private var neuralLoading: Task<NeuralVoiceModel, Error>?
    private var neuralLoadBegan = ContinuousClock.now
    /// Failed starts since the app opened. Each one can take a minute and
    /// write hundreds of megabytes, so after `neuralTries` it stops. If it
    /// gave up last time too, one try is enough to find out.
    private var neuralFailures = UserDefaults.standard.bool(forKey: SpeechEngine.gaveUpKey) ? 1 : 0
    private static let neuralTries = 2
    private static let gaveUpKey = "rosewaterGaveUp"
    /// A normal start takes a few seconds, which is worth waiting for. The
    /// first one in each version of the app is known to be slow.
    private static let startedInKey = "rosewaterStartedIn"
    private static let thisBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    private var neuralPatience: Duration {
        UserDefaults.standard.string(forKey: Self.startedInKey) == Self.thisBuild ? .seconds(6) : .seconds(1)
    }

    deinit {
        if let engine { arcvoice_engine_close(engine) }
    }

    /// Two performance cores on an iPhone; more threads only add heat. Phonon
    /// renders well over ten times faster than it speaks on two.
    private static var threads: UInt32 {
        #if os(iOS)
        return 2
        #else
        return UInt32(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2)))
        #endif
    }

    /// The voice files sit in Application Support, not Caches, so iOS never
    /// deletes them to free space and forces a download in the middle of a book.
    private static func directory(_ name: String) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var directory = support.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // They can always be downloaded again, so keep them out of iCloud backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        // The earlier CoreML voice is no longer used. Give its space back.
        try? FileManager.default.removeItem(at: support.appendingPathComponent("KokoroModel", isDirectory: true))
        return directory
    }

    private static func phononDirectory() throws -> URL { try directory("Phonon") }

    /// Loads the voices, downloading them the first time. Returns them,
    /// best first.
    func load(progress: @escaping @Sendable (Double, String) -> Void) async throws -> [Voice] {
        if engine != nil { return voices }

        let phonon = try Self.phononDirectory()
        try await Self.download(Self.files(arcvoice_phonon_downloads()), into: phonon, progress: progress)
        progress(1, "Loading the voice")

        var error: UnsafeMutablePointer<CChar>?
        guard let opened = arcvoice_engine_open(phonon.path, nil, nil, Self.threads, &error) else {
            throw SpeechEngineError.engine(Self.take(error) ?? "The voice could not be loaded.")
        }
        engine = opened
        voices = readVoices()
        if NaturalVoice.isUsable { voices = NaturalVoice.voices + voices }
        // Kokoro's files (about 350 MB) are no longer used. Only once the
        // voices that replace it are loaded, give that space back.
        if !voices.isEmpty { Self.removeKokoroFiles() }
        // The first render is slower than the rest. Take that hit now.
        _ = try? await synthesize("Ready.", voice: Self.defaultVoice, speed: 1, after: .sentence)
        return voices
    }

    private static func removeKokoroFiles() {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        else { return }
        try? FileManager.default.removeItem(at: support.appendingPathComponent("KokoroONNX", isDirectory: true))
    }

    private func readVoices() -> [Voice] {
        guard let engine else { return [] }
        return (Self.take(arcvoice_engine_voices(engine)) ?? "")
            .split(separator: "\n")
            .compactMap { line in
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard fields.count == 3 else { return nil }
                return Voice(id: String(fields[0]), label: String(fields[1]))
            }
    }

    /// What follows a rendered piece, which sets the pause after it.
    enum After {
        case sentence
        case paragraph
        /// The first part of a sentence, played early so reading starts sooner.
        case clause

        var code: UInt32 {
            switch self {
            case .sentence: return UInt32(ARCVOICE_AFTER_SENTENCE)
            case .paragraph: return UInt32(ARCVOICE_AFTER_PARAGRAPH)
            case .clause: return UInt32(ARCVOICE_AFTER_CLAUSE)
            }
        }
    }

    /// Renders text at 24 kHz, ready to play: the speech, then the pause that
    /// belongs after it. An unknown voice falls back to the default.
    ///
    /// A natural voice throws `needsScreen` when the app is not on screen;
    /// the caller decides what to read with instead. With `forLater`, it
    /// works off screen too, on the processor and slower than it speaks:
    /// for audio to save, not for a listener who is waiting.
    ///
    /// `upcoming` is what will probably be asked for next. On the Neural
    /// Engine the natural voice speaks several sentences for little more
    /// than the time of one, so it starts on those too.
    func synthesize(
        _ text: String, voice: String, speed: Float, after: After, forLater: Bool = false, upcoming: [String] = []
    ) async throws -> [Float] {
        guard let engine else { throw SpeechEngineError.notLoaded }
        if NaturalVoice.isNatural(voice), voices.contains(where: { $0.id == voice }) {
            return try await speakNaturally(text, voice: voice, speed: speed, after: after, forLater: forLater, upcoming: upcoming)
        }
        let chosen = voices.contains { $0.id == voice } ? voice : Self.defaultVoice
        var samples: UnsafeMutablePointer<Float>?
        var count = 0
        var error: UnsafeMutablePointer<CChar>?
        guard arcvoice_engine_render(engine, text, chosen, speed, after.code, &samples, &count, &error),
              let samples
        else {
            throw SpeechEngineError.engine(Self.take(error) ?? "The voice could not read that sentence.")
        }
        defer { arcvoice_samples_free(samples, count) }
        return Array(UnsafeBufferPointer(start: samples, count: count))
    }

    // MARK: - The natural voice

    /// Loads the Neural Engine version away from this actor. The first time
    /// after an install or an update, the system prepares the model for this
    /// device, which takes half a minute; the other voices, and audio that
    /// is already saved, must not wait for that.
    private func neuralModel() async throws -> NeuralVoiceModel {
        if let neural { return neural }
        if neuralLoading == nil {
            neuralLoadBegan = .now
            NaturalVoice.removeLeftovers()
        }
        let loading = neuralLoading ?? Task.detached(priority: .userInitiated) {
            #if DEBUG
            // For testing: -RosewaterLoadDelay 20 -RosewaterLoadFails YES
            Thread.sleep(forTimeInterval: UserDefaults.standard.double(forKey: "RosewaterLoadDelay"))
            if UserDefaults.standard.bool(forKey: "RosewaterLoadFails") { throw NeuralVoiceError.damaged("test") }
            #endif
            let model = try NeuralVoiceModel(directory: NaturalVoice.directory())
            // The first sentence also reads the opening of the prompt.
            _ = try model.speak("Ready.", male: false)
            // If the system could not prepare the model for the Neural
            // Engine, it may run it on the processor without a word, many
            // times slower. That is no start at all.
            _ = try model.speak("She looked up from the letter.", male: false)
            let step = (model.timing.language + model.timing.depth) / Double(max(model.timing.steps, 1))
            guard step < (ProcessInfo.processInfo.isLowPowerModeEnabled ? 0.25 : 0.12) else {
                throw SpeechEngineError.engine("\(NaturalVoice.nameAtStart) started, but far too slowly.")
            }
            return model
        }
        neuralLoading = loading
        do {
            let model = try await loading.value
            // Of everyone waiting, the first one here settles it.
            if neuralLoading == loading {
                neuralLoading = nil
                neural = model
                neuralFailures = 0
                UserDefaults.standard.removeObject(forKey: Self.gaveUpKey)
                UserDefaults.standard.set(Self.thisBuild, forKey: Self.startedInKey)
            }
            return neural ?? model
        } catch {
            if neuralLoading == loading {
                neuralLoading = nil
                neuralFailed(error)
            }
            throw error
        }
    }

    /// Setting up tries twice, since the parts that did get prepared are kept.
    /// What went wrong is said in words she can use; the log has the rest.
    private func neuralModelForSetup() async throws -> NeuralVoiceModel {
        if let model = try? await neuralModel() { return model }
        if let short = NaturalVoice.shortOfRoom(downloading: false) { throw short }
        try await Task.sleep(for: .seconds(2))
        if let model = try? await neuralModel() { return model }
        throw NaturalVoice.shortOfRoom(downloading: false)
            ?? SpeechEngineError.engine("\(NaturalVoice.nameAtStart) could not start this time. Restarting the phone can help. Juniper keeps reading, and nothing has to be downloaded again.")
    }

    private func neuralFailed(_ error: Error) {
        neuralFailures += 1
        log.error("natural voice did not start (\(self.neuralFailures)): \(String(describing: error))")
        if neuralFailures >= Self.neuralTries { UserDefaults.standard.set(true, forKey: Self.gaveUpKey) }
    }

    /// The model for reading aloud now. Waits a few seconds for a normal
    /// start; the first one after an install or an update takes a minute or
    /// more, and the book must not wait for that.
    private func neuralModelSoon() async throws -> NeuralVoiceModel {
        if let neural { return neural }
        if neuralLoading == nil {
            guard neuralFailures < Self.neuralTries else { throw SpeechEngineError.notReady(gaveUp: true) }
            Task { _ = try? await neuralModel() }
            await Task.yield()
        }
        while neural == nil, neuralLoadBegan.duration(to: .now) < neuralPatience {
            try await Task.sleep(for: .milliseconds(100))
            if neuralLoading == nil, neural == nil { break }
        }
        guard let neural else { throw SpeechEngineError.notReady(gaveUp: neuralFailures >= Self.neuralTries) }
        return neural
    }

    /// She asked for another try.
    func retryNaturalVoice() async {
        neuralFailures = min(neuralFailures, Self.neuralTries - 1)
        await warmUpNaturalVoice()
    }

    /// Gets the natural voice ready before it is needed.
    func warmUpNaturalVoice() async {
        guard NaturalVoice.engine == .neural, NaturalVoice.isUsable, neuralFailures < Self.neuralTries else { return }
        _ = try? await neuralModel()
    }

    /// The graphics version for where the app is now: on the graphics chip on
    /// screen, on the processor off it. Only one is ever in memory.
    private func naturalModel(mayUseProcessor: Bool) throws -> NaturalVoiceModel {
        let onScreen = ScreenGate.shared.isOnScreen
        guard onScreen || mayUseProcessor else { throw SpeechEngineError.needsScreen }
        if let natural, natural.onProcessor != onScreen { return natural }
        natural = nil
        if onScreen {
            natural = try ScreenGate.shared.whileOnScreen { try NaturalVoiceModel(directory: NaturalVoice.directory()) }
        } else {
            natural = try NaturalVoiceModel(directory: NaturalVoice.directory(), onProcessor: true)
        }
        guard let natural else { throw SpeechEngineError.needsScreen }
        return natural
    }

    private func speakNaturally(
        _ text: String, voice: String, speed: Float, after: After, forLater: Bool, upcoming: [String]
    ) async throws -> [Float] {
        let male = voice.hasSuffix("/male")
        let parts = NaturalVoice.parts(of: text)
        let breath = [Float](repeating: 0, count: Int(Self.sampleRate * 0.1))
        let started: ContinuousClock.Instant
        let offScreen: Bool
        /// Seconds of speech made, which may be for other sentences too.
        var made: Double?
        var samples: [Float]
        if NaturalVoice.engine == .neural {
            offScreen = !ScreenGate.shared.isOnScreen
            if offScreen, !NaturalVoice.canWorkOffScreen || !(forLater || NaturalVoice.keepsUpOffScreen(at: speed)) {
                throw SpeechEngineError.needsScreen
            }
            let model = try await neuralModelSoon()
            do {
                started = .now
                let next = upcoming.flatMap(NaturalVoice.parts)
                samples = []
                var frames = 0
                for (number, part) in parts.enumerated() {
                    if number > 0 { samples += breath }
                    samples += try model.speak(
                        part, male: male, upcoming: parts[(number + 1)...] + next, keepGoing: { !Task.isCancelled })
                    frames += model.timing.frames
                }
                made = Double(frames) * 0.08
            } catch NeuralVoiceError.stopped {
                throw SpeechEngineError.interrupted
            } catch NeuralVoiceError.tooLong {
                throw NeuralVoiceError.tooLong
            } catch where !ScreenGate.shared.isOnScreen {
                // iOS took the Neural Engine away. The default voice reads
                // on, and hers is tried again when the app is back.
                neural = nil
                NaturalVoice.isBlockedOffScreen = true
                // No longer shown to work there, so audio is saved ahead.
                NaturalVoice.processorSpeed = nil
                throw SpeechEngineError.needsScreen
            } catch {
                // It broke down in the open. Start it again, a limited
                // number of times, while another voice reads.
                neural = nil
                neuralFailed(error)
                throw SpeechEngineError.notReady(gaveUp: neuralFailures >= Self.neuralTries)
            }
        } else {
            let natural = try naturalModel(mayUseProcessor: forLater)
            offScreen = natural.onProcessor
            started = .now
            samples = []
            for (number, part) in parts.enumerated() {
                if number > 0 { samples += breath }
                samples += try natural.speak(part, male: male)
            }
        }
        let audio = made ?? Double(samples.count) / Self.sampleRate
        // Under a second of speech made says little about the speed.
        if offScreen, made == nil || audio >= 1 {
            // How fast this device manages off screen, to know if it is worth it.
            let took = started.duration(to: .now) / .seconds(1)
            let now = audio / max(took, 0.001)
            // Short sentences are slower for their length, so they count less.
            let weight = min(0.3, audio / 30)
            let before = NaturalVoice.processorSpeed
                ?? (NaturalVoice.engine == .neural ? NaturalVoice.measuredSpeed : nil) ?? now
            NaturalVoice.processorSpeed = before * (1 - weight) + now * weight
        }
        samples = TimeStretch.apply(samples, rate: speed)
        // The classic voices get their pauses from the engine. Here they
        // are added by hand, shorter when she listens faster.
        let pause: Double
        switch after {
        case .sentence: pause = 0.3
        case .paragraph: pause = 0.65
        case .clause: pause = 0.08
        }
        samples.append(contentsOf: [Float](repeating: 0, count: Int(Self.sampleRate * pause / Double(max(speed, 0.5)))))
        return samples
    }

    /// Frees the natural voice's memory (about 0.7 GB). It loads again the
    /// next time it is needed.
    func releaseNaturalVoice() {
        natural = nil
        neural = nil
        neuralLoading = nil
    }

    /// iOS is short of memory. The graphics version is large and goes. The
    /// Neural Engine version is small, and starting it costs far more memory
    /// than keeping it, so it stays while she listens, and a start that is
    /// under way is never thrown away to begin again.
    func memoryIsShort(isPlaying: Bool) {
        natural = nil
        if !isPlaying { neural = nil }
    }

    /// Downloads the natural voice's files. Safe to call again after a
    /// failure: finished files are kept.
    func downloadNaturalVoice(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        if neuralLoading == nil, neural == nil { NaturalVoice.removeLeftovers() }
        if !NaturalVoice.isDownloaded, let short = NaturalVoice.shortOfRoom(downloading: true) { throw short }
        let files = NaturalVoice.files.map { RemoteFile(path: $0.name, url: $0.url, bytes: $0.bytes) }
        try await Self.download(files, into: NaturalVoice.directory(), progress: progress)
        // Trouble with older files says nothing about these.
        neuralFailures = 0
        UserDefaults.standard.removeObject(forKey: Self.gaveUpKey)
    }

    /// How many seconds of speech the natural voice makes per second on this
    /// device, measured on a few sentences. The first one is not counted:
    /// it carries the one-off cost of loading the model.
    func measureNaturalVoice() async throws -> Double {
        guard engine != nil else { throw SpeechEngineError.notLoaded }
        let speak: (String, [String]) throws -> [Float]
        if NaturalVoice.engine == .neural {
            let model = try await neuralModelForSetup()
            speak = { try model.speak($0, male: false, upcoming: $1) }
        } else {
            let model = try naturalModel(mayUseProcessor: false)
            speak = { line, _ in try model.speak(line, male: false) }
        }
        _ = try speak("Ready.", [])
        let lines = [
            "She looked up from the letter, and for a moment neither of them said a word.",
            "The rain had stopped by the time they reached the old house at the end of the lane.",
            "Nobody had lit the lamps, so they stood in the hall and listened to the clock.",
            "Then a door opened upstairs, and somebody laughed as if nothing had ever been wrong.",
        ]
        var audio = 0.0
        let started = ContinuousClock.now
        for (number, line) in lines.enumerated() {
            audio += Double(try speak(line, Array(lines[(number + 1)...])).count) / Self.sampleRate
        }
        let took = started.duration(to: .now)
        let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        return seconds > 0 ? audio / seconds : 0
    }

    /// Puts the natural voices in the list if they are downloaded and fast
    /// enough here, or takes them out. Returns the new list.
    func refreshNaturalVoices() -> [Voice] {
        voices.removeAll { $0.isNatural }
        if NaturalVoice.isUsable {
            voices = NaturalVoice.voices + voices
        } else {
            releaseNaturalVoice()
        }
        return voices
    }

    /// Copies a string from the engine and frees the original.
    private static func take(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { arcvoice_string_free(pointer) }
        return String(cString: pointer)
    }

    // MARK: - Download

    /// A file the engine needs: path inside its folder, source, approximate size.
    private struct RemoteFile {
        let path: String
        let url: URL
        let bytes: Int64
    }

    /// The engine's own list of files, so this app always downloads exactly
    /// what the engine expects.
    private static func files(_ list: UnsafeMutablePointer<CChar>?) -> [RemoteFile] {
        (take(list) ?? "").split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t")
            guard fields.count == 3, let url = URL(string: String(fields[1])), let bytes = Int64(fields[2])
            else { return nil }
            return RemoteFile(path: String(fields[0]), url: url, bytes: bytes)
        }
    }

    private static func isComplete(_ url: URL, expected: Int64) -> Bool {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        return Int64(size) >= expected * 9 / 10
    }

    private static func download(
        _ files: [RemoteFile], into directory: URL, progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let total = max(1, files.reduce(0) { $0 + $1.bytes })
        var done: Int64 = 0
        for file in files {
            let target = directory.appendingPathComponent(file.path)
            if !isComplete(target, expected: file.bytes) {
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let before = done
                let downloader = FileDownloader(destination: target) { written in
                    progress(Double(before + written) / Double(total), "Downloading the voice")
                }
                try await downloader.download(file.url)
                guard isComplete(target, expected: file.bytes) else {
                    try? FileManager.default.removeItem(at: target)
                    throw SpeechEngineError.download("The file was incomplete. Check the connection and try again.")
                }
            }
            done += file.bytes
            progress(Double(done) / Double(total), "Downloading the voice")
        }
    }
}

/// Downloads one file to a destination, reporting bytes as they arrive.
private final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onBytes: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var lastReported: Int64 = 0

    init(destination: URL, onBytes: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.onBytes = onBytes
    }

    func download(_ url: URL) async throws {
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        // Every chunk would flood the main thread with progress updates.
        if totalBytesWritten - lastReported >= 1_000_000 {
            lastReported = totalBytesWritten
            onBytes(totalBytesWritten)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file disappears when this returns, so move it now.
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        guard (200..<300).contains(status) else {
            finish(SpeechEngineError.download("The server answered \(status)."))
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            finish(nil)
        } catch {
            finish(error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(SpeechEngineError.download(error.localizedDescription)) }
    }

    private func finish(_ error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }
}
