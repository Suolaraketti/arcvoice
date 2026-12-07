import AVFoundation
import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(IOKit)
import IOKit.ps
#endif

/// Sentences rendered ahead of time and kept on disk, so that listening on
/// battery is as light as playing a podcast.
///
/// Rendering the voice is nearly all the energy this app uses. While the
/// phone is charging, the player renders hours ahead of the reader and stores
/// each sentence here as a small AAC file (about 22 MB an hour). Later, on
/// battery, those sentences are read back instead of being rendered.
///
/// One instance covers one book in one voice at one speed, because the voice
/// itself speaks faster or slower: audio made at 1x is no use at 1.25x. The
/// files are in Caches, which iOS may empty when the phone is short of
/// space. Nothing is lost if it does: the sentences are rendered again.
///
///     Caches/PreparedAudio/<book id>/<voice>@<speed>/<sentence>-<frames>.aac
///
/// A sentence's length is in its file name, so how much is ready can be
/// added up from a directory listing without opening a single file.
///
/// The files are bare AAC (ADTS), not .m4a: an .m4a carries about 30 KB of
/// headers, which would triple the size of a three-second sentence. The
/// price is that a bare file does not record where the audio really starts
/// and ends, so that is done here: see `priming`.
actor PreparedAudio {

    let bookID: UUID
    let voice: String
    let rate: Float

    private let folder: URL
    /// Frames of audio (at 24 kHz) on disk for each prepared sentence.
    private var frames: [Int: Int] = [:]
    private var loaded = false
    private var clearedOthers = false

    /// AAC at 40 kbit/s is transparent for a single 24 kHz voice.
    private static let bitRate = 40_000
    /// Apple's AAC encoder puts 2,112 frames of lead-in before the audio, and
    /// pads the end to a whole packet. A bare AAC file comes back with both,
    /// so reading skips the lead-in and keeps exactly the frames that went in.
    private static let priming = 2112
    /// Never prepare audio onto a phone that is nearly full.
    private static let freeSpaceFloor: Int64 = 1_000_000_000

    static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PreparedAudio", isDirectory: true)
    }

    init(bookID: UUID, voice: String, rate: Float, root: URL = PreparedAudio.root) {
        self.bookID = bookID
        self.voice = voice
        self.rate = rate
        let name = voice.map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "-" }
        folder = root
            .appendingPathComponent(bookID.uuidString, isDirectory: true)
            .appendingPathComponent("\(String(name))@\(Int((rate * 100).rounded()))", isDirectory: true)
    }

    /// True for the book, voice and speed this was made for.
    nonisolated func matches(bookID: UUID, voice: String, rate: Float) -> Bool {
        self.bookID == bookID && self.voice == voice && self.rate == rate
    }

    // MARK: - Reading what is there

    /// Lists what is on disk, once.
    private func load() {
        guard !loaded else { return }
        loaded = true
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        let bookFolder = folder.deletingLastPathComponent()
        for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] {
            if let (index, length) = Self.parse(name) {
                frames[index] = length
            } else {
                // A file that was still being written when the app stopped.
                try? files.removeItem(at: folder.appendingPathComponent(name))
            }
        }
        // Used today: keeps housekeeping from treating the book as abandoned.
        try? files.setAttributes([.modificationDate: Date()], ofItemAtPath: bookFolder.path)
    }

    /// "1234-74880.aac" is sentence 1234, 74,880 frames (3.12 seconds) long.
    private static func parse(_ name: String) -> (index: Int, frames: Int)? {
        guard name.hasSuffix(".aac") else { return nil }
        let parts = name.dropLast(4).split(separator: "-")
        guard parts.count == 2, let index = Int(parts[0]), let frames = Int(parts[1]), frames > 0 else { return nil }
        return (index, frames)
    }

    private func url(for index: Int, frames: Int) -> URL {
        folder.appendingPathComponent("\(index)-\(frames).aac")
    }

    private static func seconds(_ frames: Int) -> Double {
        Double(frames) / SpeechEngine.sampleRate
    }

    /// The audio for a sentence, or nil if it has not been prepared. A file
    /// that cannot be read is thrown away, and the sentence is rendered
    /// instead.
    func samples(for index: Int) -> [Float]? {
        load()
        guard let length = frames[index] else { return nil }
        let url = url(for: index, frames: length)
        do {
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            // A little spare room: the length of a bare AAC file is an estimate.
            let capacity = AVAudioFrameCount(max(file.length, AVAudioFramePosition(length + Self.priming)) + 4096)
            guard file.processingFormat.sampleRate == SpeechEngine.sampleRate,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity)
            else { throw CocoaError(.fileReadCorruptFile) }
            try file.read(into: buffer)
            guard Int(buffer.frameLength) >= Self.priming + length, let channel = buffer.floatChannelData?[0] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return Array(UnsafeBufferPointer(start: channel + Self.priming, count: length))
        } catch {
            frames[index] = nil
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    /// The first sentence from `start` on that still needs preparing, or nil
    /// once `limit` seconds of audio are ready from there, or the book ends.
    func nextMissing(from start: Int, sentenceCount: Int, limit: Double) -> Int? {
        load()
        var ready = 0.0
        var index = max(0, start)
        while index < sentenceCount {
            guard let length = frames[index] else { return index }
            ready += Self.seconds(length)
            if ready >= limit { return nil }
            index += 1
        }
        return nil
    }

    /// Seconds of audio ready without a gap from sentence `start` on.
    func secondsReady(from start: Int) -> Double {
        load()
        var ready = 0.0
        var index = max(0, start)
        while let length = frames[index] {
            ready += Self.seconds(length)
            index += 1
        }
        return ready
    }

    // MARK: - Writing

    /// Saves a rendered sentence. Returns false if it could not be written
    /// (the phone is nearly full, say), so the caller stops preparing rather
    /// than rendering audio it cannot keep.
    @discardableResult
    func store(_ samples: [Float], for index: Int) -> Bool {
        load()
        if frames[index] != nil { return true }
        guard !samples.isEmpty, hasRoom() else { return false }
        clearOtherVoicesAndSpeeds()
        let final = url(for: index, frames: samples.count)
        // Written under another name and moved into place, so a file that is
        // cut short is never mistaken for a finished one.
        let partial = folder.appendingPathComponent("writing-\(index).aac")
        let files = FileManager.default
        try? files.removeItem(at: partial)
        do {
            try Self.encode(samples, to: partial)
            try? files.removeItem(at: final)
            try files.moveItem(at: partial, to: final)
            frames[index] = samples.count
            return true
        } catch {
            try? files.removeItem(at: partial)
            return false
        }
    }

    /// Audio for this book in another voice or at another speed is deleted
    /// once audio is being saved in this one, so a book is only ever kept
    /// once. Not sooner: trying 1.25x for a minute and going back to 1x
    /// should find the hours prepared at 1x still there.
    private func clearOtherVoicesAndSpeeds() {
        guard !clearedOthers else { return }
        clearedOthers = true
        let files = FileManager.default
        let bookFolder = folder.deletingLastPathComponent()
        for other in (try? files.contentsOfDirectory(at: bookFolder, includingPropertiesForKeys: nil)) ?? []
        where other.lastPathComponent != folder.lastPathComponent {
            try? files.removeItem(at: other)
        }
    }

    private static func encode(_ samples: [Float], to url: URL) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: SpeechEngine.sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { throw CocoaError(.fileWriteUnknown) }
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { channel.update(from: base, count: samples.count) }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: SpeechEngine.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
        ]
        // The file is finished and closed when it goes out of scope.
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    private func hasRoom() -> Bool {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let free = values?.volumeAvailableCapacityForImportantUsage else { return true }
        return free > Self.freeSpaceFloor
    }

    // MARK: - Tidying

    /// Deletes audio for sentences before `index`: they have been heard.
    func prune(before index: Int) {
        load()
        for (sentence, length) in frames where sentence < index {
            try? FileManager.default.removeItem(at: url(for: sentence, frames: length))
            frames[sentence] = nil
        }
    }

    /// Deletes everything prepared for this book, voice and speed: preparing
    /// ahead has been turned off, and the space is wanted back.
    func removeAll() {
        load()
        for (sentence, length) in frames {
            try? FileManager.default.removeItem(at: url(for: sentence, frames: length))
        }
        frames.removeAll()
    }

    /// Deletes everything prepared for a book that has been removed.
    static func remove(bookID: UUID) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(bookID.uuidString, isDirectory: true))
    }

    /// Deletes audio for books that are gone from the library or have not
    /// been listened to for three weeks. Run once at launch, off the main
    /// thread.
    static func tidy(keeping books: Set<UUID>) {
        let files = FileManager.default
        let stale = Date().addingTimeInterval(-21 * 24 * 3600)
        let folders = (try? files.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in folders {
            let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            let known = UUID(uuidString: folder.lastPathComponent).map(books.contains) ?? false
            if !known || modified < stale {
                try? files.removeItem(at: folder)
            }
        }
    }
}

/// Whether the device is on mains power, which is when audio is prepared
/// ahead.
enum PowerSource {

    /// Set with `-PrepareAudioAlways YES` to test preparing in the
    /// Simulator, which never reports that it is charging.
    private static let always = UserDefaults.standard.bool(forKey: "PrepareAudioAlways")

    /// iOS only reports the battery's state once this has been called.
    @MainActor
    static func startMonitoring() {
        #if canImport(UIKit)
        UIDevice.current.isBatteryMonitoringEnabled = true
        #endif
    }

    @MainActor
    static var isPluggedIn: Bool {
        if always { return true }
        #if canImport(UIKit)
        let state = UIDevice.current.batteryState
        return state == .charging || state == .full
        #elseif canImport(IOKit)
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue()
        else { return true }
        return (source as String) == kIOPMACPowerKey
        #else
        return true
        #endif
    }

    /// Charging already warms a phone. When it is running hot, preparing
    /// waits, which is kinder to the battery it is meant to spare.
    static var isCool: Bool {
        let state = ProcessInfo.processInfo.thermalState
        return state == .nominal || state == .fair
    }
}
