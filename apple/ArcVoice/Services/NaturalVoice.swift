import AVFoundation
import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(llama)
import llama
#endif

/// The natural voice: Liquid's LFM3-Audio, the one she picked by ear over
/// every other voice. It comes in two versions:
///
/// - `neural` (1.6 GB) runs on the Neural Engine, which an app may use with
///   the phone locked: on iOS 27 with the background inference entitlement,
///   which ArcVoice has. New iPhones try this one first (`NeuralVoice.swift`).
/// - `graphics` (1.4 GB) runs on the graphics chip, on Macs and on iPhones
///   where the other one is too slow (`NaturalVoiceModel` below).
///
/// The graphics version, about 0.7 GB of memory while it runs, has one hard
/// limit that shapes everything around it:
///
/// It only keeps up with speech on the graphics chip, and iOS only lets an
/// app use the graphics chip while the app is on screen. On the processor
/// it makes roughly half a second of speech per second (M3, two threads).
///
/// So that version makes audio while ArcVoice is open, faster than it
/// is spoken, and the player saves what it makes (`PreparedAudio`). Locked
/// or in another app, the book plays from what was saved while the
/// processor keeps adding to it, which makes it last about twice as long.
/// When it does run out, the player reads on in the default voice and says
/// so, rather than stopping the story.
enum NaturalVoice {

    static let prefix = "lfm3/"

    static func isNatural(_ voice: String) -> Bool { voice.hasPrefix(prefix) }

    /// The model has two voices and no more: it cannot copy a voice.
    static var voices: [SpeechEngine.Voice] {
        let name = engine == .neural ? "Rosewater" : "Natural"
        return [
            .init(id: "lfm3/female", label: "\(name) (female)"),
            .init(id: "lfm3/male", label: "\(name) (male)"),
        ]
    }

    /// Rosewater is our own build for the Neural Engine. The graphics
    /// version is Liquid AI's own files, so it does not carry our name.
    static var name: String { engine == .neural ? "Rosewater" : "the natural voice" }
    static var nameAtStart: String { engine == .neural ? "Rosewater" : "The natural voice" }

    enum Engine: String {
        case neural, graphics
    }

    private static let engineKey = "naturalVoiceEngine"

    /// The version this device uses. Starts as the best one it might run,
    /// and moves to `graphics` if the Neural Engine turns out too slow.
    static var engine: Engine {
        get {
            if let saved = UserDefaults.standard.string(forKey: engineKey).flatMap(Engine.init) { return saved }
            return mayRunNeural ? .neural : .graphics
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: engineKey) }
    }

    /// iPhones that can hold it, once its files are online or on the phone.
    /// Whether it is fast enough is measured before it is used.
    private static var mayRunNeural: Bool {
        #if os(iOS) && !targetEnvironment(simulator)
        return deviceCanRunIt && (neuralAddress != nil || complete(neuralFiles))
        #else
        return false
        #endif
    }

    /// The model starts to stumble over its words after about 18 seconds, in
    /// every version of it. So a very long sentence is read in parts of about
    /// 10 seconds, cut where a reader would take a breath.
    static func parts(of text: String) -> [String] {
        let all = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard all.count > 220 else { return [String(all)] }
        let size = Double(all.count) / (Double(all.count) / 180).rounded(.up)
        var parts: [String] = []
        var start = 0
        while Double(all.count - start) > size * 1.25 {
            let target = start + Int(size)
            let near = (start + Int(size * 0.6))..<min(start + Int(size * 1.25), all.count - 20)
            // After a mark and before a space, as close to the target as can be.
            func best(_ marks: String) -> Int? {
                near.filter { marks.contains(all[$0]) && (all[$0 + 1] == " " || "\u{2014}\u{2013}".contains(all[$0])) }
                    .min { abs($0 - target) < abs($1 - target) }.map { $0 + 1 }
            }
            guard let cut = best(";:\u{2014}\u{2013}.!?") ?? best(",") ?? near.last(where: { all[$0] == " " }) else { break }
            parts.append(String(all[start..<cut]))
            start = cut
        }
        parts.append(String(all[start...]))
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Set when iOS refused the Neural Engine off screen, until the app is
    /// back on screen. The engine's queue writes it, the main thread reads it.
    private static let blockedLock = NSLock()
    private static var blocked = false
    static var isBlockedOffScreen: Bool {
        get { blockedLock.withLock { blocked } }
        set { blockedLock.withLock { blocked = newValue } }
    }

    /// True if the voice reads on by itself with the phone locked, with no
    /// need for saved audio. Listening faster takes a faster voice. Until it
    /// has been timed off screen, the timing from the test counts.
    static func keepsUpOffScreen(at rate: Float) -> Bool {
        engine == .neural && !isBlockedOffScreen
            && (processorSpeed ?? measuredSpeed ?? 0) >= 1.15 * Double(max(rate, 1))
    }

    /// True if this build can run the model at all. The library it needs
    /// has no build for the iPhone simulator.
    static var isBuiltIn: Bool {
        #if canImport(llama)
        return true
        #else
        return false
        #endif
    }

    /// Phones with less than 6 GB of memory are not offered the voice: the
    /// model would push the app over what iOS allows it. (A "6 GB" phone
    /// reports a little under 6 GB.)
    static var deviceCanRunIt: Bool {
        isBuiltIn && ProcessInfo.processInfo.physicalMemory >= 5_300_000_000
    }

    /// It has to render comfortably faster than it speaks, or reading along
    /// would stutter and nothing would be saved for later.
    static let slowestUsefulSpeed = 1.3

    private static let speedKey = "naturalVoiceSpeed"
    private static let processorSpeedKey = "naturalVoiceProcessorSpeed"

    /// Seconds of speech made per second off screen, averaged over recent
    /// sentences. Nil until it has been tried on this device.
    static var processorSpeed: Double? {
        get { UserDefaults.standard.object(forKey: processorSpeedKey) as? Double }
        set { UserDefaults.standard.set(newValue, forKey: processorSpeedKey) }
    }

    /// Below this the processor adds too little to be worth the battery.
    static let slowestUsefulProcessorSpeed = 0.25

    /// True if audio can be saved with the app off screen. The graphics
    /// version's library does one graphics job when it starts, so it must
    /// have started on screen.
    static var canWorkOffScreen: Bool {
        (engine == .neural ? !isBlockedOffScreen : NaturalVoiceModel.libraryStarted)
            && (processorSpeed ?? 1) >= slowestUsefulProcessorSpeed
            // Rosewater keeps up in Low Power Mode; the processor does not.
            && (engine == .neural || !ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    /// Seconds of speech made per second on this device, once measured.
    static var measuredSpeed: Double? {
        get { UserDefaults.standard.object(forKey: speedKey) as? Double }
        set { UserDefaults.standard.set(newValue, forKey: speedKey) }
    }

    /// Downloaded, and measured as fast enough on this device.
    static var isUsable: Bool {
        deviceCanRunIt && isDownloaded && (measuredSpeed ?? 0) >= slowestUsefulSpeed
    }

    struct RemoteFile {
        let name: String
        let url: URL
        let bytes: Int64
    }

    static var files: [RemoteFile] { engine == .neural ? neuralFiles : graphicsFiles }

    /// Rosewater, our own Neural Engine version, built by tools/lfm3-ane. The
    /// address names one exact version, so new files online never mix with
    /// ones already on a phone.
    private static let neuralAddress: String? =
        "https://huggingface.co/Suolaraketti/rosewater/resolve/2fce5ed5e878a3481213b51c9134ee454b6e14f3/"

    private static let neuralFiles: [RemoteFile] = {
        let sizes: KeyValuePairs<String, Int64> = [
            "lanes/first.mlmodelc/coremldata.bin": 1_081,
            "lanes/first.mlmodelc/metadata.json": 10_668,
            "lanes/first.mlmodelc/model.mil": 266_761,
            "lanes/first.mlmodelc/weights/weight.bin": 370_297_088,
            "lanes/first.mlmodelc/analytics/coremldata.bin": 243,
            "lanes/second.mlmodelc/coremldata.bin": 1_129,
            "lanes/second.mlmodelc/metadata.json": 10_956,
            "lanes/second.mlmodelc/model.mil": 276_341,
            "lanes/second.mlmodelc/weights/weight.bin": 367_125_504,
            "lanes/second.mlmodelc/analytics/coremldata.bin": 243,
            "lanes/depth-in-2.mlmodelc/coremldata.bin": 304,
            "lanes/depth-in-2.mlmodelc/metadata.json": 1_703,
            "lanes/depth-in-2.mlmodelc/model.mil": 19_295,
            "lanes/depth-in-2.mlmodelc/weights/weight.bin": 26_003_840,
            "lanes/depth-in-2.mlmodelc/analytics/coremldata.bin": 243,
            "lanes/depth-pass-2.mlmodelc/coremldata.bin": 310,
            "lanes/depth-pass-2.mlmodelc/metadata.json": 2_157,
            "lanes/depth-pass-2.mlmodelc/model.mil": 114_945,
            "lanes/depth-pass-2.mlmodelc/weights/weight.bin": 62_268_112,
            "lanes/depth-pass-2.mlmodelc/analytics/coremldata.bin": 243,
            "coreml/CodecDecoder-fp16.mlmodelc/coremldata.bin": 785,
            "coreml/CodecDecoder-fp16.mlmodelc/metadata.json": 16_902,
            "coreml/CodecDecoder-fp16.mlmodelc/model.mil": 714_229,
            "coreml/CodecDecoder-fp16.mlmodelc/weights/weight.bin": 71_324_608,
            "coreml/CodecDecoder-fp16.mlmodelc/analytics/coremldata.bin": 243,
            "assets/codebook_embedding.f16.bin": 99_139_584,
            "assets/codec_head.f32.bin": 2_635_784,
            "assets/depth_tables.f16.bin": 49_571_840,
            "assets/embed_tokens.f16.bin": 524_288_000,
            "assets/tokenizer.json": 17_908_634,
        ]
        let base = neuralAddress ?? "https://localhost/"
        return sizes.map { RemoteFile(name: $0.key, url: URL(string: base + $0.key)!, bytes: $0.value) }
    }()

    /// The first depth decoder crashed Apple's converter on some phones. A
    /// changed part gets a new name: files are checked by size alone, and
    /// parts of two versions must never mix.
    private static let oldParts = ["lanes/depth-in.mlmodelc", "lanes/depth-pass.mlmodelc"]

    static func removeOldParts() {
        guard engine == .neural, let directory = try? directory(create: false) else { return }
        for part in oldParts { try? FileManager.default.removeItem(at: directory.appendingPathComponent(part)) }
    }

    /// What iOS left behind when it could not finish preparing Rosewater:
    /// hundreds of megabytes that nothing uses again. Only call this while
    /// no model is being loaded.
    static func removeLeftovers() {
        removeOldParts()
        let files = FileManager.default
        guard engine == .neural, let id = Bundle.main.bundleIdentifier,
              let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let all = files.enumerator(
                at: caches.appendingPathComponent("\(id)/com.apple.e5rt.e5bundlecache"), includingPropertiesForKeys: nil)
        else { return }
        var unfinished: [URL] = []
        for case let url as URL in all where url.pathExtension == "bundle" && url.lastPathComponent.contains(".tmp.") {
            unfinished.append(url)
            all.skipDescendants()
        }
        for url in unfinished { try? files.removeItem(at: url) }
    }

    /// Room iOS should have for preparing Rosewater, beyond the download.
    static let roomToPrepare: Int64 = 3_000_000_000

    /// Free space, counting what iOS would clear for something important.
    static var freeSpace: Int64? {
        (try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    /// Set if there is too little room, to say so in plain words.
    static func shortOfRoom(downloading: Bool) -> SpeechEngineError? {
        guard engine == .neural, let free = freeSpace else { return nil }
        let left = downloading ? files.filter { !complete([$0]) }.reduce(0) { $0 + $1.bytes } : 0
        let needed = roomToPrepare + left
        return free < needed ? .needsRoom(needed: needed, free: free) : nil
    }

    /// True if an earlier Rosewater is on the phone and only part of it
    /// has to be downloaded again.
    static var needsUpdate: Bool {
        engine == .neural && !isDownloaded && complete(neuralFiles.filter { !$0.name.hasPrefix("lanes/depth") })
    }

    /// The exact files she listened to in the comparison.
    private static let graphicsFiles: [RemoteFile] = {
        let base = "https://huggingface.co/LiquidAI/LFM3-Audio-2B-GGUF/resolve/main/"
        return [
            RemoteFile(
                name: "LFM3-Audio-2B-Q4_K_M.gguf", url: URL(string: base + "LFM3-Audio-2B-Q4_K_M.gguf")!,
                bytes: 1_099_626_016),
            RemoteFile(
                name: "mmproj-LFM3-Audio-2B-Q8_0.gguf",
                url: URL(string: base + "mmproj-LFM3-Audio-2B-Q8_0.gguf")!, bytes: 303_811_840),
        ]
    }()

    static var downloadBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    /// "1.6 GB".
    static var downloadSize: String { size(downloadBytes) }

    /// What is still missing: "88 MB" for an update.
    static var leftToDownload: String {
        size(files.filter { !complete([$0]) }.reduce(0) { $0 + $1.bytes })
    }

    private static func size(_ bytes: Int64) -> String {
        bytes < 950_000_000
            ? "\(Int((Double(bytes) / 1_000_000).rounded())) MB" : String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
    }

    /// Application Support, so iOS never deletes gigabytes behind her back.
    static func directory(create: Bool = true) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create)
        var directory = support.appendingPathComponent("NaturalVoice", isDirectory: true)
        if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // It can be downloaded again, so keep it out of iCloud backups.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        return directory
    }

    static var isDownloaded: Bool { complete(files) }

    private static func complete(_ files: [RemoteFile]) -> Bool {
        guard let directory = try? directory(create: false) else { return false }
        return files.allSatisfy { file in
            let size = (try? directory.appendingPathComponent(file.name).resourceValues(forKeys: [.fileSizeKey]))?
                .fileSize ?? 0
            return Int64(size) == file.bytes
        }
    }

    /// The graphics version's files, once Rosewater has taken its place.
    static func removeGraphicsFiles() {
        guard engine == .neural, let directory = try? directory(create: false) else { return }
        for file in graphicsFiles {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file.name))
        }
    }

    static func removeFiles() {
        if let directory = try? directory(create: false) {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

/// Whether the app is on screen, which is when the graphics chip may be
/// used. Read from the render thread, written from the main thread.
///
/// Going to the background while a graphics job is in flight makes the
/// model's library abort the whole app, so this is strict: every step of
/// the model runs inside `whileOnScreen`, and the move to the background
/// waits for the step in flight to finish before it lets go.
final class ScreenGate: @unchecked Sendable {

    static let shared = ScreenGate()

    private let state = NSLock()
    private let work = NSLock()
    private var onScreen = true
    private var started = false

    var isOnScreen: Bool {
        state.lock()
        defer { state.unlock() }
        return onScreen
    }

    func set(_ value: Bool) {
        state.lock()
        onScreen = value
        state.unlock()
    }

    /// Call once, on the main thread, when the app starts. `onReturn` runs
    /// each time the app comes back to the screen.
    @MainActor
    func start(onReturn: @escaping @MainActor () -> Void) {
        guard !started else { return }
        started = true
        #if DEBUG
        // For testing the stand-in voice where the app cannot really leave
        // the screen: launch with -NaturalVoiceOffScreen YES.
        if UserDefaults.standard.bool(forKey: "NaturalVoiceOffScreen") { set(false) }
        #endif
        #if canImport(UIKit)
        // The Action Button and overnight preparing start the app with no screen.
        set(UIApplication.shared.applicationState != .background)
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) {
            [self] _ in
            set(false)
            // Wait for the step in flight. A step is a fraction of a second;
            // the limit is for loading the model, which must not hold up the
            // move to the background for long.
            if work.lock(before: Date().addingTimeInterval(1.5)) { work.unlock() }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) {
            [self] _ in
            set(true)
            Task { @MainActor in onReturn() }
        }
        #endif
    }

    /// Runs one step of graphics work, or returns nil without running it if
    /// the app is not on screen.
    func whileOnScreen<T>(_ step: () throws -> T) rethrows -> T? {
        work.lock()
        defer { work.unlock() }
        guard isOnScreen else { return nil }
        return try step()
    }
}

/// The loaded model. Not thread safe: `SpeechEngine` owns it and calls it
/// from its own queue.
final class NaturalVoiceModel {

    /// Set once the library has started, which has to happen on screen.
    /// Written on the engine's queue, read from the main thread.
    private static let startLock = NSLock()
    private static var started = false
    static var libraryStarted: Bool {
        startLock.lock()
        defer { startLock.unlock() }
        return started
    }

    /// True for the copy that runs on the processor alone, for use off screen.
    let onProcessor: Bool

    #if canImport(llama)
    private let model: OpaquePointer
    private let context: OpaquePointer
    private let audio: OpaquePointer
    private let generator: OpaquePointer
    private let bos: String

    /// Room for one long sentence and its audio. The model's default (32,000)
    /// would cost 1.5 GB more memory for nothing.
    private static let contextSize: UInt32 = 2048

    /// On the processor, prompts go in steps shorter than 32 tokens. From 32
    /// on, the library unpacks its whole word table for Apple's Accelerate,
    /// which costs over 1 GB of memory.
    private static let processorPromptStep: Int32 = 16

    init(directory: URL, onProcessor: Bool = false) throws {
        self.onProcessor = onProcessor
        let files = NaturalVoice.files.map { directory.appendingPathComponent($0.name).path }
        if onProcessor {
            guard Self.libraryStarted else { throw SpeechEngineError.needsScreen }
        } else {
            llama_backend_init()
            Self.startLock.lock()
            Self.started = true
            Self.startLock.unlock()
        }

        var modelParameters = llama_model_default_params()
        modelParameters.n_gpu_layers = onProcessor ? 0 : -1
        // The library's repacked format for this model runs four times
        // slower than the plain one on Apple processors, and needs a second
        // copy of the weights in memory.
        modelParameters.use_extra_bufts = false
        // An empty list keeps the processor's copy off the graphics chip.
        var noDevices: [ggml_backend_dev_t?] = [nil]
        let loaded = noDevices.withUnsafeMutableBufferPointer { none -> OpaquePointer? in
            if onProcessor { modelParameters.devices = none.baseAddress }
            return llama_model_load_from_file(files[0], modelParameters)
        }
        guard let model = loaded else {
            throw SpeechEngineError.engine("The natural voice could not be loaded.")
        }
        var contextParameters = llama_context_default_params()
        contextParameters.n_ctx = Self.contextSize
        contextParameters.n_batch = 512
        contextParameters.embeddings = true
        contextParameters.n_threads = 2
        contextParameters.n_threads_batch = 2
        if onProcessor {
            contextParameters.offload_kqv = false
            contextParameters.op_offload = false
        }
        guard let context = llama_init_from_model(model, contextParameters) else {
            llama_model_free(model)
            throw SpeechEngineError.engine("The natural voice could not be loaded.")
        }
        var audioParameters = mtmd_context_params_default()
        audioParameters.use_gpu = !onProcessor
        audioParameters.n_threads = 2
        audioParameters.warmup = false
        guard let audio = mtmd_init_from_file(files[1], model, audioParameters) else {
            llama_free(context)
            llama_model_free(model)
            throw SpeechEngineError.engine("The natural voice could not be loaded.")
        }
        guard let generator = mtmd_helper_gen_audio_init(context, audio) else {
            mtmd_free(audio)
            llama_free(context)
            llama_model_free(model)
            throw SpeechEngineError.engine("The natural voice could not be loaded.")
        }
        self.model = model
        self.context = context
        self.audio = audio
        self.generator = generator
        let vocabulary = llama_model_get_vocab(model)
        bos = llama_vocab_get_text(vocabulary, llama_vocab_bos(vocabulary)).map { String(cString: $0) } ?? ""
    }

    deinit {
        // In this order, or the library's graphics code aborts on exit.
        mtmd_helper_gen_audio_free(generator)
        mtmd_free(audio)
        llama_free(context)
        llama_model_free(model)
    }

    /// Runs one step of the model. On the graphics chip, only on screen. On
    /// the processor, until the app is back on screen or the listener has
    /// moved elsewhere: a sentence takes many seconds here, and the graphics
    /// chip will have it done sooner.
    private func step<T>(_ work: () -> T) throws -> T {
        if onProcessor {
            if ScreenGate.shared.isOnScreen || Task.isCancelled { throw SpeechEngineError.interrupted }
            return work()
        }
        guard let result = ScreenGate.shared.whileOnScreen(work) else { throw SpeechEngineError.needsScreen }
        return result
    }

    /// Speaks one sentence. Throws `needsScreen` if the app leaves the
    /// screen before it is finished, or `interrupted` on the processor (see
    /// `step`); nothing partial is returned.
    func speak(_ text: String, male: Bool) throws -> [Float] {
        // The model's own "tts" prompt, as stored in its file.
        let prompt =
            "\(bos)<|im_start|>system\nPerform TTS in American English using a \(male ? "male" : "female") voice.<|im_end|>\n"
            + "<|im_start|>user\n\(text)<|im_end|>\n<|im_start|>assistant\n<|audio_start|>"
        // The same seed for every sentence keeps the voice as steady as the
        // model allows from one sentence to the next.
        let seed: UInt32 = 7
        let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params())
        defer { llama_sampler_free(sampler) }
        llama_sampler_chain_add(sampler, llama_sampler_init_top_k(40))
        llama_sampler_chain_add(sampler, llama_sampler_init_top_p(0.95, 1))
        llama_sampler_chain_add(sampler, llama_sampler_init_temp(0.8))
        llama_sampler_chain_add(sampler, llama_sampler_init_dist(seed))

        return try prompt.withCString { cPrompt -> [Float] in
            var input = mtmd_helper_gen_audio_inp_default()
            input.seq_id = 0
            input.prompt = cPrompt
            input.prompt_len = strlen(cPrompt)
            input.seed = seed
            input.out_type = MTMD_HELPER_GEN_AUDIO_OUTTYPE_PCM

            let ready: Bool = try step {
                llama_memory_clear(llama_get_memory(context), true)
                mtmd_helper_gen_audio_reset(generator)
                return mtmd_helper_gen_audio_set_input(generator, &input) == 0
            }
            guard ready else { throw SpeechEngineError.engine("The natural voice could not read that sentence.") }

            let batch = onProcessor ? Self.processorPromptStep : Int32(llama_n_batch(context))
            while true {
                let left = try step { mtmd_helper_gen_audio_step_prompt(generator, batch) }
                if left < 0 { throw SpeechEngineError.engine("The natural voice could not read that sentence.") }
                if left == 0 { break }
            }

            var limit = Int(mtmd_helper_gen_audio_max_frames(generator))
            if limit <= 0 { limit = 512 }
            var token = llama_sampler_sample(sampler, context, -1)
            var hidden: UnsafePointer<Float>? = UnsafePointer(llama_get_embeddings_ith(context, -1))
            var frames = 0
            var stop = false
            while !stop, frames < limit {
                var next: UnsafePointer<Float>?
                let result = try step { mtmd_helper_gen_audio_step_gen(generator, token, hidden, &next, &stop) }
                if result != 0 { throw SpeechEngineError.engine("The natural voice could not read that sentence.") }
                guard next != nil else { break }
                frames += 1
                hidden = next
                token = llama_sampler_sample(sampler, context, -1)
            }

            // Turning the frames into sound also runs on the graphics chip.
            let samples: [Float]? = try step {
                var rate: Int32 = 0
                var data: UnsafePointer<CChar>?
                var length = 0
                var count: Int64 = 0
                guard mtmd_helper_gen_audio_get_output(generator, &rate, &data, &length, &count) == 0,
                      let data, length >= MemoryLayout<Float>.size
                else { return nil }
                let floats = length / MemoryLayout<Float>.size
                return data.withMemoryRebound(to: Float.self, capacity: floats) {
                    Array(UnsafeBufferPointer(start: $0, count: floats))
                }
            }
            guard let samples else { throw SpeechEngineError.engine("The natural voice could not read that sentence.") }
            return samples
        }
    }
    #else
    init(directory: URL, onProcessor: Bool = false) throws {
        throw SpeechEngineError.engine("The natural voice is not part of this build.")
    }

    func speak(_ text: String, male: Bool) throws -> [Float] {
        throw SpeechEngineError.engine("The natural voice is not part of this build.")
    }
    #endif
}

/// Makes speech faster or slower without changing its pitch. The classic
/// voices speak at any speed themselves; the natural voice only has its own
/// pace, so other speeds are made from that.
enum TimeStretch {

    static func apply(_ samples: [Float], rate: Float) -> [Float] {
        guard abs(rate - 1) > 0.01, !samples.isEmpty,
              let format = AVAudioFormat(standardFormatWithSampleRate: SpeechEngine.sampleRate, channels: 1),
              let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return samples }
        source.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let stretch = AVAudioUnitTimePitch()
        stretch.rate = rate
        engine.attach(player)
        engine.attach(stretch)
        engine.connect(player, to: stretch, format: format)
        engine.connect(stretch, to: engine.mainMixerNode, format: format)
        do {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            try engine.start()
        } catch {
            return samples
        }
        defer { engine.stop() }
        player.scheduleBuffer(source, at: nil)
        player.play()

        let wanted = Int(Double(samples.count) / Double(rate))
        guard let chunk = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096) else {
            return samples
        }
        var output: [Float] = []
        output.reserveCapacity(wanted)
        while output.count < wanted {
            let frames = AVAudioFrameCount(min(4096, wanted - output.count))
            guard (try? engine.renderOffline(frames, to: chunk)) == .success, chunk.frameLength > 0 else { break }
            output.append(contentsOf: UnsafeBufferPointer(start: chunk.floatChannelData![0], count: Int(chunk.frameLength)))
        }
        return output.isEmpty ? samples : output
    }
}
