#if DEBUG && os(iOS) && !targetEnvironment(simulator)
import AVFoundation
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
        await model.removeNaturalVoice()
        say("start: engine \(NaturalVoice.engine.rawValue), \(NaturalVoice.downloadSize), \(model.naturalVoice)")
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                say("\(model.naturalVoice)")
                try? await Task.sleep(for: .seconds(5))
            }
        }
        await model.getNaturalVoice()
        watcher.cancel()
        say("END: \(model.naturalVoice), voice \(model.selectedVoice), usable \(NaturalVoice.isUsable), "
            + model.voices.prefix(3).map(\.label).joined(separator: " / "))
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

    @MainActor static func start() {
        guard let seconds else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in state.set(background: true) }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in state.set(background: false) }
        center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { _ in state.set(locked: true) }
        center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { _ in state.set(locked: false) }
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
