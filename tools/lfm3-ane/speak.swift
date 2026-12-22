// Speaks sentences with the Neural Engine voice and times every stage.
// speak <model folder> <output folder> <sentence>...
import Foundation

@_silgen_name("gpu_commits") func gpuCommits() -> Int32

func memory() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / 4)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return Int(info.ledger_phys_footprint_peak) / 1_000_000
}

func wav(_ samples: [Float]) -> Data {
    var data = Data()
    func put<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
    data += Data("RIFF".utf8); put(UInt32(36 + samples.count * 2)); data += Data("WAVEfmt ".utf8)
    put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(24000)); put(UInt32(48000)); put(UInt16(2)); put(UInt16(16))
    data += Data("data".utf8); put(UInt32(samples.count * 2))
    for sample in samples { put(Int16(max(-1, min(1, sample)) * 32767)) }
    return data
}

let arguments = CommandLine.arguments
var start = Date()
let voice = try NeuralVoiceModel(directory: URL(fileURLWithPath: arguments[1]))
print(String(format: "loaded in %.1f s", Date().timeIntervalSince(start)))
var total = 0.0, spent = 0.0
for (number, text) in arguments.dropFirst(3).enumerated() {
    start = Date()
    let samples = try voice.speak(text, male: false, upcoming: Array(arguments.dropFirst(4 + number)))
    let took = Date().timeIntervalSince(start)
    let audio = Double(samples.count) / 24000
    let t = voice.timing
    total += audio; spent += took
    let each = 1000 / Double(max(t.steps, 1))
    print(String(
        format: "%d: %.2f s of audio in %.2f s | %d steps, %d frames, per step: language %.1f, depth %.1f ms; codec %.0f ms",
        number + 1, audio, took, t.steps, t.frames, t.language * each, t.depth * each, t.codec * 1000))
    try wav(samples).write(to: URL(fileURLWithPath: arguments[2]).appendingPathComponent("ane\(number + 1).wav"))
}
print(String(format: "all: %.1f s of audio in %.1f s = %.2fx", total, spent, total / spent))
print("peak memory \(memory()) MB, graphics jobs \(gpuCommits())")
