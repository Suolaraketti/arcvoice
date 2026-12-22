// Where does a compiled Core ML model run, and how long does one call take?
// probe <model.mlmodelc> <function or -> <ane|cpu|gpu> [calls]
import CoreML
import Foundation

let args = CommandLine.arguments
let url = URL(fileURLWithPath: args[1])
let config = MLModelConfiguration()
config.computeUnits = args[3] == "ane" ? .cpuAndNeuralEngine : args[3] == "gpu" ? .cpuAndGPU : .cpuOnly
if args[2] != "-" { config.functionName = args[2] }
let calls = args.count > 4 ? Int(args[4])! : 60

func operations(_ block: MLModelStructure.Program.Block) -> [MLModelStructure.Program.Operation] {
    block.operations.flatMap { [$0] + $0.blocks.flatMap(operations) }
}

let begun = Date()
let model = try await MLModel.load(contentsOf: url, configuration: config)
print(String(format: "loaded in %.1f s", Date().timeIntervalSince(begun)))
if CommandLine.arguments.count > 5 { print(model.modelDescription) }

let plan = try await MLComputePlan.load(contentsOf: url, configuration: config)
if case .program(let program) = plan.modelStructure,
    let function = program.functions[args[2] == "-" ? "main" : args[2]] {
    var count: [String: Int] = [:]
    var elsewhere: [String: Int] = [:]
    for operation in operations(function.block) {
        guard let usage = plan.deviceUsage(for: operation) else { continue }
        let name: String
        switch usage.preferred {
        case .cpu: name = "CPU"
        case .gpu: name = "GPU"
        case .neuralEngine: name = "Neural Engine"
        @unknown default: name = "?"
        }
        count[name, default: 0] += 1
        if name != "Neural Engine" { elsewhere[operation.operatorName, default: 0] += 1 }
    }
    print("operations:", count, elsewhere.isEmpty ? "" : "not on the Neural Engine: \(elsewhere)")
}

var inputs: [String: MLFeatureValue] = [:]
for (name, description) in model.modelDescription.inputDescriptionsByName {
    guard let shape = description.multiArrayConstraint else { continue }
    let array = try MLMultiArray(shape: shape.shape, dataType: shape.dataType)
    for i in 0..<array.count { array[i] = 0 }
    inputs[name] = MLFeatureValue(multiArray: array)
}
let provider = try MLDictionaryFeatureProvider(dictionary: inputs)
let state = model.modelDescription.stateDescriptionsByName.isEmpty ? nil : model.makeState()
func call() throws {
    if let state { _ = try model.prediction(from: provider, using: state) } else { _ = try model.prediction(from: provider) }
}
for _ in 0..<5 { try call() }
var times: [Double] = []
for _ in 0..<calls {
    let start = Date()
    try call()
    times.append(Date().timeIntervalSince(start) * 1000)
}
times.sort()
print(String(format: "one call: median %.2f ms, slowest %.2f ms", times[times.count / 2], times.last!))
