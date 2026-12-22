// Parts of this file (the sampling, the rotary tables and masks, the codec's
// synthesis step and the tokenizer) are adapted from FluidAudio's LFM3-Audio
// port, Copyright FluidInference, Apache License 2.0. See THIRD_PARTY.md.
#if arch(arm64)
import Accelerate
import CoreML
import Foundation

enum NeuralVoiceError: LocalizedError {
    case damaged(String)
    /// The caller asked for it to stop.
    case stopped
    /// The sentence is longer than the model's memory.
    case tooLong

    var errorDescription: String? {
        switch self {
        case .damaged(let detail): return "The natural voice's files are damaged (\(detail))."
        case .stopped: return "The natural voice was interrupted."
        case .tooLong: return "That sentence is too long for the natural voice."
        }
    }
}

/// The natural voice (LFM3-Audio) on the Neural Engine alone.
///
/// iOS never lets an app use the graphics chip off screen, but from iOS 27
/// an app with the background inference entitlement may use the Neural
/// Engine there. So nothing in this file may ever touch the graphics chip:
/// every model is loaded for the processor and the Neural Engine only.
///
/// How a sentence is made, one 80 ms frame at a time:
///   1. The language model (two halves) reads the sentence, then its own
///      speech so far, and gives a summary of what comes next.
///   2. The depth decoder turns that into 12 sound codes, in three passes.
///   3. The codec turns all the codes into 24 kHz sound.
///
/// Not thread safe: `SpeechEngine` calls it from its own queue.
final class NeuralVoiceModel {

    private enum Size {
        static let hidden = 2048
        static let depth = 1024
        static let codebooks = 12
        /// 2016 sound codes, and one that means the speech has ended.
        static let codes = 2017
        static let end = 2016
        static let headDimension = 128
        /// Positions the language model can hold: about 75 seconds.
        static let span = 1024
        static let slidingWindow = 256
        static let codecMemory = 29
        static let codecRows = 6
    }

    /// Core ML reads these arrays afresh at each call, so they are made once.
    private final class Inputs: NSObject, MLFeatureProvider {
        private var values: [String: MLFeatureValue]
        var featureNames: Set<String> { Set(values.keys) }
        init(_ arrays: [String: MLMultiArray]) { values = arrays.mapValues { MLFeatureValue(multiArray: $0) } }
        func set(_ array: MLMultiArray, for name: String) { values[name] = MLFeatureValue(multiArray: array) }
        func featureValue(for name: String) -> MLFeatureValue? { values[name] }
    }

    /// One loaded model with its own input and output memory.
    private final class Part {
        let model: MLModel
        let arrays: [String: MLMultiArray]
        let inputs: Inputs
        let outputs: [String: MLMultiArray]
        private let options = MLPredictionOptions()

        init(_ url: URL, function: String? = nil, sharing shared: [String: MLMultiArray] = [:]) throws {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuAndNeuralEngine
            if let function { configuration.functionName = function }
            model = try MLModel(contentsOf: url, configuration: configuration)
            var arrays: [String: MLMultiArray] = [:]
            for (name, input) in model.modelDescription.inputDescriptionsByName {
                guard let shape = input.multiArrayConstraint?.shape else { continue }
                arrays[name] = try shared[name] ?? Self.zeros(shape)
            }
            self.arrays = arrays
            inputs = Inputs(arrays)
            var outputs: [String: MLMultiArray] = [:]
            for (name, output) in model.modelDescription.outputDescriptionsByName {
                guard let shape = output.multiArrayConstraint?.shape else { continue }
                outputs[name] = try Self.zeros(shape)
            }
            self.outputs = outputs
            options.outputBackings = outputs
        }

        static func zeros(_ shape: [NSNumber]) throws -> MLMultiArray {
            let array = try MLMultiArray(shape: shape, dataType: .float16)
            array.dataPointer.initializeMemory(as: Float16.self, repeating: 0, count: array.count)
            return array
        }

        func run(_ state: MLState? = nil) throws {
            // Core ML leaves temporary objects behind on every call, and one
            // sentence is hundreds of calls.
            try autoreleasepool {
                if let state {
                    _ = try model.prediction(from: inputs, using: state, options: options)
                } else {
                    _ = try model.prediction(from: inputs, options: options)
                }
            }
        }

        func input(_ name: String) throws -> UnsafeMutablePointer<Float16> { try Self.pointer(arrays[name], name) }
        func output(_ name: String) throws -> UnsafeMutablePointer<Float16> { try Self.pointer(outputs[name], name) }

        private static func pointer(_ array: MLMultiArray?, _ name: String) throws -> UnsafeMutablePointer<Float16> {
            guard let array else { throw NeuralVoiceError.damaged(name) }
            return array.dataPointer.assumingMemoryBound(to: Float16.self)
        }
    }

    // MARK: - The parts

    private let first: Part
    private let second: Part
    private let depthIn: Part
    private let depthPass: Part
    private let codec: Codec
    private let words: Data
    private let sounds: Data
    private let depthTables: Data
    private let tokenizer: NeuralVoiceTokenizer
    private let fullRope = Rope(theta: 1_000_000, pairs: 32)
    private let slidingRope = Rope(theta: 10_000, pairs: 64)

    private var states: [MLState] = []
    private var position = 0

    /// The model's memory after the part of the prompt that is the same for
    /// every sentence, so it is only read once per voice.
    private struct Opening {
        let states: [[String: Data]]
        let position: Int
    }
    private var openings: [Bool: Opening] = [:]

    /// Where the time went in the last sentence, in seconds.
    struct Timing {
        var prompt = 0.0
        var language = 0.0
        var depth = 0.0
        var codec = 0.0
        var frames = 0
    }
    private(set) var timing = Timing()

    /// - Parameter directory: holds `ane`, `coreml` and `assets` as published.
    init(directory: URL) throws {
        let language = directory.appendingPathComponent("ane")
        let speech = directory.appendingPathComponent("coreml")
        let assets = directory.appendingPathComponent("assets")
        first = try Part(language.appendingPathComponent("LFM3-L0-12-q1-S1024-lut8g8.mlmodelc"))
        // Both halves see the same position and masks, and the second reads
        // straight from the first one's output.
        var shared = first.arrays
        shared["x"] = first.outputs["h"]
        second = try Part(language.appendingPathComponent("LFM3-L12-24-q1-S1024-lut8g8.mlmodelc"), sharing: shared)
        let depth = speech.appendingPathComponent("DepthDecoder-fp16.mlmodelc")
        depthIn = try Part(depth, function: "depth_in")
        depthPass = try Part(depth, function: "depth_pass")
        codec = try Codec(
            model: speech.appendingPathComponent("CodecDecoder-fp16.mlmodelc"),
            head: assets.appendingPathComponent("codec_head.f32.bin"))
        words = try Self.table(assets.appendingPathComponent("embed_tokens.f16.bin"), rows: 128_000, width: Size.hidden)
        sounds = try Self.table(
            assets.appendingPathComponent("codebook_embedding.f16.bin"), rows: Size.codebooks * Size.codes,
            width: Size.hidden)
        depthTables = try Self.table(
            assets.appendingPathComponent("depth_tables.f16.bin"), rows: Size.codebooks * Size.codes + 1,
            width: Size.depth)
        tokenizer = try NeuralVoiceTokenizer(url: assets.appendingPathComponent("tokenizer.json"))
    }

    /// Tables stay on disk and are read a row at a time, so the half
    /// gigabyte of words costs next to no memory.
    private static func table(_ url: URL, rows: Int, width: Int) throws -> Data {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        guard data.count == rows * width * 2 else { throw NeuralVoiceError.damaged(url.lastPathComponent) }
        return data
    }

    // MARK: - Speaking

    /// Speaks one sentence at 24 kHz. `keepGoing` is asked before each frame.
    func speak(
        _ text: String, male: Bool, seed: UInt64 = 7, keepGoing: () -> Bool = { true }
    ) throws -> [Float] {
        timing = Timing()
        var clock = Date()
        func lap(_ path: WritableKeyPath<Timing, Double>) {
            let now = Date()
            timing[keyPath: path] += now.timeIntervalSince(clock)
            clock = now
        }

        try begin(male: male, keepGoing: keepGoing)
        // A line break right after the opening would join up with its own.
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for token in tokenizer.encode(line + "<|im_end|>\n<|im_start|>assistant\n<|audio_start|>") {
            guard keepGoing() else { throw NeuralVoiceError.stopped }
            try read(token: token)
        }
        lap(\.prompt)

        var random = Random(state: seed)
        var heard = [Bool](repeating: false, count: Size.codebooks * Size.codes)
        var frames: [[Int]] = []
        while true {
            guard keepGoing() else { throw NeuralVoiceError.stopped }
            let codes = try nextFrame(random: &random, heard: heard)
            lap(\.depth)
            if codes.contains(Size.end) { break }
            frames.append(codes)
            for (book, code) in codes.enumerated() { heard[book * Size.codes + code] = true }
            guard position < Size.span else { throw NeuralVoiceError.tooLong }
            try read(codes: codes)
            lap(\.language)
        }
        timing.frames = frames.count
        let samples = try codec.decode(frames, keepGoing: keepGoing)
        lap(\.codec)
        return samples
    }

    // MARK: - The language model

    private func begin(male: Bool, keepGoing: () -> Bool) throws {
        if states.isEmpty { states = [first.model.makeState(), second.model.makeState()] }
        if let opening = openings[male] {
            for (part, saved) in zip([(first, states[0]), (second, states[1])], opening.states) {
                for (name, data) in saved {
                    part.1.withMultiArray(for: name) { array in
                        _ = array.withUnsafeMutableBytes { target, _ in data.copyBytes(to: target) }
                    }
                }
            }
            position = opening.position
            return
        }
        states = [first.model.makeState(), second.model.makeState()]
        position = 0
        let prompt =
            "<|startoftext|><|im_start|>system\nPerform TTS in American English using a "
            + "\(male ? "male" : "female") voice.<|im_end|>\n<|im_start|>user\n"
        for token in tokenizer.encode(prompt) {
            guard keepGoing() else { throw NeuralVoiceError.stopped }
            try read(token: token)
        }
        openings[male] = Opening(
            states: zip([first, second], states).map { part, state in
                var saved: [String: Data] = [:]
                for name in part.model.modelDescription.stateDescriptionsByName.keys {
                    state.withMultiArray(for: name) { array in
                        saved[name] = array.withUnsafeBytes { Data($0) }
                    }
                }
                return saved
            }, position: position)
    }

    private func read(token: Int32) throws {
        let x = try first.input("x")
        words.withUnsafeBytes { raw in
            let table = raw.bindMemory(to: Float16.self).baseAddress!
            x.update(from: table + Int(token) * Size.hidden, count: Size.hidden)
        }
        try step()
    }

    private func read(codes: [Int]) throws {
        var sum = [Float](repeating: 0, count: Size.hidden)
        sounds.withUnsafeBytes { raw in
            let table = raw.bindMemory(to: Float16.self).baseAddress!
            for (book, code) in codes.enumerated() {
                let row = table + (book * Size.codes + code) * Size.hidden
                for i in 0..<Size.hidden { sum[i] += Float(row[i]) }
            }
        }
        let x = try first.input("x")
        for i in 0..<Size.hidden { x[i] = Float16(sum[i]) }
        try step()
    }

    /// Reads one position. The result is in the second half's output.
    private func step() throws {
        guard position < Size.span else { throw NeuralVoiceError.tooLong }
        fullRope.fill(cos: try first.input("cos_g"), sin: try first.input("sin_g"), position: position)
        slidingRope.fill(cos: try first.input("cos_s"), sin: try first.input("sin_s"), position: position)
        let mask = try first.input("mask_g")
        let slot = try first.input("onehot")
        for i in 0..<Size.span {
            mask[i] = i <= position ? 0 : Self.hiddenFromView
            slot[i] = i == position ? 1 : 0
        }
        // The window's last entry is this position; the ones before it are
        // the positions leading up to it, as far back as there are any.
        let window = try first.input("mask_s")
        for i in 0...Size.slidingWindow {
            let key = position - Size.slidingWindow + i
            window[i] = key >= 0 && key > position - Size.slidingWindow ? 0 : Self.hiddenFromView
        }
        try first.run(states[0])
        try second.run(states[1])
        position += 1
    }

    private static let hiddenFromView: Float16 = -30_000

    /// Rotary position tables for one kind of attention.
    private struct Rope {
        private let frequencies: [Float]

        init(theta: Float, pairs: Int) {
            let half = Size.headDimension / 2
            frequencies = (0..<half).map { i in
                i < pairs ? 1 / powf(theta, Float(2 * i) / Float(Size.headDimension)) : 0
            }
        }

        func fill(cos: UnsafeMutablePointer<Float16>, sin: UnsafeMutablePointer<Float16>, position: Int) {
            let half = frequencies.count
            for i in 0..<half {
                let angle = Float(position) * frequencies[i]
                let c = Float16(cosf(angle))
                let s = Float16(sinf(angle))
                cos[i] = c
                cos[half + i] = c
                sin[i] = s
                sin[half + i] = s
            }
        }
    }

    // MARK: - The depth decoder

    /// SplitMix64, so a sentence always comes out the same.
    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func unit() -> Float { (Float(next() >> 40) + 0.5) / 16_777_216 }
    }

    /// The 12 codes of the next frame: four at a time, in a random order,
    /// each pass knowing the ones before it.
    private func nextFrame(random: inout Random, heard: [Bool]) throws -> [Int] {
        try depthIn.input("h").update(from: try second.output("h"), count: Size.hidden)
        try depthIn.run()
        let base = try depthIn.output("din")
        let slots = try depthPass.input("slots")
        let logits = try depthPass.output("logits")
        let order = Array(0..<Size.codebooks).shuffled(using: &random)
        var codes = [Int?](repeating: nil, count: Size.codebooks)
        for pass in 0..<3 {
            depthTables.withUnsafeBytes { raw in
                let table = raw.bindMemory(to: Float16.self).baseAddress!
                for book in 0..<Size.codebooks {
                    // The table's last row stands for "not known yet".
                    let row = codes[book].map { book * Size.codes + $0 } ?? Size.codebooks * Size.codes
                    let add = table + row * Size.depth
                    let from = base + book * Size.depth
                    let to = slots + book * Size.depth
                    for i in 0..<Size.depth { to[i] = from[i] + add[i] }
                }
            }
            try depthPass.run()
            for book in order[(4 * pass)..<(4 * pass + 4)] {
                codes[book] = pick(logits + book * Size.codes, book: book, heard: heard, random: &random)
            }
        }
        return codes.compactMap { $0 }
    }

    /// The model's own settings: codes already heard in this sentence are a
    /// little less likely, then one of the best 128 is drawn at random.
    private func pick(
        _ logits: UnsafePointer<Float16>, book: Int, heard: [Bool], random: inout Random
    ) -> Int {
        var scores = [Float](repeating: 0, count: Size.codes)
        for code in 0..<Size.codes {
            var score = Float(logits[code])
            if heard[book * Size.codes + code] { score = score < 0 ? score * 1.1 : score / 1.1 }
            scores[code] = score.isNaN ? -.infinity : score
        }
        var sorted = scores
        vDSP_vsort(&sorted, vDSP_Length(sorted.count), -1)
        let threshold = sorted[127]
        var best = -Float.infinity
        var choice = 0
        for code in 0..<Size.codes where scores[code] >= threshold {
            let value = scores[code] - logf(-logf(random.unit()))
            if value > best {
                best = value
                choice = code
            }
        }
        return choice
    }

    // MARK: - The codec

    /// Turns sound codes into sound.
    private final class Codec {
        private let parts: [(frames: Int, part: Part)]
        private let weights: [Float]
        private let bias: [Float]
        private let window: [Float]
        private let basis: [Float]
        private static let latent = 512
        private static let bins = 641
        private static let length = 1280
        private static let hop = 320
        private static let trim = 480

        init(model: URL, head: URL) throws {
            parts = try [25, 4, 1].map { ($0, try Part(model, function: "f\($0)")) }
            let data = try Data(contentsOf: head)
            let rows = 2 * Self.bins
            guard data.count == (rows * Self.latent + rows + Self.length) * 4 else {
                throw NeuralVoiceError.damaged(head.lastPathComponent)
            }
            let all = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            weights = Array(all[..<(rows * Self.latent)])
            bias = Array(all[(rows * Self.latent)..<(rows * Self.latent + rows)])
            window = Array(all[(rows * Self.latent + rows)...])
            // The windowed inverse Fourier transform, as one matrix.
            let n = Self.length
            var basis = [Float](repeating: 0, count: rows * n)
            for k in 0..<Self.bins {
                let edge = k == 0 || k == Self.bins - 1
                for t in 0..<n {
                    let angle = 2 * Double.pi * Double((k * t) % n) / Double(n)
                    let w = Double(window[t]) / Double(n)
                    basis[k * n + t] = Float(w * (edge ? 1 : 2) * cos(angle))
                    if !edge { basis[(Self.bins + k) * n + t] = Float(-w * 2 * sin(angle)) }
                }
            }
            self.basis = basis
        }

        func decode(_ frames: [[Int]], keepGoing: () -> Bool) throws -> [Float] {
            guard !frames.isEmpty else { return [] }
            let total = frames.count * Size.codecRows
            var pieces: [Float] = []
            pieces.reserveCapacity(total * Self.length)
            var memory: [String: MLMultiArray] = [:]
            var done = 0
            while done < frames.count {
                guard keepGoing() else { throw NeuralVoiceError.stopped }
                guard let (size, part) = parts.first(where: { $0.frames <= frames.count - done }) else { break }
                try fill(part, with: frames[done..<(done + size)], rowsBefore: done * Size.codecRows)
                for name in ["conv", "k", "v"] {
                    // A copy: the next call may write to the same memory.
                    guard let input = part.arrays[name] else { throw NeuralVoiceError.damaged(name) }
                    if let saved = memory[name] {
                        memcpy(input.dataPointer, saved.dataPointer, input.count * 2)
                    } else {
                        memset(input.dataPointer, 0, input.count * 2)
                    }
                }
                try part.run()
                for name in ["conv", "k", "v"] { memory[name] = part.outputs[name + "_out"] }
                pieces += synthesize(try part.output("hidden"), rows: size * Size.codecRows)
                done += size
            }
            return join(pieces, rows: total)
        }

        private func fill(_ part: Part, with frames: ArraySlice<[Int]>, rowsBefore: Int) throws {
            let latents = try part.input("lat48")
            let levels = [8, 7, 6, 6]
            for (index, codes) in frames.enumerated() {
                for (book, code) in codes.enumerated() {
                    var rest = code
                    for (digit, level) in levels.enumerated() {
                        let half = level / 2
                        latents[index * 48 + book * 4 + digit] = Float16(Float(rest % level - half) / Float(half))
                        rest /= level
                    }
                }
            }
            let mask = try part.input("mask")
            let rows = frames.count * Size.codecRows
            let width = Size.codecMemory + rows
            let start = min(rowsBefore, Size.codecMemory)
            for row in 0..<rows {
                let query = start + row
                for column in 0..<width {
                    let key = start - Size.codecMemory + column
                    let seen = key >= 0 && key <= query && key >= query - Size.codecMemory
                    mask[row * width + column] = seen ? 0 : NeuralVoiceModel.hiddenFromView
                }
            }
        }

        /// Each row becomes 1280 samples, a windowed slice of the sound.
        private func synthesize(_ hidden: UnsafePointer<Float16>, rows: Int) -> [Float] {
            let columns = 2 * Self.bins
            let latents = (0..<(rows * Self.latent)).map { Float(hidden[$0]) }
            var projected = [Float](repeating: 0, count: rows * columns)
            for row in 0..<rows {
                projected.replaceSubrange((row * columns)..<((row + 1) * columns), with: bias)
            }
            cblas_sgemm(
                CblasRowMajor, CblasNoTrans, CblasTrans, Int32(rows), Int32(columns), Int32(Self.latent), 1, latents,
                Int32(Self.latent), weights, Int32(Self.latent), 1, &projected, Int32(columns))
            for row in 0..<rows {
                for bin in 0..<Self.bins {
                    let at = row * columns + bin
                    let loudness = expf(projected[at])
                    let angle = projected[at + Self.bins]
                    projected[at] = loudness * cosf(angle)
                    projected[at + Self.bins] = loudness * sinf(angle)
                }
            }
            var slices = [Float](repeating: 0, count: rows * Self.length)
            cblas_sgemm(
                CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(rows), Int32(Self.length), Int32(columns), 1,
                projected, Int32(columns), basis, Int32(Self.length), 0, &slices, Int32(Self.length))
            return slices
        }

        /// Lays the overlapping slices over each other.
        private func join(_ slices: [Float], rows: Int) -> [Float] {
            let length = (rows - 1) * Self.hop + Self.length
            var sound = [Float](repeating: 0, count: length)
            var weight = [Float](repeating: 0, count: length)
            for row in 0..<rows {
                for i in 0..<Self.length {
                    sound[row * Self.hop + i] += slices[row * Self.length + i]
                    weight[row * Self.hop + i] += window[i] * window[i]
                }
            }
            return (Self.trim..<(length - Self.trim)).map { sound[$0] / weight[$0] }
        }
    }
}

/// Splits text into the model's tokens, from its own `tokenizer.json`.
final class NeuralVoiceTokenizer {
    private var vocabulary: [String: Int32]
    private var ranks: [String: Int] = [:]
    private var special: [(text: String, id: Int32)] = []
    private let pattern: NSRegularExpression
    private let letters: [Character]
    private let wholeWordsFirst: Bool

    init(url: URL) throws {
        guard let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let words = model["vocab"] as? [String: Int]
        else { throw NeuralVoiceError.damaged(url.lastPathComponent) }
        vocabulary = words.mapValues { Int32($0) }
        if let merges = model["merges"] as? [[String]] {
            for (rank, pair) in merges.enumerated() { ranks[pair.joined(separator: " ")] = rank }
        } else if let merges = model["merges"] as? [String] {
            for (rank, pair) in merges.enumerated() { ranks[pair] = rank }
        }
        for token in root["added_tokens"] as? [[String: Any]] ?? [] {
            guard let text = token["content"] as? String, let id = token["id"] as? Int else { continue }
            special.append((text, Int32(id)))
        }
        special.sort { $0.text.count > $1.text.count }
        let steps = (root["pre_tokenizer"] as? [String: Any])?["pretokenizers"] as? [[String: Any]] ?? []
        guard let split = steps.first(where: { $0["type"] as? String == "Split" })?["pattern"] as? [String: Any],
              let regex = split["Regex"] as? String
        else { throw NeuralVoiceError.damaged("tokenizer pattern") }
        pattern = try NSRegularExpression(pattern: regex)
        wholeWordsFirst = model["ignore_merges"] as? Bool ?? false
        // Bytes are written as printable characters, as GPT-2 does.
        var letters = [Character](repeating: " ", count: 256)
        var extra: UInt32 = 256
        for byte in 0..<256 {
            let printable = (33...126).contains(byte) || (161...172).contains(byte) || (174...255).contains(byte)
            letters[byte] = Character(Unicode.Scalar(printable ? UInt32(byte) : extra)!)
            if !printable { extra += 1 }
        }
        self.letters = letters
    }

    func encode(_ text: String) -> [Int32] {
        var result: [Int32] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            var next: (range: Range<Substring.Index>, id: Int32)?
            for (content, id) in special {
                guard let range = rest.range(of: content) else { continue }
                if next.map({ range.lowerBound < $0.range.lowerBound }) ?? true { next = (range, id) }
            }
            guard let found = next else {
                result += pieces(String(rest))
                break
            }
            result += pieces(String(rest[..<found.range.lowerBound]))
            result.append(found.id)
            rest = rest[found.range.upperBound...]
        }
        return result
    }

    private func pieces(_ text: String) -> [Int32] {
        let whole = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: whole.length)).flatMap { match in
            let word = String(whole.substring(with: match.range).utf8.map { letters[Int($0)] })
            if wholeWordsFirst, let id = vocabulary[word] { return [id] }
            return merge(word)
        }
    }

    private func merge(_ word: String) -> [Int32] {
        var parts = word.map { String($0) }
        while parts.count > 1 {
            var best: (rank: Int, index: Int)?
            for index in 0..<(parts.count - 1) {
                if let rank = ranks[parts[index] + " " + parts[index + 1]], rank < best?.rank ?? .max {
                    best = (rank, index)
                }
            }
            guard let best else { break }
            parts.replaceSubrange(best.index...(best.index + 1), with: [parts[best.index] + parts[best.index + 1]])
        }
        return parts.compactMap { vocabulary[$0] }
    }
}
#endif
