import Foundation

/// Keeps two independently clocked streams close without abrupt sample drops.
struct ClockDriftCorrector {
    private var baseline: Int?

    static func blockSize(microphoneQueued: Int, systemQueued: Int) -> Int {
        // Reserve enough input for a positive correction even when the mic
        // is the shorter queue (up to five extra samples per 4096 frames).
        min(systemQueued, microphoneQueued - 5, 4096)
    }

    mutating func correction(microphoneQueued: Int, systemQueued: Int, frames: Int) -> Int {
        // Host timestamps already aligned the first samples. A fixed delivery
        // offset between callbacks is not a difference in clock speed.
        let difference = microphoneQueued - systemQueued
        guard let baseline else {
            self.baseline = difference
            return 0
        }
        let skew = difference - baseline
        // Keep callback jitter inside the dead band. Larger drains need more
        // than one sample of correction to keep up with independent clocks.
        let excess = abs(skew) - 2048
        guard excess > 0 else { return 0 }
        let adjustment = min(excess, (frames + 999) / 1000)
        return skew > 0 ? min(adjustment, microphoneQueued - frames) : -adjustment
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
