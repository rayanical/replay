import Foundation

@main struct ClockDriftCheck {
    static func main() {
        var output = [Float](repeating: 0, count: 4096)
        let input = (0..<4097).map { Float($0) / 4096 }
        ClockDriftCorrector.resample(input: input, inputCount: 4097, output: &output, outputCount: 4096)
        precondition(abs(output.first!) < 0.00001 && abs(output[4095] - 1) < 0.00001)
        precondition(zip(output, output.dropFirst()).allSatisfy { $0 <= $1 }, "Correction must not reverse the signal")
        for offset in [-5424, 0, 5424] {
            for block in [960, 4096, 4800, 8192] {
                for ppm in [-1000, -500, -208, 208, 500, 1000] {
                    var drift = ClockDriftCorrector()
                    var system = max(0, -offset), microphone = max(0, offset), peak = 0, remainder = 0
                    for _ in 0..<(7200 * 48_000 / block) {
                        system += block
                        remainder += block * ppm
                        microphone += block + remainder / 1_000_000
                        remainder %= 1_000_000
                        while true {
                            let frames = ClockDriftCorrector.blockSize(microphoneQueued: microphone, systemQueued: system)
                            if frames < 1024 { break }
                            let adjustment = drift.correction(microphoneQueued: microphone, systemQueued: system, frames: frames)
                            system -= frames
                            microphone -= frames + adjustment
                            precondition(microphone >= 0)
                        }
                        peak = max(peak, abs(microphone - system - offset))
                    }
                    precondition(peak <= 2070, "Two-hour skew: \(peak) frames at \(ppm) ppm, block \(block)")
                }
            }
        }
        print("Clock correction interpolation and 72 two-hour fast/slow-clock simulations passed")
    }
}
