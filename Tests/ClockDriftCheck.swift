import Foundation

@main struct ClockDriftCheck {
    static func main() {
        var output = [Float](repeating: 0, count: 4096)
        let input = (0..<4097).map { Float($0) / 4096 }
        ClockDriftCorrector.resample(input: input, inputCount: 4097, output: &output, outputCount: 4096)
        precondition(abs(output.first!) < 0.00001 && abs(output[4095] - 1) < 0.00001)
        precondition(zip(output, output.dropFirst()).allSatisfy { $0 <= $1 }, "Correction must not reverse the signal")
        for difference in [-1, 1] {
            var system = 0, microphone = 0, maximumSkew = 0
            // One hour, one simulated 4,800-frame buffer per 100 ms; the
            // microphone clock is about 208 ppm faster or slower.
            for _ in 0..<36_000 {
                system += 4800
                microphone += 4800 + difference
                while true {
                    let frames = min(system, microphone - 1, 4096)
                    if frames < 1024 { break }
                    let adjustment = ClockDriftCorrector.correction(microphoneQueued: microphone, systemQueued: system)
                    system -= frames
                    microphone -= frames + adjustment
                }
                maximumSkew = max(maximumSkew, abs(microphone - system))
            }
            print("One-hour simulated drift \(difference): peak queue skew \(maximumSkew) frames")
            precondition(maximumSkew <= 2050, "Clock drift exceeded approximately 43 ms")
        }
        print("Clock correction interpolation and one-hour fast/slow-clock simulations passed")
    }
}
