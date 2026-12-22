// Writes down what the language model reads while it speaks, one position a
// line: a word's number, or the 12 sound codes of a frame. shrink.py needs
// this to know which weights matter. Build with -D TRACE.
// record <model folder> <output file> <text file, a sentence a line> [skip] [take]
import Foundation

let args = CommandLine.arguments
let lines = try String(contentsOfFile: args[3], encoding: .utf8).split(separator: "\n").map(String.init)
let skip = args.count > 4 ? Int(args[4])! : 0
let take = args.count > 5 ? Int(args[5])! : lines.count
let voice = try NeuralVoiceModel(directory: URL(fileURLWithPath: args[1]))
var out = ""
for (i, line) in lines.enumerated().dropFirst(skip).prefix(take) {
    var said = ""
    voice.trace = { said += $0.map(String.init).joined(separator: " ") + "\n" }
    do { _ = try voice.speak(line, male: i % 6 == 5, seed: UInt64(i)) } catch { print("skipped \(i): \(error)"); voice.trace = nil; continue }
    voice.trace = nil
    out += "# \(i) \(i % 6 == 5 ? "male" : "female") \(line)\n" + said
}
try out.write(toFile: args[2], atomically: true, encoding: .utf8)
