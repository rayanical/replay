import Foundation

/// Keeps two independently clocked streams close without abrupt sample drops.
enum ClockDriftCorrector {
    static func correction(microphoneQueued: Int, systemQueued: Int) -> Int {
        let difference = microphoneQueued - systemQueued
        if difference > 2048 { return 1 }
        if difference < -2048 { return -1 }
        return 0
    }

    static func resample(input: [Float], inputCount: Int, output: inout [Float], outputCount: Int) {
        precondition(inputCount > 1 && outputCount > 1 && inputCount <= input.count && outputCount <= output.count)
        if inputCount == outputCount {
            output.withUnsafeMutableBufferPointer { out in
                input.withUnsafeBufferPointer { source in out.baseAddress!.update(from: source.baseAddress!, count: outputCount) }
            }
            return
        }
        let scale = Double(inputCount - 1) / Double(outputCount - 1)
        for index in 0..<outputCount {
            let position = Double(index) * scale
            let lower = min(Int(position), inputCount - 1)
            let upper = min(lower + 1, inputCount - 1)
            let fraction = Float(position - Double(lower))
            output[index] = input[lower] + (input[upper] - input[lower]) * fraction
        }
    }
}
