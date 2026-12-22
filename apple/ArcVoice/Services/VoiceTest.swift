#if DEBUG && os(iOS) && !targetEnvironment(simulator)
import AVFoundation
import CoreML
import UIKit

/// Measures the Neural Engine voice on a real iPhone, screen on or locked.
/// Only in debug builds, and only when started with `-voiceTest <seconds>`.
/// With `-paced` it rests as the player would, speaking no faster than a
/// listener hears it; without, it runs flat out.
/// It opens no book. Every line is printed and kept in
/// Documents/voice-test.txt.
enum VoiceTest {

    static var seconds: Double? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "-voiceTest") else { return nil }
        return arguments.dropFirst(at + 1).first.flatMap(Double.init) ?? 60
    }

    /// `-voiceDownload` deletes the natural voice, then gets it the way the
    /// app's Download button does, and writes down each stage.
    static var downloads: Bool { ProcessInfo.processInfo.arguments.contains("-voiceDownload") }

    /// Space really free, without what iOS might clear.
    private static func free() -> Int {
        ((try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity ?? 0) / 1_000_000
    }

    /// `-voiceForget` takes the newest parts away, as on a phone that has an
    /// earlier Rosewater. `-voiceUpdate`, on the next start, gets them back
    /// the way the Update button does.
    static var forgets: Bool { ProcessInfo.processInfo.arguments.contains("-voiceForget") }
    static var updates: Bool { ProcessInfo.processInfo.arguments.contains("-voiceUpdate") }

    @MainActor static func forget() async {
        await AppModel.shared.prepareVoice()
        AppModel.shared.selectedVoice = NaturalVoice.voices[1].id
        guard let lanes = try? NaturalVoice.directory().appendingPathComponent("lanes") else { return }
        for part in ["depth-in", "depth-pass"] {
            let new = lanes.appendingPathComponent(part + "-2.mlmodelc")
            let old = lanes.appendingPathComponent(part + ".mlmodelc")
            if !FileManager.default.fileExists(atPath: old.path) { try? FileManager.default.copyItem(at: new, to: old) }
            try? FileManager.default.removeItem(at: new)
        }
        try? Data("forgotten\n".utf8).write(to: URL.documentsDirectory.appendingPathComponent("voice-test.txt"))
    }

    @MainActor static func startDownload() async {
        let file = URL.documentsDirectory.appendingPathComponent("voice-test.txt")
        let zero = Date()
        var text = ""
        func say(_ line: String) {
            text += String(format: "[%6.1f] ", Date().timeIntervalSince(zero)) + line + "\n"
            try? Data(text.utf8).write(to: file)
        }
        let model = AppModel.shared
        await model.prepareVoice()
        if !updates { await model.removeNaturalVoice() }
        say("free \(free()) MB, or \((NaturalVoice.freeSpace ?? 0) / 1_000_000) if cleared; start: engine \(NaturalVoice.engine.rawValue), \(NaturalVoice.leftToDownload), \(model.naturalVoice), update \(NaturalVoice.needsUpdate), voice \(model.selectedVoice)")
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                say("\(model.naturalVoice), free \(free()) MB")
                try? await Task.sleep(for: .seconds(5))
            }
        }
        await model.getNaturalVoice()
        watcher.cancel()
        say("END: \(model.naturalVoice), voice \(model.selectedVoice), usable \(NaturalVoice.isUsable), "
            + model.voices.prefix(3).map(\.label).joined(separator: " / "))
        let lanes = (try? FileManager.default.contentsOfDirectory(atPath: NaturalVoice.directory().appendingPathComponent("lanes").path)) ?? []
        say("parts: \(lanes.sorted().joined(separator: ", "))")
    }

    /// `-bookTest <seconds>` reads a made-up book through the real player,
    /// muted, at 1.75x, and writes down who is reading and every gap.
    static var bookSeconds: Double? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "-bookTest") else { return nil }
        return arguments.dropFirst(at + 1).first.flatMap(Double.init) ?? 60
    }

    @MainActor static func startBook() async {
        let file = URL.documentsDirectory.appendingPathComponent("voice-test.txt")
        let zero = Date()
        var text = ""
        func say(_ line: String) {
            text += String(format: "[%6.1f] ", Date().timeIntervalSince(zero)) + line + "\n"
            try? Data(text.utf8).write(to: file)
        }
        say("starting")
        watchScreen()
        let model = AppModel.shared
        let player = model.player
        player.onPositionChanged = nil
        for child in Mirror(reflecting: player).children {
            if let engine = child.value as? AVAudioEngine { engine.mainMixerNode.outputVolume = 0 }
        }
        await model.prepareVoice()
        player.voice = NaturalVoice.voices[0].id
        player.rate = 1.75
        let talk = ["\"You came back.\"", "She folded her arms.", "\"I did.\"", "\"Why?\"", "He looked away, out over the wet lawn, and took his time about it.", "\"You know why.\""]
        let pages = (0..<400).map { n in n % 2 == 0 ? lines[(n / 2) % lines.count] : talk[(n / 2) % talk.count] }
        let book = Book(
            id: UUID(), title: "Voice test", bookKey: "test", pageCount: 40, sentenceCount: pages.count, addedAt: Date(),
            lastOpenedAt: nil, sentenceIndex: 0)
        player.open(book: book, sentences: pages, paragraphEnds: [], chapters: [], startIndex: 0)
        player.play()
        say("play pressed, usable \(NaturalVoice.isUsable)")
        var last = "", waiting = 0.0, longest = 0.0, total = 0.0
        while Date().timeIntervalSince(zero) < bookSeconds ?? 60 {
            let began = Date()
            try? await Task.sleep(for: .milliseconds(200))
            let step = Date().timeIntervalSince(began)
            if player.isBuffering { waiting += step; total += step; longest = max(longest, waiting) } else { waiting = 0 }
            let now = "\(state.text), \(player.readingInStandInVoice ? "JUNIPER" : "Rosewater"), notice \(player.standInNotice.map { "\($0)" } ?? "none"), \(player.state)"
            if now != last || Int(Date().timeIntervalSince(zero) * 5) % 75 == 0 {
                say("sentence \(player.currentIndex): \(now), silent so far \(String(format: "%.1f", total)) s")
            }
            last = now
        }
        say(String(format: "END sentence %d, silent %.1f s in all, longest %.1f s, locked speed %.1f, %@", player.currentIndex, total, longest, NaturalVoice.processorSpeed ?? 0, memory()))
        player.pause()
        try? FileManager.default.removeItem(at: PreparedAudio.root.appendingPathComponent(book.id.uuidString))
    }

    /// `-convertTest <times> <model>...` has iOS prepare each model that many
    /// times. Each time it is a copy with one weight nudged, so that nothing
    /// iOS kept from before fits. Models are looked for in Documents/convert,
    /// then among the voice's own files.
    static var conversions: (times: Int, models: [String])? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "-convertTest"), arguments.count > at + 2, let times = Int(arguments[at + 1]) else { return nil }
        return (times, arguments[(at + 2)...].prefix { !$0.hasPrefix("-") })
    }

    @MainActor static func startConversions() {
        guard let (times, models) = conversions else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        Thread {
            let file = URL.documentsDirectory.appendingPathComponent("voice-test.txt")
            let zero = Date(), files = FileManager.default
            var text = ""
            func say(_ line: String) {
                text += String(format: "[%6.1f] ", Date().timeIntervalSince(zero)) + line + "\n"
                try? Data(text.utf8).write(to: file)
            }
            let work = URL.temporaryDirectory.appendingPathComponent("convert")
            say("start, free \(free()) MB")
            for name in models {
                for time in 1...times {
                    autoreleasepool {
                        do {
                            var source = URL.documentsDirectory.appendingPathComponent("convert/\(name).mlmodelc")
                            if !files.fileExists(atPath: source.path) {
                                source = try NaturalVoice.directory().appendingPathComponent("lanes/\(name).mlmodelc")
                            }
                            try? files.removeItem(at: work)
                            try files.createDirectory(at: work, withIntermediateDirectories: true)
                            let copy = work.appendingPathComponent("\(name)-\(UUID().uuidString).mlmodelc")
                            try files.copyItem(at: source, to: copy)
                            let weights = try FileHandle(forUpdating: copy.appendingPathComponent("weights/weight.bin"))
                            let spot = try weights.seekToEnd() - 4096 - 2 * UInt64.random(in: 0..<2000)
                            try weights.seek(toOffset: spot)
                            let old = try weights.read(upToCount: 1)?.first ?? 0
                            try weights.seek(toOffset: spot)
                            try weights.write(contentsOf: Data([old ^ UInt8.random(in: 1..<8)]))
                            try weights.close()
                            let setup = MLModelConfiguration()
                            setup.computeUnits = .cpuAndNeuralEngine
                            var began = Date()
                            let model = try MLModel(contentsOf: copy, configuration: setup)
                            let load = Date().timeIntervalSince(began)
                            var inputs: [String: MLFeatureValue] = [:]
                            for (key, input) in model.modelDescription.inputDescriptionsByName {
                                guard let shape = input.multiArrayConstraint?.shape else { continue }
                                let array = try MLMultiArray(shape: shape, dataType: .float16)
                                array.dataPointer.initializeMemory(as: Float16.self, repeating: 0.01, count: array.count)
                                inputs[key] = MLFeatureValue(multiArray: array)
                            }
                            let provider = try MLDictionaryFeatureProvider(dictionary: inputs)
                            let state = model.modelDescription.stateDescriptionsByName.isEmpty ? nil : model.makeState()
                            func step() throws {
                                if let state { _ = try model.prediction(from: provider, using: state) } else { _ = try model.prediction(from: provider) }
                            }
                            for _ in 0..<5 { try step() }
                            began = Date()
                            for _ in 0..<30 { try step() }
                            say(String(format: "%@ #%d: ready in %.1f s, step %.2f ms, free %d MB", name, time, load, Date().timeIntervalSince(began) / 30 * 1000, free()))
                        } catch { say("\(name) #\(time): FAILED \("\(error)".prefix(160))") }
                    }
                }
            }
            try? files.removeItem(at: work)
            try? files.removeItem(at: URL.documentsDirectory.appendingPathComponent("convert"))
            say("models deleted, free \(free()) MB")
            Thread.sleep(forTimeInterval: 15)
            say("15 s later, free \(free()) MB")
            // Does iOS let go of its own copies when the app drops its record of them?
            if ProcessInfo.processInfo.arguments.contains("-dropCopies"), let id = Bundle.main.bundleIdentifier {
                let cache = URL.cachesDirectory.appendingPathComponent("\(id)/com.apple.e5rt.e5bundlecache")
                do { try files.removeItem(at: cache) } catch { say("not removed: \(error)") }
                for wait in [2, 10, 20] {
                    Thread.sleep(forTimeInterval: Double(wait))
                    say("record dropped, \(wait) s more, free \(free()) MB")
                }
            }
            say("END, \(memory())")
        }.start()
    }

    private static let lines = [
        "She looked up from the letter, and for a moment neither of them said a word.",
        "The rain had stopped by the time they reached the old house at the end of the lane.",
        "Nobody had lit the lamps, so they stood in the hall and listened to the clock.",
        "Then a door opened upstairs, and somebody laughed as if nothing had ever been wrong.",
        "He put down his bag, slowly, the way a man does when he means to stay.",
        "Outside, the last of the light was going, and the garden had turned quite blue.",
    ]

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var locked = false
        private var background = false
        func set(locked: Bool? = nil, background: Bool? = nil) {
            lock.withLock {
                if let locked { self.locked = locked }
                if let background { self.background = background }
            }
        }
        var text: String { lock.withLock { locked ? "LOCKED" : background ? "off screen" : "on screen" } }
    }

    private static let state = State()
    private static var player: AVAudioPlayer?

    @MainActor static func watchScreen() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in state.set(background: true) }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in state.set(background: false) }
        center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { _ in state.set(locked: true) }
        center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { _ in state.set(locked: false) }
    }

    @MainActor static func start() {
        guard let seconds else { return }
        watchScreen()
        Thread { run(for: seconds) }.start()
    }

    private static func run(for seconds: Double) {
        let file = URL.documentsDirectory.appendingPathComponent("voice-test.txt")
        try? Data().write(to: file)
        let zero = Date()
        func say(_ text: String) {
            let line = String(format: "[%6.1f] ", Date().timeIntervalSince(zero)) + text + "\n"
            print(line, terminator: "")
            fflush(stdout)
            if let handle = try? FileHandle(forWritingTo: file) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            }
        }
        do {
            var began = Date()
            let voice = try NeuralVoiceModel(directory: NaturalVoice.directory())
            say(String(format: "loaded in %.1f s, %@", Date().timeIntervalSince(began), memory()))
            began = Date()
            let first = try voice.speak(lines[0], male: false)
            say(String(format: "first sentence alone in %.2f s", Date().timeIntervalSince(began)))
            try keepPlaying(first)
            var next = 1
            let paced = ProcessInfo.processInfo.arguments.contains("-paced")
            let playing = Date()
            var busy = 0.0, made = 0.0
            while Date().timeIntervalSince(zero) < seconds {
                let before = state.text
                began = Date()
                var frames = 0, steps = 0
                var language = 0.0, depth = 0.0
                for _ in 0..<4 {
                    _ = try voice.speak(
                        lines[next % lines.count], male: false,
                        upcoming: (1...5).map { lines[(next + $0) % lines.count] })
                    next += 1
                    frames += voice.timing.frames
                    steps += voice.timing.steps
                    language += voice.timing.language
                    depth += voice.timing.depth
                }
                let took = Date().timeIntervalSince(began)
                busy += took
                made += Double(frames) * 0.08
                let heat = ["normal", "warm", "HOT", "CRITICAL"][min(ProcessInfo.processInfo.thermalState.rawValue, 3)]
                let where_ = before == state.text ? before : before + " to " + state.text
                let each = 1000 / Double(max(steps, 1))
                say(String(
                    format: "%@: %.2fx, per step language %.1f ms, depth %.1f ms, heat %@, battery %.0f%%, %@", where_,
                    Double(frames) * 0.08 / took, language * each, depth * each, heat,
                    UIDevice.current.batteryLevel * 100, memory()))
                // The player keeps about 30 seconds in hand.
                let ahead = made - Date().timeIntervalSince(playing) - 15
                if paced, ahead > 0 { Thread.sleep(forTimeInterval: ahead) }
            }
            say(String(format: "finished: working %.0f%% of the time", busy / Date().timeIntervalSince(playing) * 100))
        } catch {
            say("FAILED \(state.text): \(error)")
        }
    }

    /// Quietly repeats a sentence, as reading a book would keep the app alive.
    private static func keepPlaying(_ samples: [Float]) throws {
        try AVAudioSession.sharedInstance().setCategory(.playback)
        try AVAudioSession.sharedInstance().setActive(true)
        let url = URL.temporaryDirectory.appendingPathComponent("voice-test.caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try autoreleasepool { try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer) }
        player = try AVAudioPlayer(contentsOf: url)
        player?.numberOfLoops = -1
        player?.volume = 0.3
        player?.play()
    }

    private static func memory() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / 4)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return "memory \(info.phys_footprint / 1_000_000) MB (most \(info.ledger_phys_footprint_peak / 1_000_000)), "
            + "\(os_proc_available_memory() / 1_000_000) MB left"
    }
}
#endif
